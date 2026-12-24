#include <Arduino.h>
#include <Wire.h>
#include <Adafruit_ADS1X15.h>
#include "ELLBus.h"
#include "PowerControl.h"
#include "CommandRouter.h"

// Change these to match existing wiring BEFORE upload.
constexpr int READY_PIN = 27; // ALERT/RDY (open-drain, external pull-up to 3.3V)
constexpr int SDA_PIN = 21, SCL_PIN = 22;
constexpr int ELL_RX_PIN = 16, ELL_TX_PIN = 17;
constexpr uint8_t ADC_ADDRESS = 0x48;
constexpr unsigned long USB_BAUD = 115200;
Adafruit_ADS1115 ads;
ELLBus ell(Serial2, "012");
PowerControl power(ell);
CommandRouter router(Serial,ell,power);
volatile bool new_data=false;
portMUX_TYPE adcMux=portMUX_INITIALIZER_UNLOCKED;
bool adcStarted=false;
void IRAM_ATTR NewDataReadyISR(){portENTER_CRITICAL_ISR(&adcMux);new_data=true;portEXIT_CRITICAL_ISR(&adcMux);}
bool checkNewData(){portENTER_CRITICAL(&adcMux);bool v=new_data;new_data=false;portEXIT_CRITICAL(&adcMux);return v;}
void setup(){
    Serial.begin(USB_BAUD);
    ell.begin(ELL_RX_PIN,ELL_TX_PIN);
    Wire.begin(SDA_PIN,SCL_PIN);
    Wire.setClock(400000);
    if(ads.begin(ADC_ADDRESS,&Wire)){
        ads.setGain(GAIN_ONE); // change to match your detector/input and previous sketch
        ads.setDataRate(RATE_ADS1115_250SPS);
        pinMode(READY_PIN,INPUT);
        attachInterrupt(digitalPinToInterrupt(READY_PIN),NewDataReadyISR,FALLING);
        ads.startADCReading(ADS1X15_REG_CONFIG_MUX_SINGLE_0,true);
        adcStarted=true;
    }
    // No Wi-Fi, no HTTP, no autonomous motion until a command is received.
    // Keep existing unrelated shutter setup/logic separate; this code does not control it.
}
void loop(){
    if(adcStarted&&checkNewData())power.onADC(ads.getLastConversionResults());
    router.update();
    ell.update();
    power.update();
}
