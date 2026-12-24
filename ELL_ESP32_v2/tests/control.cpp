#include "../ELL_ESP32/CommandRouter.h"
#include <cassert>
#include <iostream>
#include <string>
#include <cmath>
uint32_t mockMillis=0;
// Simulated ELL14: reports encoder position modulo a turn; home offset in absolute counts.
struct Rig{
    HardwareSerial wire,usb; ELLBus bus; PowerControl power; CommandRouter router;
    int32_t offset=Optics::counts(12),saved=offset,physical=offset,original=offset;
    double minPhys=original+Optics::counts(1.2),background=135,amp=15000;
    size_t tx=0;bool invertOffset=false,drop=false;int writes=0,saveCount=0;
    Rig():bus(wire),power(bus),router(usb,bus,power){bus.begin();}
    std::string hex(int32_t v){char b[12];snprintf(b,sizeof b,"%08lX",static_cast<unsigned long>(static_cast<uint32_t>(v)));return b;}
    int32_t getPos(){int32_t p=(physical-offset)%262144;return p<0?p+262144:p;}
    void emulate(){
        if(tx>=wire.tx.size())return;
        std::string c=wire.tx.substr(tx);tx=wire.tx.size();++writes;
        if(drop)return;
        auto op=c.substr(1,2);std::string r(1,c[0]);
        if(op=="go")r+="HO"+hex(offset);
        else if(op=="gp")r+="PO"+hex(getPos());
        else if(op=="gs")r+="GS00";
        else if(op=="ho"){physical=invertOffset?2*original-offset:offset; r+="PO00000000";}
        else if(op=="mr"){
            auto d=static_cast<int32_t>(std::stoul(c.substr(3),nullptr,16));physical+=d;
            int32_t p=invertOffset?(physical-(2*original-offset))%262144:getPos();if(p<0)p+=262144;r+="PO"+hex(p);
        }
        else if(op=="so"){offset=static_cast<int32_t>(std::stoul(c.substr(3),nullptr,16));r+="GS00";}
        else if(op=="us"){saved=offset;++saveCount;r+="GS00";}
        else assert(false);
        wire.push(r+"\r\n");
    }
    void tick(int dt=5){mockMillis+=dt;
        double val=background+amp*Optics::fraction((physical-minPhys)/Optics::CountsPerDegree);
        power.onADC(static_cast<int16_t>(lround(val)));
        router.update();bus.update();emulate();power.update();
    }
    void runUntilIdle(){for(int i=0;i<20000&&power.active();++i)tick();assert(!power.active());}
    std::string command(const char *s){usb.tx.clear();usb.push(s);for(int i=0;i<1000&&usb.tx.find("\r\n")==std::string::npos;++i)tick();assert(usb.tx.find("\r\n")!=std::string::npos);return usb.tx;}
};
int main(){
    {double x[5]={-2,-1,0,1,2},y[5];for(int i=0;i<5;++i)y[i]=100+5*(x[i]-.7)*(x[i]-.7);Optics::Fit f;assert(Optics::fit(x,y,5,f));assert(fabs(f.x-.7)<1e-8&&fabs(f.y-100)<1e-8);assert(fabs(Optics::nextDelta(89,0,100)-1)<1e-8);assert(fabs(Optics::nextDelta(-10,25,100)+5)<1e-8);}
    Rig r;r.tick();assert(r.command("@F 0.9\n")=="@OK\r\n");assert(r.power.f==.9);assert(r.command("@F 1\n")=="@ERR REJECTED\r\n");
    assert(r.command("@K 0.0005\n")=="@OK\r\n");assert(r.command("@START\n")=="@ERR REJECTED\r\n");
    assert(r.command("@ZERO\n")=="@OK\r\n");assert(r.command("0gp")=="!ELL AXIS_LOCKED\r\n");r.runUntilIdle();
    std::cout<<"Cal state="<<r.power.modeName()<<" reason="<<r.power.reason<<" min="<<r.power.minimum<<" bg="<<r.power.background<<" amp="<<r.power.amplitude<<"\n";
    assert(r.power.calibrated&&r.saveCount==1&&fabs((r.saved-r.minPhys)/Optics::CountsPerDegree)<.05);
    assert(fabs(r.power.background-r.background)<3);assert(fabs(r.power.amplitude-r.amp)<r.amp*.03);
    assert(r.command("@TARGET MW 2.0\n")=="@OK\r\n");assert(r.command("@START\n")=="@OK\r\n");
    for(int i=0;i<4000;++i)r.tick();
    double p=r.amp*Optics::fraction((r.physical-r.minPhys)/Optics::CountsPerDegree);
    std::cout<<"Stab p="<<p<<" state="<<r.power.modeName()<<" reason="<<r.power.reason<<"\n";
    assert(r.power.mode==PowerControl::Mode::Stabilization&&fabs(p-4000)<100);
    r.amp*=.8;for(int i=0;i<4000;++i)r.tick();p=r.amp*Optics::fraction((r.physical-r.minPhys)/Optics::CountsPerDegree);
    assert(fabs(p-4000)<100);assert(r.command("@STOP\n")=="@OK\r\n");r.runUntilIdle();int n=r.writes;for(int i=0;i<200;++i)r.tick();assert(r.writes==n);
    assert(r.command("1gp").find("1PO")==0);assert(r.command("@ID 1\n")=="@OK\r\n");assert(!r.power.calibrated);
    Rig wrong;wrong.invertOffset=true;wrong.tick();assert(wrong.power.calibrate());wrong.runUntilIdle();
    std::cout<<"Wrong sign state="<<wrong.power.modeName()<<" reason="<<wrong.power.reason<<"\n";
    assert(wrong.power.calibrated&&wrong.saveCount==1&&fabs((2*wrong.original-wrong.saved-wrong.minPhys)/Optics::CountsPerDegree)<.05);
    Rig drift;drift.tick();assert(drift.power.calibrate());for(int i=0;i<20000&&drift.power.active();++i){drift.tick();if(drift.offset!=drift.original)drift.background=635;}assert(!drift.power.calibrated&&drift.saveCount==0&&drift.offset==drift.original);
    Rig bad;bad.minPhys=bad.original+Optics::counts(8);bad.tick();assert(bad.power.calibrate());bad.runUntilIdle();assert(!bad.power.calibrated&&bad.saveCount==0&&bad.offset==bad.original);
    Rig cancelled;cancelled.tick();assert(cancelled.power.calibrate());for(int i=0;i<130;++i)cancelled.tick();assert(cancelled.power.abortCalibration());cancelled.runUntilIdle();assert(!cancelled.power.calibrated&&cancelled.saveCount==0);
    Rig missing;missing.tick();missing.drop=true;assert(missing.power.calibrate());missing.runUntilIdle();assert(missing.bus.faulted()&&!missing.power.calibrated&&missing.saveCount==0);
    std::cout<<"All control and router simulations passed\n";
}
