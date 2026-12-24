#pragma once
#include "Wire.h"
#include <stdint.h>
#define GAIN_ONE 0
#define RATE_ADS1115_250SPS 0
#define ADS1X15_REG_CONFIG_MUX_SINGLE_0 0
class Adafruit_ADS1115{public:bool begin(uint8_t,TwoWire*){return true;}void setGain(int){}void setDataRate(int){}void startADCReading(int,bool){}int16_t getLastConversionResults(){return 0;}};
