#pragma once
#include <stdbool.h>
#include <stdint.h>

typedef struct {
    float left;
    float right;
} EeveeStereoFrame;

typedef struct {
    uint32_t generation;
    uint32_t sampleRate;
} EeveeInstrumentalStream;

bool EeveeInstrumentalAvailable(void);
bool EeveeInstrumentalEnable(void);
bool EeveeInstrumentalEnableMelBand(void);
bool EeveeInstrumentalEnableImmediate(void);
void EeveeInstrumentalDisable(void);
void EeveeInstrumentalReset(void);
void EeveeInstrumentalSetPlaying(bool playing);
void EeveeInstrumentalSetAppActive(bool active);
uint32_t EeveeInstrumentalDelayMs(void);
EeveeInstrumentalStream EeveeInstrumentalCurrentStream(void);
uint32_t EeveeInstrumentalRead(uint32_t generation, EeveeStereoFrame *output, uint32_t count);
uint32_t EeveeInstrumentalWrite(uint32_t generation, const EeveeStereoFrame *input,
                                 uint32_t count, uint64_t position);
uint32_t EeveeInstrumentalStatus(void);
