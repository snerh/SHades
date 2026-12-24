#pragma once
#include <Arduino.h>
#include <stdint.h>
#include <string.h>
#include <stdio.h>

// One owner (Arduino loop); no calling from ISR or other tasks.
class ELLBus {
public:
    enum class Error : uint8_t { None, Invalid, Full, Fault, Timeout, Device, Cancelled };
    struct Result {
        char command[12] = {};  // original command, never the internal poll
        char reply[12] = {};    // validated ELL frame, no CRLF
        Error error = Error::None;
        int status = -1;        // GS value, -1 if not present
        bool hasPosition = false;
        int32_t position = 0;   // encoder counts, not degrees
        bool positionAfterPoll = false;
        bool ok() const { return error == Error::None; }
    };
    using Callback = void (*)(const Result &, void *);
    static constexpr uint8_t Capacity = 8;
    static constexpr uint32_t QueryTimeoutMs = 1500;
    static constexpr uint32_t MoveTimeoutMs = 30000;
    static constexpr uint32_t PollMs = 150;

    explicit ELLBus(HardwareSerial &port, const char *addresses = "012") : port_(port) {
        if (addresses && strlen(addresses) == 3) memcpy(addresses_, addresses, 3);
    }
    void begin(int rx = 16, int tx = 17) {
        port_.begin(9600, SERIAL_8N1, rx, tx);
        lastRx_ = millis();
    }
    bool faulted() const { return fault_; }
    bool idle() const { return !active_ && count_ == 0 && !fault_; }
    uint8_t queued() const { return count_; }
    uint32_t ignoredFrames() const { return ignored_; }
    bool validAddress(char a) const {
        return isHex(a) && strchr(addresses_, a) != nullptr;
    }
    static bool isHex(char c) {
        return (c >= '0' && c <= '9') || (c >= 'A' && c <= 'F') || (c >= 'a' && c <= 'f');
    }
    static uint8_t commandLength(const char *header) {
        if (op(header, "gp") || op(header, "gs") || op(header, "go") || op(header, "us")) return 3;
        if (op(header, "ho")) return 4;
        if (op(header, "ma") || op(header, "mr") || op(header, "so")) return 11;
        return 0;
    }
    static const char *errorName(Error e) {
        switch (e) {
            case Error::None: return "OK"; case Error::Invalid: return "INVALID";
            case Error::Full: return "QUEUE_FULL"; case Error::Fault: return "BUS_FAULT";
            case Error::Timeout: return "TIMEOUT"; case Error::Device: return "DEVICE_STATUS";
            case Error::Cancelled: return "CANCELLED";
        }
        return "UNKNOWN";
    }
    Error submit(const char *raw, Callback cb = nullptr, void *ctx = nullptr) {
        if (!raw) return Error::Invalid;
        size_t n = strlen(raw);
        if (n < 3 || n > 11 || !validAddress(raw[0]) || commandLength(raw) != n) return Error::Invalid;
        for (size_t i = 3; i < n; ++i) if (!isHex(raw[i])) return Error::Invalid;
        if (op(raw, "ho") && raw[3] != '0' && raw[3] != '1') return Error::Invalid;
        if (fault_) return Error::Fault;
        if (count_ == Capacity) return Error::Full;
        Request &r = queue_[(head_ + count_) % Capacity];
        memcpy(r.raw, raw, n + 1); r.cb = cb; r.ctx = ctx;
        ++count_;
        return Error::None;
    }
    Error getPosition(char a, Callback cb = nullptr, void *ctx = nullptr) { return simple(a, "gp", cb, ctx); }
    Error getStatus(char a, Callback cb = nullptr, void *ctx = nullptr) { return simple(a, "gs", cb, ctx); }
    Error getOffset(char a, Callback cb = nullptr, void *ctx = nullptr) { return simple(a, "go", cb, ctx); }
    Error saveUserData(char a, Callback cb = nullptr, void *ctx = nullptr) { return simple(a, "us", cb, ctx); }
    Error home(char a, bool ccw, Callback cb = nullptr, void *ctx = nullptr) {
        char s[] = {a,'h','o',ccw ? '1' : '0','\0'}; return submit(s, cb, ctx);
    }
    Error moveAbsolute(char a, int32_t counts, Callback cb = nullptr, void *ctx = nullptr) { return parameter(a,"ma",counts,cb,ctx); }
    Error moveRelative(char a, int32_t counts, Callback cb = nullptr, void *ctx = nullptr) { return parameter(a,"mr",counts,cb,ctx); }
    Error setOffset(char a, int32_t counts, Callback cb = nullptr, void *ctx = nullptr) { return parameter(a,"so",counts,cb,ctx); }

