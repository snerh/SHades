#pragma once
#include "ELLBus.h"
#include "OpticsMath.h"
#include <math.h>
#include <stdio.h>
#include <string.h>

// Closed, Class-1 system only. No actuation on boot. Hardware protection independent.
class PowerControl {
public:
    enum class Mode { Idle, Calibration, Stabilization, Rollback, Error };
    static constexpr uint32_t SettleMs=80, PeriodMs=250, ADCMaxAgeMs=500;
    static constexpr int ScanN=13, VerifyN=3, CalSamples=32, ControlSamples=16;
    explicit PowerControl(ELLBus &b): bus(b) {}
    double f=0.95, average=0, gain=0, background=0, amplitude=0, target=0;
    int16_t lastADC=0;
    bool adcValid=false, calibrated=false, targetValid=false, targetMW=false;
    char address='0';
    Mode mode=Mode::Idle;
    const char *reason="NONE";
    int32_t oldOffset=0,newOffset=0;
    bool oldValid=false, newValid=false;
    double minimum=0, fitRms=0, theta=0;
    int scanIndex=0;
    bool active() const { return mode==Mode::Calibration || mode==Mode::Stabilization || mode==Mode::Rollback; }
    bool adcFresh() const { return adcValid && millis()-lastSample<ADCMaxAgeMs; }
    const char *modeName() const {
        switch(mode){case Mode::Idle:return "IDLE";case Mode::Calibration:return "CAL";case Mode::Stabilization:return "STAB";case Mode::Rollback:return "ROLLBACK";default:return "ERROR";}
    }
    double corrected() const { return average-background; }
    double targetCounts() const { return targetMW ? (gain>0?target/gain:NAN):target; }
    bool select(char a) {
        if(active()||!bus.idle()||!bus.validAddress(a))return false;
        if(address!=a){calibrated=false;oldValid=newValid=false;background=amplitude=0;address=a;}
        return true;
    }
    void invalidate() { calibrated=false; }
    bool setF(double x){if(!isfinite(x)||x<0||x>=1)return false;f=x;return true;}
    bool setGain(double x){if(active()||!isfinite(x)||x<=0)return false;gain=x;return true;}
    bool setTarget(double x,bool mw){
        if(!isfinite(x)||x<0||(mw&&(gain<=0||x>10.0)))return false;
        double counts=mw?x/gain:x;
        if(!isfinite(counts)||counts>32767||(gain>0&&counts*gain>10.0))return false;
        target=x;targetMW=mw;targetValid=true;return true;
    }
    void onADC(int16_t v) {
        lastADC=v;lastSample=millis();
        if(!adcValid){adcValid=true;average=v;}else average=f*average+(1-f)*v;
        if(sampleState() && millis()-sampleStart>=SettleMs && ns<sampleGoal){
            if(v>=32760||v<=-32760){saturated=true;return;}
            sum+=v;++ns;
        }
    }
    bool calibrate() {
        if(active()||!bus.idle()||!adcFresh())return false;
        mode=Mode::Calibration;reason="NONE";calibrated=false;oldValid=newValid=false;changed=false;alternateTried=false;abortRequested=false;stopRequested=false;scanIndex=0;
        stage=Stage::OldOffset; return submit(bus.getOffset(address,done,this));
    }
    bool start() {
        if(active()||!bus.idle()||!adcFresh()||!calibrated||!targetValid||!isfinite(targetCounts())||targetCounts()>32767||(gain>0&&targetCounts()*gain>10.0))return false;
        mode=Mode::Stabilization;reason="NONE";abortRequested=false;stopRequested=false;
        stage=Stage::InitialPosition;return submit(bus.getPosition(address,done,this));
    }
    bool stop() { // stop scheduling; already-issued move may finish
        if(mode!=Mode::Stabilization)return false;
        stopRequested=true;return true;
    }
    bool abortCalibration(){if(mode!=Mode::Calibration||stage==Stage::Save||stage==Stage::FinalOffset)return false;abortRequested=true;return true;}
    void update() {
        if(!active())return;
        if(mode!=Mode::Rollback&&!adcFresh()&&!stopRequested){abortRequested=true;reason="ADC_STALE";}
        if(pending)return;
        if(ready){ready=false;
            if(!result.ok()){fail(ELLBus::errorName(result.error));return;}
            if(mode==Mode::Rollback){handleRollback();return;}
            if(stopRequested&&mode==Mode::Stabilization){finishStop();return;}
            if(abortRequested&&stage!=Stage::Save&&stage!=Stage::FinalOffset){fail(strcmp(reason,"NONE")==0?"ABORTED":reason);return;}
            handleResult();return;
        }
        if(stopRequested&&mode==Mode::Stabilization){finishStop();return;}
        if(abortRequested&&mode!=Mode::Rollback){fail(strcmp(reason,"NONE")==0?"ABORTED":reason);return;}
        if(sampleState()){
            if(saturated){fail("ADC_SATURATED");return;}
            if(millis()-sampleStart>2500){fail("SAMPLE_TIMEOUT");return;}
            if(ns>=sampleGoal && (stage!=Stage::ControlSample || millis()-controlStart>=PeriodMs))handleSample(sum/ns);
        }
    }
private:
    enum class Stage { None, OldOffset, HomeOld, ScanMove, ScanSample, SetNew, ReadNew, HomeNew,
        VerifyMove, VerifySample, HomeFinal, Save, FinalOffset, InitialPosition, ControlMove, ControlSample,
        RestoreSet, RestoreRead, RestoreHome };
    ELLBus &bus;
    Stage stage=Stage::None;
    ELLBus::Result result;
    bool pending=false,ready=false,changed=false,alternateTried=false,stopRequested=false,abortRequested=false,saturated=false;
    uint32_t lastSample=0,sampleStart=0,controlStart=0;
    int ns=0,sampleGoal=0;
    double sum=0,expected=0,xx[ScanN]={},yy[ScanN]={},vx[VerifyN]={},vy[VerifyN]={};
    Optics::Fit calibration;
    bool sampleState() const { return stage==Stage::ScanSample||stage==Stage::VerifySample||stage==Stage::ControlSample; }
    static void done(const ELLBus::Result &r,void *ctx){auto *self=static_cast<PowerControl*>(ctx);self->result=r;self->pending=false;self->ready=true;}
    bool submit(ELLBus::Error e){if(e!=ELLBus::Error::None){fail(ELLBus::errorName(e));return false;}pending=true;return true;}
    void finishStop(){mode=Mode::Idle;stage=Stage::None;reason="STOPPED";stopRequested=false;}
    void fail(const char *why){
        reason=why;
        if(mode==Mode::Rollback){mode=Mode::Error;stage=Stage::None;reason="RESTORE_FAILED";return;}
        if(mode==Mode::Calibration){calibrated=false;
            if(changed&&!bus.faulted()){
                mode=Mode::Rollback;stage=Stage::RestoreSet;
                if(bus.setOffset(address,oldOffset,done,this)==ELLBus::Error::None){pending=true;return;}
                reason="RESTORE_FAILED";
            }else if(changed)reason="OFFSET_UNCERTAIN";
        }
        mode=Mode::Error;stage=Stage::None;
    }
    void beginSample(Stage s,int n){stage=s;ns=0;sum=0;sampleGoal=n;sampleStart=millis();saturated=false;}
    bool position(){if(!result.hasPosition){fail("NO_POSITION");return false;}theta=Optics::angle(result.position);return true;}
    bool verifyPose(){if(!position())return false;if(fabs(Optics::difference(theta,expected))>0.20){fail("POSITION_MISMATCH");return false;}return true;}
    void move(double x,Stage s){expected=x;stage=s;double d=Optics::difference(x,theta);
        // If already in position, no redundant command needed.
        if(fabs(d)<0.002){if(s==Stage::ScanMove)beginSample(Stage::ScanSample,CalSamples);else if(s==Stage::VerifyMove)beginSample(Stage::VerifySample,CalSamples);else beginSample(Stage::ControlSample,ControlSamples);return;}
        submit(bus.moveRelative(address,Optics::counts(d),done,this));
    }
    void home(Stage s){stage=s;submit(bus.home(address,false,done,this));}
    void handleResult(){
        switch(stage){
            case Stage::OldOffset:
                if(!result.hasPosition){fail("NO_OFFSET");return;}oldOffset=result.position;oldValid=true;home(Stage::HomeOld);break;
            case Stage::HomeOld:
                if(!position())return;
                if(fabs(theta)>0.20){fail("HOME_NOT_ZERO");return;}
                scanIndex=0;move(-3.0,Stage::ScanMove);break;
            case Stage::ScanMove:if(verifyPose())beginSample(Stage::ScanSample,CalSamples);break;
            case Stage::SetNew:stage=Stage::ReadNew;submit(bus.getOffset(address,done,this));break;
            case Stage::ReadNew:
                if(!result.hasPosition||result.position!=newOffset){fail("OFFSET_READBACK");return;}home(Stage::HomeNew);break;
            case Stage::HomeNew:
                if(!position())return;
                if(fabs(theta)>0.20){fail("HOME_NOT_ZERO");return;}scanIndex=0;move(-1,Stage::VerifyMove);break;
            case Stage::VerifyMove:if(verifyPose())beginSample(Stage::VerifySample,CalSamples);break;
            case Stage::HomeFinal:
                if(!position())return;
                if(fabs(theta)>0.20){fail("HOME_NOT_ZERO");return;}
                stage=Stage::Save;submit(bus.saveUserData(address,done,this));break;
            case Stage::Save:
                // Save was accepted; do not silently undo a successful EEPROM write.
                changed=false;stage=Stage::FinalOffset;submit(bus.getOffset(address,done,this));break;
            case Stage::FinalOffset:
                if(!result.hasPosition||result.position!=newOffset){fail("SAVED_OFFSET_READBACK");return;}
                if(!adcFresh()){fail("ADC_STALE");return;}
                calibrated=true;background=calibration.y;amplitude=Optics::amplitudeFromCurvature(calibration.a);
                mode=Mode::Idle;stage=Stage::None;reason="CAL_OK";break;
            case Stage::InitialPosition:
                if(position()){controlStart=millis();beginSample(Stage::ControlSample,ControlSamples);}break;
            case Stage::ControlMove:
                if(verifyPose())beginSample(Stage::ControlSample,ControlSamples);
                break;
            default:fail("BAD_STAGE");break;
        }
    }
    void handleRollback(){
        switch(stage){
            case Stage::RestoreSet:stage=Stage::RestoreRead;submit(bus.getOffset(address,done,this));break;
            case Stage::RestoreRead:
                if(!result.hasPosition||result.position!=oldOffset){fail("RESTORE_READBACK");return;}home(Stage::RestoreHome);break;
            case Stage::RestoreHome:
                if(!result.hasPosition||fabs(Optics::angle(result.position))>0.20){fail("RESTORE_HOME");return;}
                changed=false;mode=Mode::Error;stage=Stage::None;break;
            default:fail("RESTORE_STAGE");break;
        }
    }
    void handleSample(double y){
        if(stage==Stage::ScanSample){
            xx[scanIndex]=theta;yy[scanIndex]=y;++scanIndex;
            if(scanIndex<ScanN){move(-3+0.5*scanIndex,Stage::ScanMove);return;}
            if(!Optics::fit(xx,yy,ScanN,calibration)||fabs(calibration.x)>2.70||calibration.span<4||calibration.rms>0.10*calibration.span){fail("BAD_MINIMUM_FIT");return;}
            minimum=calibration.x;fitRms=calibration.rms;
            double a=Optics::amplitudeFromCurvature(calibration.a);
            if(!isfinite(a)||a<4){fail("BAD_AMPLITUDE");return;}
            // Sign convention is checked optically before saving. No blind write to EEPROM.
            int64_t n=static_cast<int64_t>(oldOffset)+Optics::counts(minimum);
            if(n<=Optics::counts(0.7)||n>=Optics::counts(360)){
                n=static_cast<int64_t>(oldOffset)-Optics::counts(minimum);alternateTried=true;
                if(n<=Optics::counts(0.7)||n>=Optics::counts(360)){fail("OFFSET_RANGE");return;}
            }
            newOffset=static_cast<int32_t>(n);newValid=true;changed=true;stage=Stage::SetNew;submit(bus.setOffset(address,newOffset,done,this));return;
        }
        if(stage==Stage::VerifySample){
            vx[scanIndex]=theta;vy[scanIndex]=y;++scanIndex;
            if(scanIndex<VerifyN){move(-1+scanIndex,Stage::VerifyMove);return;}
            Optics::Fit v;
            if(!Optics::fit(vx,vy,VerifyN,v)||fabs(v.x)>0.30||v.span<2||fabs(v.y-calibration.y)>fmax(4.0,3*calibration.rms+calibration.span*0.05)){
                // Some coordinate conventions may use the opposite sign. Try once,
                // and only accept either candidate after a new optical verification.
                int64_t other=static_cast<int64_t>(oldOffset)-Optics::counts(minimum);
                if(!alternateTried&&fabs(minimum)>0.15&&other>Optics::counts(0.7)&&other<Optics::counts(360)&&other!=newOffset){
                    alternateTried=true;newOffset=static_cast<int32_t>(other);stage=Stage::SetNew;
                    submit(bus.setOffset(address,newOffset,done,this));return;
                }
                fail("ZERO_VERIFICATION");return;
            }
            home(Stage::HomeFinal);return;
        }
        double measured=y-background;
        double t=targetCounts();
        if(!isfinite(t)||t<0||t>32767||(gain>0&&t*gain>10.0)){fail("TARGET_RANGE");return;}
        if(measured<-fmax(4.0,3*fitRms)){fail("BELOW_BACKGROUND");return;}
        double q=Optics::fraction(theta);
        if(q>=0.02&&measured>0){double estimate=measured/q;if(estimate>0&&isfinite(estimate))amplitude=0.8*amplitude+0.2*Optics::clamp(estimate,0.25*amplitude,4*amplitude);}
        if(!(amplitude>0)||t>amplitude+fmax(4.0,0.02*amplitude)){fail("TARGET_UNREACHABLE");return;}
        controlStart=millis();
        if(fabs(t-measured)<=fmax(2.0,0.005*t)){beginSample(Stage::ControlSample,ControlSamples);return;}
        double d=Optics::nextDelta(theta,t,amplitude);
        if(!isfinite(d)){fail("CONTROL_MATH");return;}
        d=Optics::clamp(0.75*d,-2,2);
        if(fabs(d)<0.015){beginSample(Stage::ControlSample,ControlSamples);return;}
        move(theta+d,Stage::ControlMove);
    }
};
