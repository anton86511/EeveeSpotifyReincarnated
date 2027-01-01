#include <assert.h>
#include <stdio.h>
#include "../Sources/EeveeSpotifyC/LiveInstrumental.m"

enum { Frames = 256 };
static float samples[Frames * 2];
static EeveeStereoFrame incoming[Frames], instrumental[48000];
static const int unit;
static AudioStreamBasicDescription format = {
    .mSampleRate = 48000, .mFormatID = kAudioFormatLinearPCM,
    .mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
    .mBytesPerFrame = 8, .mChannelsPerFrame = 2, .mBitsPerChannel = 32,
};
static AudioBufferList buffer = {
    .mNumberBuffers = 1, .mBuffers = {{ 2, sizeof(samples), samples }},
};

static void play(float value) {
    for (unsigned i = 0; i < Frames * 2; ++i) samples[i] = value;
    render(&unit, &format, &buffer, Frames);
}

int main(void) {
    atomic_store(&request, 1);
    atomic_store(&effectMode, EffectHQ4);
    for (unsigned i = 0; i < 48000; ++i) instrumental[i] = (EeveeStereoFrame){0.25f, 0.3f};

    play(0.5f);
    assert(samples[0] == 0.5f);
    EeveeInstrumentalStream stream = EeveeInstrumentalCurrentStream();
    assert(stream.generation == 1 && stream.sampleRate == 48000);
    assert(EeveeInstrumentalRead(1, incoming, Frames) == 0);
    play(0.5f);
    assert(samples[0] == 0 && EeveeInstrumentalDelayMs() == 8000);
    assert(EeveeInstrumentalRead(1, incoming, Frames) == Frames);
    assert(incoming[0].left == 0.5f && incoming[0].right == 0.5f);
    const unsigned wetCount = 48 * RECOVERY_MS;
    const unsigned fadeCount = 48 * TRANSITION_MS;
    assert(EeveeInstrumentalWrite(1, instrumental, wetCount, 0) == wetCount);

    for (unsigned i = 1; i < 48000 * 8 / Frames; ++i) {
        play(0.8f);
        assert(samples[0] == 0);
        assert(EeveeInstrumentalRead(1, incoming, Frames) == Frames);
    }

    EeveeInstrumentalSetPlaying(false);
    play(0.7f);
    assert(samples[0] == 0.7f);
    // A stale player-state callback must not bypass the effect while locked
    // if the audio unit is still rendering.
    EeveeInstrumentalSetAppActive(false);
    play(0.9f);
    assert(EeveeInstrumentalStatus() == 2);
    for (unsigned i = Frames; i < wetCount - fadeCount; i += Frames) play(0.9f);
    assert(fabsf(samples[0] - 0.25f) < 0.00001f);
    assert(fabsf(samples[1] - 0.30f) < 0.00001f);

    float previous = samples[(Frames - 1) * 2];
    while (position < 48000 * 8 + wetCount + Frames) {
        play(0.9f);
        for (unsigned i = 0; i < Frames; ++i) {
            assert(fabsf(samples[2 * i] - previous) < 0.01f);
            previous = samples[2 * i];
        }
    }
    assert(EeveeInstrumentalStatus() == 3);

    // A brief island of valid AI audio must not cause another switch.
    const uint64_t due = position - 48000 * 8;
    assert(EeveeInstrumentalWrite(1, instrumental, Frames, due) == Frames);
    play(0.9f);
    assert(EeveeInstrumentalStatus() == 3 && wetFade == 0);
    assert(EeveeInstrumentalWrite(1, instrumental, wetCount, due + Frames) == wetCount);
    play(0.9f);
    assert(EeveeInstrumentalStatus() == 2 && wetFade == Frames);
    assert(EeveeInstrumentalDelayMs() == 8000);
    EeveeInstrumentalSetPlaying(true);
    EeveeInstrumentalSetAppActive(true);

    EeveeInstrumentalReset();
    assert(EeveeInstrumentalWrite(1, instrumental, Frames, 0) == 0);
    play(0.6f);
    assert(samples[0] == 0.6f && EeveeInstrumentalCurrentStream().generation == 2);
    assert(EeveeInstrumentalRead(2, incoming, Frames) == 0);
    play(0.6f);
    assert(samples[0] == 0);
    assert(EeveeInstrumentalRead(2, incoming, Frames) == Frames);
    assert(incoming[0].left == 0.6f);

    atomic_store(&effectMode, EffectMelBand);
    EeveeInstrumentalReset();
    play(0.7f);
    stream = EeveeInstrumentalCurrentStream();
    assert(stream.generation == 3 && stream.sampleRate == 48000);
    assert(EeveeInstrumentalRead(stream.generation, incoming, Frames) == 0);
    for (unsigned i = 0; i < 264000 / Frames; ++i) {
        play(0.7f);
        assert(samples[0] == 0);
        assert(EeveeInstrumentalRead(stream.generation, incoming, Frames) == Frames);
    }
    assert(EeveeInstrumentalDelayMs() == 5500);
    assert(EeveeInstrumentalWrite(stream.generation, instrumental, wetCount, 0) == wetCount);
    play(0.7f);
    assert(samples[0] == 0);
    assert(samples[(Frames - 1) * 2] != 0);

    format.mSampleRate = 32000;
    play(0.4f);
    assert(samples[0] == 0.4f && EeveeInstrumentalStatus() == 4);
    assert(EeveeInstrumentalDelayMs() == 0);

    format.mSampleRate = 48000;
    atomic_store(&effectMode, EffectImmediate);
    EeveeInstrumentalReset();
    EeveeInstrumentalSetPlaying(false);
    play(0.5f);
    assert(samples[0] > 0.49f);
    assert(EeveeInstrumentalStatus() == 5 && EeveeInstrumentalDelayMs() == 0);
    assert(EeveeInstrumentalCurrentStream().generation == 0);

    EeveeInstrumentalReset();
    double inputEnergy = 0, outputEnergy = 0;
    for (unsigned block = 0; block < 32; ++block) {
        for (unsigned i = 0; i < Frames; ++i) {
            float sample = 0.5f * sinf(6.2831853f * 1000 * (block * Frames + i) / 48000);
            samples[2 * i] = samples[2 * i + 1] = sample;
            if (block > 1) inputEnergy += sample * sample;
        }
        render(&unit, &format, &buffer, Frames);
        if (block > 1) {
            for (unsigned i = 0; i < Frames; ++i) outputEnergy += samples[2 * i] * samples[2 * i];
        }
    }
    assert(outputEnergy < inputEnergy * 0.15);

    EeveeInstrumentalReset();
    for (unsigned i = 0; i < Frames; ++i) {
        samples[2 * i] = 0.5f;
        samples[2 * i + 1] = -0.5f;
    }
    render(&unit, &format, &buffer, Frames);
    for (unsigned i = 0; i < Frames; ++i) {
        assert(samples[2 * i] == 0.5f && samples[2 * i + 1] == -0.5f);
    }

    EeveeInstrumentalDisable();
    play(0.6f);
    assert(samples[0] == 0.6f);
    puts("PASS: buffered playback, smooth fallback and recovery, immediate mode and bypass");
}