    // Bounded work per call. Call frequently, including while ADC is not ready.
    void update() {
        // If servicing was delayed, a late packet must not turn a timeout into success.
        uint32_t before = millis();
        if (active_ && (elapsed(before, started_) >= timeout_ ||
            (state_ == State::Wait && elapsed(before, sent_) >= replyTimeout_))) failTimeout();
        for (uint8_t i=0; i<32 && port_.available(); ++i) {
            int c = port_.read(); if (c < 0) break;
            lastRx_ = millis(); feed(static_cast<char>(c));
        }
        uint32_t now = millis();
        if (fault_) return;
        if (active_ && (elapsed(now, started_) >= timeout_ ||
            (state_ == State::Wait && elapsed(now, sent_) >= replyTimeout_))) {
            failTimeout(); return;
        }
        // Never start sending while unread data or a partial frame are present.
        if (port_.available()) return;
        if (rxLen_ || dropping_ || cr_) {
            if (elapsed(now, lastRx_) < 100) return;
            rxLen_ = 0; dropping_ = false; cr_ = false; ++ignored_;
        }
        if (!active_) {
            if (!count_ || elapsed(now, lastRx_) < 30) return;
            current_ = queue_[head_]; head_ = (head_ + 1) % Capacity; --count_;
            active_ = true; started_ = now;
            movement_ = op(current_.raw,"ma") || op(current_.raw,"mr") || op(current_.raw,"ho");
            timeout_ = movement_ ? MoveTimeoutMs : QueryTimeoutMs;
            phase_ = Phase::Original; state_ = State::Send;
        }
        if (state_ == State::Delay && elapsed(now, delayStart_) >= PollMs) {
            phase_ = Phase::StatusPoll; state_ = State::Send;
        }
        if (state_ != State::Send || elapsed(now, lastRx_) < 30) return;
        char probe[4] = {current_.raw[0], 'g', phase_ == Phase::StatusPoll ? 's' : 'p', '\0'};
        const char *out = phase_ == Phase::Original ? current_.raw : probe;
        size_t n = strlen(out);
        if (port_.availableForWrite() < static_cast<int>(n)) return;
        if (port_.write(reinterpret_cast<const uint8_t *>(out), n) != n) {
            failTimeout(); return;
        }
        sent_ = millis();
        // Initial move may return only after mechanical completion.
        replyTimeout_ = phase_ == Phase::Original && movement_ ? MoveTimeoutMs : QueryTimeoutMs;
        state_ = State::Wait;
    }
private:
    struct Request { char raw[12] = {}; Callback cb = nullptr; void *ctx = nullptr; };
    enum class State { Send, Wait, Delay };
    enum class Phase { Original, StatusPoll, PositionPoll };
    HardwareSerial &port_;
    char addresses_[4] = "012";
    Request queue_[Capacity], current_;
    uint8_t head_ = 0, count_ = 0;
    bool active_ = false, fault_ = false, movement_ = false;
    State state_ = State::Send; Phase phase_ = Phase::Original;
    uint32_t started_ = 0, sent_ = 0, lastRx_ = 0, delayStart_ = 0, timeout_ = 0, replyTimeout_ = 0, ignored_ = 0;
    char rx_[12] = {}; uint8_t rxLen_ = 0; bool cr_ = false, dropping_ = false;
    static uint32_t elapsed(uint32_t a, uint32_t b) { return a-b; }
    static bool op(const char *s, const char *cmd) { return s[1] == cmd[0] && s[2] == cmd[1]; }
    static uint32_t hex(const char *s, size_t n) {
        uint32_t v=0; for (size_t i=0;i<n;++i) {
            char c=s[i]; v=(v<<4) | (c<='9'?c-'0':(c<='F'?c-'A'+10:c-'a'+10));
        } return v;
    }
    static int32_t signedCounts(uint32_t u) {
        return u <= INT32_MAX ? static_cast<int32_t>(u) : static_cast<int32_t>(static_cast<int64_t>(u)-4294967296LL);
    }
    Error simple(char a, const char *op, Callback cb, void *ctx) {
        char s[] = {a,op[0],op[1],'\0'}; return submit(s,cb,ctx);
    }
    Error parameter(char a, const char *op, int32_t p, Callback cb, void *ctx) {
        char s[12]; snprintf(s,sizeof s,"%c%s%08lX",a,op,static_cast<unsigned long>(static_cast<uint32_t>(p)));
        return submit(s,cb,ctx);
    }
    void feed(char c) {
        if (c == '\n') {
            if (!dropping_ && cr_ && rxLen_) { rx_[rxLen_]=0; frame(); }
            else ++ignored_;
            rxLen_=0; cr_=false; dropping_=false; return;
        }
        if (dropping_) return;
        if (c == '\r' && !cr_) { cr_=true; return; }
        if (cr_ || rxLen_ >= 11) { dropping_=true; return; }
        rx_[rxLen_++]=c;
    }
    void frame() {
        const bool gs=rxLen_==5 && op(rx_,"GS");
        const bool po=rxLen_==11 && op(rx_,"PO");
        const bool ho=rxLen_==11 && op(rx_,"HO");
        if (!active_ || rx_[0]!=current_.raw[0] || (!gs&&!po&&!ho)) { ++ignored_; return; }
        for (uint8_t i=3;i<rxLen_;++i) if (!isHex(rx_[i])) { ++ignored_; return; }
        // A final unsolicited PO after GS09 is acceptable during the quiet poll gap,
        // but while a GS request is outstanding we must consume its own reply first.
        if (state_==State::Delay && movement_ && po) { finish(Error::None,rx_,-1,true,false); return; }
        if (state_!=State::Wait) { ++ignored_; return; }
        int st=gs ? static_cast<int>(hex(rx_+3,2)) : -1;
        if (phase_==Phase::StatusPoll) {
            if (!gs) { ++ignored_; return; }
            if (st==9) { waitPoll(); return; }
            if (st==0) { phase_=Phase::PositionPoll; state_=State::Send; return; }
            finish(Error::Device,rx_,st); return;
        }
        if (phase_==Phase::PositionPoll) {
            if (po) { finish(Error::None,rx_,-1,true,true); return; }
            if (gs && st==9) { waitPoll(); return; }
            if (gs && st!=0) { finish(Error::Device,rx_,st); return; }
            ++ignored_; return;
        }
        if (gs) {
            if (op(current_.raw,"gs") || op(current_.raw,"so") || op(current_.raw,"us")) {
                finish(st==0?Error::None:Error::Device,rx_,st); return;
            }
            if (movement_ && st==9) { waitPoll(); return; }
            if (movement_ && st==0) { phase_=Phase::PositionPoll; state_=State::Send; return; }
            if (st!=0) { finish(Error::Device,rx_,st); return; }
            ++ignored_; return;
        }
        if (po && (movement_ || op(current_.raw,"gp"))) { finish(Error::None,rx_,-1,true,false); return; }
        if (ho && op(current_.raw,"go")) { finish(Error::None,rx_,-1,true,false); return; }
        ++ignored_;
    }
    void waitPoll() { state_=State::Delay; delayStart_=millis(); }
    void finish(Error e, const char *reply=nullptr, int status=-1, bool pos=false, bool polled=false) {
        active_=false;
        deliver(current_,e,reply,status,pos,polled);
    }
    static void deliver(const Request &r, Error e, const char *reply=nullptr, int status=-1, bool pos=false, bool polled=false) {
        if (!r.cb) return;
        Result result;
        memcpy(result.command,r.raw,strlen(r.raw)+1);
        if (reply) memcpy(result.reply,reply,strlen(reply)+1);
        result.error=e; result.status=status; result.hasPosition=pos; result.positionAfterPoll=polled;
        if (pos && reply) result.position=signedCounts(hex(reply+3,8));
        r.cb(result,r.ctx);
    }
    void failTimeout() {
        // No transaction IDs in ELL: do not confuse late reply with a new command.
        fault_=true; finish(Error::Timeout);
        while (count_) {
            Request r=queue_[head_]; head_=(head_+1)%Capacity; --count_;
            deliver(r,Error::Cancelled);
        }
    }
};
