#pragma once
#include <math.h>
#include <stdint.h>
namespace Optics {
constexpr double PI = 3.14159265358979323846;
constexpr double CountsPerDegree = 262144.0 / 360.0;
inline double clamp(double v,double lo,double hi) { return v<lo?lo:(v>hi?hi:v); }
inline double angle(int32_t counts) {
    double a=fmod(counts/CountsPerDegree,360.0); if(a>=180) a-=360; if(a< -180) a+=360; return a;
}
inline double difference(double a,double b) {
    double d=fmod(a-b,360.0); if(d>=180) d-=360; if(d< -180) d+=360; return d;
}
inline int32_t counts(double deg) { return static_cast<int32_t>(lround(deg*CountsPerDegree)); }
inline double fraction(double deg) { double s=sin(2*deg*PI/180); return s*s; }
struct Fit { double a=0,b=0,c=0,x=0,y=0,rms=0,span=0; };
// Least squares in degrees. Fit actual encoder coordinates, not nominal steps.
inline bool fit(const double *x,const double *y,int n,Fit &f) {
    if(n<3) return false;
    double m[3][4]={}; double mn=y[0],mx=y[0];
    for(int i=0;i<n;++i) {
        if(!isfinite(x[i])||!isfinite(y[i])) return false;
        double p[3]={x[i]*x[i],x[i],1};
        for(int j=0;j<3;++j) { for(int k=0;k<3;++k) m[j][k]+=p[j]*p[k]; m[j][3]+=p[j]*y[i]; }
        if(y[i]<mn) mn=y[i];
        if(y[i]>mx) mx=y[i];
    }
    for(int j=0;j<3;++j) {
        int best=j; for(int k=j+1;k<3;++k) if(fabs(m[k][j])>fabs(m[best][j])) best=k;
        if(fabs(m[best][j])<1e-10) return false;
        if(best!=j) for(int k=0;k<4;++k){double z=m[j][k];m[j][k]=m[best][k];m[best][k]=z;}
        double d=m[j][j]; for(int k=j;k<4;++k)m[j][k]/=d;
        for(int i=0;i<3;++i) if(i!=j){d=m[i][j]; for(int k=j;k<4;++k)m[i][k]-=d*m[j][k];}
    }
    f.a=m[0][3];f.b=m[1][3];f.c=m[2][3];
    if(!(f.a>0))return false;
    f.x=-f.b/(2*f.a); f.y=f.c-f.b*f.b/(4*f.a);
    double ss=0;
    for(int i=0;i<n;++i){double e=y[i]-(f.a*x[i]*x[i]+f.b*x[i]+f.c);ss+=e*e;}
    f.rms=sqrt(ss/n);f.span=mx-mn;
    return isfinite(f.x)&&isfinite(f.y)&&isfinite(f.rms);
}
inline double amplitudeFromCurvature(double a) { const double k=2*PI/180;return a/(k*k); }
// Nearest equivalent angle, taking account of the HWP 90-degree periodicity.
inline double nextDelta(double current,double target,double amplitude) {
    if(!(amplitude>0)||!isfinite(target)||!isfinite(current))return NAN;
    double base=asin(sqrt(clamp(target/amplitude,0,1)))*90/PI;
    double best=1e9;
    for(int sign=-1;sign<=1;sign+=2) {
        double v=sign*base;
        double candidate=v+90.0*round((current-v)/90.0);
        double d=candidate-current; if(fabs(d)<fabs(best))best=d;
    }
    return best;
}
}
