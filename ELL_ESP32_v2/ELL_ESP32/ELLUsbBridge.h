#pragma once
#include "ELLBus.h"

// Raw ELL protocol on USB. Host must wait for one reply before sending next command.
// Local ESP32 transactions never appear on USB.
class ELLUsbBridge {
public:
    ELLUsbBridge(HardwareSerial &usb, ELLBus &bus) : usb_(usb), bus_(bus) {}
    void update() {
        if (outLen_) {
            int free = usb_.availableForWrite();
            if (free > 0) {
                size_t n = outLen_-outPos_; if (n > static_cast<size_t>(free)) n=free;
                outPos_ += usb_.write(reinterpret_cast<const uint8_t *>(out_+outPos_),n);
                if (outPos_==outLen_) outPos_=outLen_=0;
            }
            return;
        }
        if (pending_) return;
        if ((len_ || discard_) && millis()-lastByte_ >= 250 && !usb_.available()) {
            len_=0; discard_=false; error(ELLBus::Error::Invalid); return;
        }
        for (uint8_t i=0;i<16 && usb_.available() && !pending_ && !outLen_;++i) {
            int c=usb_.read(); if (c<0) break;
            lastByte_=millis();
            if (c=='\r' || c=='\n') {
                if (len_ || discard_) { len_=0; discard_=false; error(ELLBus::Error::Invalid); }
                continue;
            }
            if (discard_) continue;
            if (!len_ && !bus_.validAddress(static_cast<char>(c))) { discard_=true; continue; }
            raw_[len_++]=static_cast<char>(c); raw_[len_]=0;
            if (len_<3) continue;
            uint8_t expected=ELLBus::commandLength(raw_);
            if (!expected) { len_=0; discard_=true; continue; }
            if (len_==expected) {
                auto e=bus_.submit(raw_,completed,this); len_=0;
                if (e==ELLBus::Error::None) pending_=true; else error(e);
            }
        }
    }
private:
    HardwareSerial &usb_; ELLBus &bus_;
    char raw_[12]={}, out_[48]={}; uint8_t len_=0; size_t outLen_=0,outPos_=0;
    uint32_t lastByte_=0; bool pending_=false, discard_=false;
    void message(const char *s) { outLen_=snprintf(out_,sizeof out_,"%s\r\n",s); outPos_=0; }
    void error(ELLBus::Error e) { outLen_=snprintf(out_,sizeof out_,"!ELL %s\r\n",ELLBus::errorName(e)); outPos_=0; }
    static void completed(const ELLBus::Result &r, void *ctx) {
        auto *self=static_cast<ELLUsbBridge *>(ctx); self->pending_=false;
        if (r.reply[0]) self->message(r.reply); else self->error(r.error);
    }
};
