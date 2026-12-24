#pragma once
#include "PowerControl.h"
#include <stdlib.h>
#include <stdarg.h>
#include <ctype.h>

// A single reader and writer of UART0. Host sends one request, waits for one line.
class CommandRouter {
public:
    CommandRouter(HardwareSerial &u,ELLBus &b,PowerControl &p):usb(u),bus(b),power(p){}
    void update(){
        if(outLen){int free=usb.availableForWrite();if(free>0){size_t n=outLen-outPos;if(n>static_cast<size_t>(free))n=free;outPos+=usb.write(reinterpret_cast<const uint8_t*>(out+outPos),n);if(outPos==outLen)outLen=outPos=0;}return;}
        if(pending)return;
        if((len||discard)&&millis()-lastByte>=500&&!usb.available()){len=0;discard=false;reply("@ERR INCOMPLETE");return;}
        for(int i=0;i<32&&usb.available()&&!pending&&!outLen;++i){
            int c=usb.read();if(c<0)break;lastByte=millis();
            if(c=='\r'||c=='\n'){
                if(discard){discard=false;len=0;reply("@ERR INVALID");}
                else if(len){if(in[0]=='@')own();else reply("!ELL INVALID");len=0;}
                continue;
            }
            if(discard)continue;
            if(len==0&&c!='@'&&!bus.validAddress(static_cast<char>(c))){discard=true;continue;}
            if(len>=sizeof(in)-1){discard=true;len=0;continue;}
            in[len++]=static_cast<char>(c);in[len]=0;
            if(in[0]=='@'||len<3)continue;
            uint8_t expected=ELLBus::commandLength(in);
            if(!expected){discard=true;len=0;continue;}
            if(len==expected){raw();len=0;}
        }
    }
private:
    HardwareSerial &usb;ELLBus &bus;PowerControl &power;
    char in[96]={},out[384]={};size_t len=0,outLen=0,outPos=0;
    uint32_t lastByte=0;bool pending=false,discard=false;
    void reply(const char *fmt,...){
        va_list args;va_start(args,fmt);int n=vsnprintf(out,sizeof(out)-2,fmt,args);va_end(args);
        if(n<0||static_cast<size_t>(n)>=sizeof(out)-2){strcpy(out,"@ERR OUTPUT");n=strlen(out);}
        out[n++]='\r';out[n++]='\n';out[n]=0;outLen=n;outPos=0;
    }
    static void rawDone(const ELLBus::Result &r,void *ctx){auto *self=static_cast<CommandRouter*>(ctx);self->pending=false;if(r.reply[0])self->reply("%s",r.reply);else self->reply("!ELL %s",ELLBus::errorName(r.error));}
    void raw(){
        if(in[0]==power.address&&power.active()){reply("!ELL AXIS_LOCKED");return;}
        auto e=bus.submit(in,rawDone,this);
        if(e!=ELLBus::Error::None){reply("!ELL %s",ELLBus::errorName(e));return;}
        pending=true;
        if(in[0]==power.address&&in[1]=='s'&&in[2]=='o')power.invalidate();
    }
    static bool number(const char *s,double &v){char *end=nullptr;v=strtod(s,&end);if(end==s||!isfinite(v))return false;while(*end&&isspace(static_cast<unsigned char>(*end)))++end;return *end==0;}
    void ok(bool v){reply(v?"@OK":"@ERR REJECTED");}
    void own(){
        double v;
        if(!strcmp(in,"@ADC?")){if(power.adcFresh())reply("@ADC %d",power.lastADC);else reply("@ERR ADC_STALE");}
        else if(!strcmp(in,"@AVG?")){if(power.adcFresh())reply("@AVG %.6f",power.average);else reply("@ERR ADC_STALE");}
        else if(!strcmp(in,"@NET?")){if(power.calibrated&&power.adcFresh())reply("@NET %.6f",power.corrected());else reply("@ERR NO_CAL");}
        else if(!strcmp(in,"@POWER?")){if(power.calibrated&&power.adcFresh()&&power.gain>0)reply("@POWER %.6f",power.corrected()*power.gain);else reply("@ERR NO_CAL_OR_K");}
        else if(!strcmp(in,"@F?"))reply("@F %.8g",power.f);
        else if(!strncmp(in,"@F ",3))ok(number(in+3,v)&&power.setF(v));
        else if(!strcmp(in,"@K?"))reply("@K %.9g",power.gain);
        else if(!strncmp(in,"@K ",3))ok(number(in+3,v)&&power.setGain(v));
        else if(!strcmp(in,"@ID?"))reply("@ID %c",power.address);
        else if(!strncmp(in,"@ID ",4))ok(strlen(in)==5&&power.select(in[4]));
        else if(!strcmp(in,"@TARGET?")){if(power.targetValid)reply("@TARGET %s %.8g",power.targetMW?"MW":"ADC",power.target);else reply("@ERR NO_TARGET");}
        else if(!strncmp(in,"@TARGET ADC ",12))ok(number(in+12,v)&&power.setTarget(v,false));
        else if(!strncmp(in,"@TARGET MW ",11))ok(number(in+11,v)&&power.setTarget(v,true));
        else if(!strcmp(in,"@ZERO"))ok(power.calibrate());
        else if(!strcmp(in,"@START"))ok(power.start());
        else if(!strcmp(in,"@STOP"))ok(power.stop());
        else if(!strcmp(in,"@ABORT"))ok(power.abortCalibration());
        else if(!strcmp(in,"@STATUS?"))reply("@STATUS MODE=%s REASON=%s ID=%c CAL=%d ADC=%d BUSFAULT=%d POINT=%d ANGLE=%.5f",power.modeName(),power.reason,power.address,power.calibrated,power.adcFresh(),bus.faulted(),power.scanIndex,power.theta);
        else if(!strcmp(in,"@CAL?"))reply("@CAL VALID=%d OLD_VALID=%d OLD=%ld NEW_VALID=%d NEW=%ld MIN=%.6f BG=%.6f AMP=%.6f RMS=%.6f",power.calibrated,power.oldValid,static_cast<long>(power.oldOffset),power.newValid,static_cast<long>(power.newOffset),power.minimum,power.background,power.amplitude,power.fitRms);
        else reply("@ERR UNKNOWN");
    }
};
