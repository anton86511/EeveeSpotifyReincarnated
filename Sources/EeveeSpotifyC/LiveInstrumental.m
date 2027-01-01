#include "include/LiveInstrumental.h"
#include <AudioToolbox/AudioToolbox.h>
#include <dlfcn.h>
#include <mach/mach_time.h>
#include <math.h>
#include <stdatomic.h>
#include <stddef.h>

#define RING_SIZE (1u << 19)
#define RING_MASK (RING_SIZE - 1)
#define HQ4_DELAY_MS 8000u
#define MEL_BAND_DELAY_MS 5500u
#define TRANSITION_MS 20u
#define RECOVERY_MS 350u

typedef struct {
    EeveeStereoFrame frame;
    uint64_t position;
    uint32_t generation;
} WetFrame;

typedef void (*PCMCallback)(const void *, const AudioStreamBasicDescription *,
                            AudioBufferList *, UInt32);
typedef void (*SetPCMCallback)(PCMCallback);

static EeveeStereoFrame inputRing[RING_SIZE], dryDelay[RING_SIZE];
static WetFrame outputRing[RING_SIZE];
static _Atomic uint64_t inputWrite, inputRead, inputStart, outputWrite, outputRead;
static _Atomic uint32_t request, active, inputReady, rate, status;
typedef enum { EffectOff, EffectHQ4, EffectImmediate, EffectMelBand } EffectMode;
static _Atomic EffectMode effectMode;
static atomic_bool playing = true;
static atomic_bool appActive = true;
// Multiple AudioUnits can call concurrently. Only the first supported active
// source is admitted. Both ring producers and consumers have a single owner.
static atomic_flag rendering = ATOMIC_FLAG_INIT;
static const void *source;
static uint64_t sourceTime, position;
static _Atomic uint64_t switchAfterTicks;
static uint32_t wetFade;
static bool wetPlaying;
static float centerGain;
static float centerLow, centerHigh, centerLowAlpha, centerHighAlpha;
static uint32_t renderGeneration, renderRate;

static uint32_t effectDelayMs(EffectMode mode) {
    switch (mode) {
        case EffectHQ4: return HQ4_DELAY_MS;
        case EffectMelBand: return MEL_BAND_DELAY_MS;
        default: return 0;
    }
}

static SetPCMCallback resolveObserver(void) {
    return (SetPCMCallback)dlsym(RTLD_DEFAULT, "SpotifyAudioProbeSetInstrumentalObserver");
}

static EeveeStereoFrame attenuateCenter(EeveeStereoFrame frame) {
    const float center = 0.5f * (frame.left + frame.right);
    centerLow += centerLowAlpha * (center - centerLow);
    centerHigh += centerHighAlpha * (center - centerHigh);
    centerGain = fminf(1, centerGain + 1.0f / 256);
    const float reduction = (centerHigh - centerLow) * centerGain;
    return (EeveeStereoFrame){frame.left - reduction, frame.right - reduction};
}

// The producer writes positions in increasing order. Matching both endpoints
// proves this span has no missing or stale frames.
static bool hasWetSpan(uint64_t read, uint64_t end, const WetFrame *first, uint32_t count) {
    if (end - read < count) return false;
    const WetFrame *last = &outputRing[(read + count - 1) & RING_MASK];
    return last->generation == first->generation && last->position == first->position + count - 1;
}

