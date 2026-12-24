#include "../ELL_ESP32/ELLUsbBridge.h"
#include <cassert>
#include <vector>
#include <iostream>
uint32_t mockMillis=0;
using E=ELLBus::Error;
using R=ELLBus::Result;
void cb(const R &r, void *p) { static_cast<std::vector<R>*>(p)->push_back(r); }
void tick(ELLBus &b, uint32_t n=35) { mockMillis+=n; b.update(); }
int main() {
    HardwareSerial uart, usb; ELLBus b(uart); ELLUsbBridge bridge(usb,b); std::vector<R> results; b.begin();
    assert(b.submit("3gp")==E::Invalid); assert(b.submit("0ho2")==E::Invalid);
    assert(b.submit("0ma0000000Z")==E::Invalid);
    assert(b.moveRelative('0',-1,cb,&results)==E::None); assert(b.getPosition('1',cb,&results)==E::None);
    tick(b); assert(uart.tx=="0mrFFFFFFFF");
    uart.push("1PO00000007\r\n0PO0000000Z\r\n0POFFFF"); tick(b,1); assert(results.empty());
    uart.push("FFFE\r\n"); tick(b,1); assert(results.size()==1 && results[0].position==-2);
    tick(b); assert(uart.tx=="0mrFFFFFFFF1gp"); uart.push("1PO0000007B\r\n"); tick(b,1); assert(results.size()==2 && results[1].position==123);
    assert(b.home('2',false,cb,&results)==E::None); tick(b); assert(uart.tx.substr(uart.tx.size()-4)=="2ho0");
    uart.push("2GS09\r\n"); tick(b,1); assert(results.size()==2); tick(b,149); assert(uart.tx.substr(uart.tx.size()-4)=="2ho0");
    tick(b,1); assert(uart.tx.substr(uart.tx.size()-3)=="2gs"); uart.push("2GS09\r\n"); tick(b,1); tick(b,150);
    uart.push("2GS00\r\n"); tick(b,1); tick(b); assert(uart.tx.substr(uart.tx.size()-3)=="2gp");
    uart.push("2PO00000000\r\n"); tick(b,1); assert(results.size()==3 && results.back().positionAfterPoll);
    assert(b.setOffset('0',100,cb,&results)==E::None); tick(b); uart.push("0GS04\r\n"); tick(b,1);
    assert(results.back().error==E::Device && results.back().status==4);
    assert(b.getOffset('1',cb,&results)==E::None); tick(b); uart.push("1HO00000010\r\n"); tick(b,1); assert(results.back().position==16);
    // USB raw request, byte fragments; autonomous callback does not leak to USB.
    usb.push("0g"); bridge.update(); usb.push("p\r\n"); bridge.update(); tick(b); uart.push("0PO0000000A\r\n"); tick(b,1);
    bridge.update(); bridge.update(); assert(usb.tx=="0PO0000000A\r\n");
    assert(b.getStatus('1',cb,&results)==E::None); tick(b); uart.push("1GS00\r\n"); tick(b,1); bridge.update(); assert(usb.tx=="0PO0000000A\r\n");
    // Busy followed by spontaneous PO between polls.
    assert(b.moveAbsolute('0',10,cb,&results)==E::None); tick(b); uart.push("0GS09\r\n"); tick(b,1); uart.push("0PO0000000A\r\n"); tick(b,1); assert(results.back().position==10 && !results.back().positionAfterPoll);
    // Timeout stops dispatch, cancels remaining requests, never repeats a move.
    assert(b.getPosition('0',cb,&results)==E::None); assert(b.getPosition('2',cb,&results)==E::None); tick(b); const auto tx=uart.tx;
    tick(b,1501); assert(b.faulted()); assert(results[results.size()-2].error==E::Timeout && results.back().error==E::Cancelled);
    uart.push("0PO00000000\r\n"); tick(b); assert(uart.tx==tx && b.getStatus('1')==E::Fault);
    // Queue limit and millis counter wrap.
    HardwareSerial u2; ELLBus b2(u2); mockMillis=0xFFFFFFF0; b2.begin();
    for(int i=0;i<8;i++) assert(b2.getPosition('0')==E::None);
    assert(b2.getPosition('0')==E::Full); tick(b2); assert(u2.tx=="0gp");
    // Invalid USB input, partial timeout, and nonblocking output backpressure.
    HardwareSerial u3,h3; ELLBus b3(u3); ELLUsbBridge br3(h3,b3); b3.begin();
    h3.push("x0ma00000020\n"); br3.update(); br3.update(); assert(h3.tx=="!ELL INVALID\r\n" && u3.tx.empty());
    h3.tx.clear(); h3.push("0g"); br3.update(); mockMillis+=251; br3.update(); h3.space=0; br3.update(); assert(h3.tx.empty()); h3.space=128; br3.update(); assert(h3.tx=="!ELL INVALID\r\n");
    std::cout << "All mock UART tests passed\n";
}
