#pragma once
#include <cstdint>
#include <cstddef>
#include <string>
#include <deque>
#define SERIAL_8N1 0
extern uint32_t mockMillis;
inline uint32_t millis() { return mockMillis; }
class HardwareSerial {
public:
    std::deque<char> rx; std::string tx; int space=128;
    void begin(unsigned long, int=SERIAL_8N1, int=0, int=0) {}
    int available() { return rx.size(); }
    int read() { if(rx.empty()) return -1; char c=rx.front(); rx.pop_front(); return static_cast<unsigned char>(c); }
    int availableForWrite() { return space; }
    size_t write(const uint8_t *p,size_t n) { tx.append(reinterpret_cast<const char*>(p),n); return n; }
    void push(const std::string &s) { for(char c:s) rx.push_back(c); }
};
extern HardwareSerial Serial, Serial2;
#define IRAM_ATTR
#define INPUT 0
#define FALLING 0
using portMUX_TYPE=int;
#define portMUX_INITIALIZER_UNLOCKED 0
inline void portENTER_CRITICAL(portMUX_TYPE *){}
inline void portEXIT_CRITICAL(portMUX_TYPE *){}
inline void portENTER_CRITICAL_ISR(portMUX_TYPE *){}
inline void portEXIT_CRITICAL_ISR(portMUX_TYPE *){}
inline void pinMode(int,int){}
inline int digitalPinToInterrupt(int p){return p;}
inline void attachInterrupt(int,void(*)(),int){}