static void render(const void *identity, const AudioStreamBasicDescription *format,
                   AudioBufferList *buffers, UInt32 count) {
    const EffectMode mode = atomic_load_explicit(&effectMode, memory_order_acquire);
    const uint32_t delayMs = effectDelayMs(mode);
    if (mode == EffectOff || !count ||
        (delayMs != 0 && atomic_load_explicit(&appActive, memory_order_relaxed) &&
         !atomic_load_explicit(&playing, memory_order_relaxed))) return;
    if (atomic_flag_test_and_set_explicit(&rendering, memory_order_acquire)) return;

    const uint64_t now = mach_absolute_time();
    if (source != identity && source && now - sourceTime < atomic_load_explicit(&switchAfterTicks, memory_order_relaxed)) goto done;
    const uint32_t generation = atomic_load_explicit(&request, memory_order_acquire);
    const bool planar = (format->mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0;
    const bool isFloat = (format->mFormatFlags & kAudioFormatFlagIsFloat) != 0;
    const bool validEncoding = isFloat ? format->mBitsPerChannel == 32 :
        (format->mBitsPerChannel == 16 && (format->mFormatFlags & kAudioFormatFlagIsSignedInteger));
    const unsigned width = isFloat ? sizeof(float) : sizeof(int16_t);
    if (format->mFormatID != kAudioFormatLinearPCM ||
        (format->mSampleRate != 44100 && format->mSampleRate != 48000) ||
        format->mChannelsPerFrame != 2 || !validEncoding ||
        !(format->mFormatFlags & kAudioFormatFlagIsPacked) ||
        (format->mFormatFlags & kAudioFormatFlagIsBigEndian) ||
        format->mBytesPerFrame != width * (planar ? 1 : 2) ||
        count > 8192 || buffers->mNumberBuffers != (planar ? 2u : 1u)) {
        if (renderGeneration == generation) atomic_fetch_add(&request, 1);
        atomic_store(&status, 4);
        goto done;
    }
    for (unsigned b = 0; b < buffers->mNumberBuffers; ++b) {
        if (!buffers->mBuffers[b].mData ||
            buffers->mBuffers[b].mDataByteSize < count * format->mBytesPerFrame ||
            buffers->mBuffers[b].mNumberChannels != (planar ? 1u : 2u)) goto done;
    }

    if (renderGeneration == generation && (source != identity || renderRate != format->mSampleRate)) {
        // The worker drops the old window when the output route/format changes.
        atomic_fetch_add(&request, 1);
        source = NULL;
        goto done;
    }
    uint64_t write = atomic_load_explicit(&inputWrite, memory_order_relaxed);
    uint64_t read = atomic_load_explicit(&outputRead, memory_order_relaxed);
    if (renderGeneration != generation) {
        renderGeneration = generation;
        renderRate = (uint32_t)format->mSampleRate;
        position = 0;
        wetFade = 0;
        wetPlaying = false;
        centerGain = 0;
        centerLow = centerHigh = 0;
        centerLowAlpha = 1 - expf(-6.2831853f * 160 / renderRate);
        centerHighAlpha = 1 - expf(-6.2831853f * 7000 / renderRate);
        read = atomic_load_explicit(&outputWrite, memory_order_acquire);
        atomic_store_explicit(&outputRead, read, memory_order_release);
        atomic_store_explicit(&inputStart, write, memory_order_relaxed);
        atomic_store_explicit(&rate, renderRate, memory_order_relaxed);
        atomic_store_explicit(&active, generation, memory_order_release);
    }
    source = identity;
    sourceTime = now;
    const bool immediate = mode == EffectImmediate;
    if (!immediate && atomic_load_explicit(&inputReady, memory_order_acquire) != generation) goto done;

    const uint64_t consumed = atomic_load_explicit(&inputRead, memory_order_acquire);
    if (!immediate && write + count - consumed > RING_SIZE) {
        // The worker fell behind by a full ring. Restart in passthrough on the next callback.
        atomic_fetch_add(&request, 1);
        atomic_store(&status, 3);
        goto done;
    }
    const uint64_t outputEnd = atomic_load_explicit(&outputWrite, memory_order_acquire);
    const uint64_t delay = (uint64_t)renderRate * delayMs / 1000;
    const uint32_t fadeFrames = renderRate * TRANSITION_MS / 1000;
    const uint32_t recoveryFrames = renderRate * RECOVERY_MS / 1000;
    uint32_t result = immediate ? 5 : 1;
    const unsigned stride = planar ? 1 : 2;
    void *left = buffers->mBuffers[0].mData;
    void *right = planar ? buffers->mBuffers[1].mData : left;
    for (UInt32 i = 0; i < count; ++i, ++position, ++write) {
        const unsigned l = i * stride, r = l + (planar ? 0 : 1);
        EeveeStereoFrame frame;
        if (isFloat) frame = (EeveeStereoFrame){ ((float *)left)[l], ((float *)right)[r] };
        else frame = (EeveeStereoFrame){ ((int16_t *)left)[l] / 32768.0f, ((int16_t *)right)[r] / 32768.0f };
        if (!isfinite(frame.left)) frame.left = 0;
        if (!isfinite(frame.right)) frame.right = 0;
        EeveeStereoFrame output = {0, 0};
        if (immediate) {
            output = attenuateCenter(frame);
            goto writeOutput;
        }

        inputRing[write & RING_MASK] = frame;
        dryDelay[position & RING_MASK] = frame;
        if (position >= delay) {
            const uint64_t due = position - delay;
            output = attenuateCenter(dryDelay[due & RING_MASK]);
            while (read < outputEnd) {
                const WetFrame *wet = &outputRing[read & RING_MASK];
                if (wet->generation != generation || wet->position < due) {
                    ++read;
                    continue;
                }
                if (wet->position == due) {
                    if (wetPlaying && !hasWetSpan(read, outputEnd, wet, fadeFrames + 1)) {
                        wetPlaying = false;
                    } else if (!wetPlaying && hasWetSpan(read, outputEnd, wet, recoveryFrames)) {
                        wetPlaying = true;
                    }
                    if (wetPlaying && wetFade < fadeFrames) ++wetFade;
                    else if (!wetPlaying && wetFade > 0) --wetFade;
                    const float gain = (float)wetFade / fadeFrames;
                    output.left += (wet->frame.left - output.left) * gain;
                    output.right += (wet->frame.right - output.right) * gain;
                    ++read;
                    result = wetPlaying || wetFade ? 2 : 3;
                    goto writeOutput;
                }
                break;
            }
            wetFade = 0;
            wetPlaying = false;
            result = 3;
        }
writeOutput:
        if (isFloat) {
            ((float *)left)[l] = fmaxf(-1, fminf(1, output.left));
            ((float *)right)[r] = fmaxf(-1, fminf(1, output.right));
        } else {
            ((int16_t *)left)[l] = (int16_t)(output.left >= 1 ? 32767 : output.left <= -1 ? -32768 : output.left * 32768);
            ((int16_t *)right)[r] = (int16_t)(output.right >= 1 ? 32767 : output.right <= -1 ? -32768 : output.right * 32768);
        }
    }
    if (!immediate) {
        atomic_store_explicit(&inputWrite, write, memory_order_release);
        atomic_store_explicit(&outputRead, read, memory_order_release);
    }
    atomic_store_explicit(&status, result, memory_order_relaxed);
done:
    atomic_flag_clear_explicit(&rendering, memory_order_release);
}

bool EeveeInstrumentalAvailable(void) { return resolveObserver() != NULL; }

static bool enableEffect(EffectMode mode) {
    SetPCMCallback set = resolveObserver();
    if (!set) return false;
    mach_timebase_info_data_t timebase;
    mach_timebase_info(&timebase);
    atomic_store(&switchAfterTicks, UINT64_C(350000000) * timebase.denom / timebase.numer);
    atomic_fetch_add(&request, 1);
    atomic_store(&status, 1);
    atomic_store_explicit(&effectMode, mode, memory_order_release);
    set(render);
    return true;
}

bool EeveeInstrumentalEnable(void) { return enableEffect(EffectHQ4); }

bool EeveeInstrumentalEnableMelBand(void) { return enableEffect(EffectMelBand); }

bool EeveeInstrumentalEnableImmediate(void) { return enableEffect(EffectImmediate); }

void EeveeInstrumentalDisable(void) {
    atomic_store_explicit(&effectMode, EffectOff, memory_order_release);
    SetPCMCallback set = resolveObserver();
    if (set) set(NULL);
}

void EeveeInstrumentalReset(void) {
    if (atomic_load(&effectMode) == EffectOff) return;
    atomic_fetch_add(&request, 1);
    atomic_store(&status, 1);
}

void EeveeInstrumentalSetPlaying(bool isPlaying) {
    atomic_store_explicit(&playing, isPlaying, memory_order_relaxed);
}

void EeveeInstrumentalSetAppActive(bool isActive) {
    atomic_store_explicit(&appActive, isActive, memory_order_relaxed);
}

uint32_t EeveeInstrumentalDelayMs(void) {
    const uint32_t delay = effectDelayMs(atomic_load(&effectMode));
    if (atomic_load(&request) != atomic_load(&active)) return 0;
    const uint32_t mode = atomic_load(&status);
    return mode >= 1 && mode <= 3 ? delay : 0;
}

EeveeInstrumentalStream EeveeInstrumentalCurrentStream(void) {
    uint32_t generation = atomic_load_explicit(&active, memory_order_acquire);
    if (!effectDelayMs(atomic_load(&effectMode)) || generation != atomic_load(&request)) return (EeveeInstrumentalStream){0, 0};
    return (EeveeInstrumentalStream){generation, atomic_load(&rate)};
}

uint32_t EeveeInstrumentalRead(uint32_t generation, EeveeStereoFrame *output, uint32_t count) {
    // The Swift worker is serial. Only it resets the input consumer's cursor.
    if (EeveeInstrumentalCurrentStream().generation != generation) return 0;
    if (atomic_load_explicit(&inputReady, memory_order_relaxed) != generation) {
        atomic_store_explicit(&inputRead, atomic_load(&inputStart), memory_order_relaxed);
        atomic_store_explicit(&inputReady, generation, memory_order_release);
    }
    uint64_t read = atomic_load_explicit(&inputRead, memory_order_relaxed);
    const uint64_t end = atomic_load_explicit(&inputWrite, memory_order_acquire);
    if (end - read < count) count = (uint32_t)(end - read);
    for (uint32_t i = 0; i < count; ++i) output[i] = inputRing[(read + i) & RING_MASK];
    atomic_store_explicit(&inputRead, read + count, memory_order_release);
    return count;
}

uint32_t EeveeInstrumentalWrite(uint32_t generation, const EeveeStereoFrame *input,
                                uint32_t count, uint64_t firstPosition) {
    if (EeveeInstrumentalCurrentStream().generation != generation) return 0;
    uint64_t write = atomic_load_explicit(&outputWrite, memory_order_relaxed);
    const uint64_t maxWrite = atomic_load_explicit(&outputRead, memory_order_acquire) + RING_SIZE;
    if (maxWrite - write < count) count = (uint32_t)(maxWrite - write);
    for (uint32_t i = 0; i < count; ++i) {
        outputRing[(write + i) & RING_MASK] = (WetFrame){input[i], firstPosition + i, generation};
    }
    atomic_store_explicit(&outputWrite, write + count, memory_order_release);
    return count;
}

uint32_t EeveeInstrumentalStatus(void) {
    return atomic_load_explicit(&status, memory_order_relaxed);
}
