#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>

#include "PSPAudio.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cstring>

namespace {

constexpr uint32_t kCapacity = 8192;
constexpr uint32_t kMask = kCapacity - 1;
constexpr uint32_t kPrebuffer = 1470;

std::array<int16_t, kCapacity * 2> g_ring{};
std::atomic<uint64_t> g_write_idx{0};
std::atomic<uint64_t> g_read_idx{0};
std::atomic<uint64_t> g_underruns{0};
std::atomic<uint64_t> g_overruns{0};
std::atomic<float> g_volume{1.0f};
std::atomic<bool> g_muted{false};
std::atomic<bool> g_accepting{false};
std::atomic<bool> g_primed{false};

AudioUnit g_unit = nullptr;
bool g_started = false;

void clear_buffer() {
    g_read_idx.store(g_write_idx.load(std::memory_order_acquire), std::memory_order_release);
    g_primed.store(false);
}

OSStatus render_callback(void *, AudioUnitRenderActionFlags *, const AudioTimeStamp *,
                         UInt32, UInt32 frames, AudioBufferList *buffers) {
    if (!buffers) return noErr;
    for (UInt32 i = 0; i < buffers->mNumberBuffers; ++i) {
        if (buffers->mBuffers[i].mData) {
            std::memset(buffers->mBuffers[i].mData, 0, buffers->mBuffers[i].mDataByteSize);
        }
    }
    if (!g_accepting.load(std::memory_order_acquire) || buffers->mNumberBuffers != 1) return noErr;
    auto &buf = buffers->mBuffers[0];
    if (!buf.mData || buf.mDataByteSize < frames * 4u) return noErr;

    auto *out = static_cast<int16_t *>(buf.mData);
    const uint64_t r = g_read_idx.load(std::memory_order_relaxed);
    const uint64_t w = g_write_idx.load(std::memory_order_acquire);
    const uint64_t available = w - r;

    if (!g_primed.load()) {
        if (available < kPrebuffer) return noErr;
        g_primed.store(true);
    }

    const uint32_t count = static_cast<uint32_t>(std::min<uint64_t>(frames, available));
    const float gain = g_muted.load(std::memory_order_relaxed) ? 0.0f : g_volume.load(std::memory_order_relaxed);

    for (uint32_t i = 0; i < count; ++i) {
        const uint32_t pos = static_cast<uint32_t>((r + i) & kMask) * 2u;
        const int32_t l = static_cast<int32_t>(g_ring[pos + 0] * gain);
        const int32_t r_s = static_cast<int32_t>(g_ring[pos + 1] * gain);
        out[i * 2 + 0] = static_cast<int16_t>(std::clamp(l, -32768, 32767));
        out[i * 2 + 1] = static_cast<int16_t>(std::clamp(r_s, -32768, 32767));
    }

    g_read_idx.store(r + count, std::memory_order_release);
    if (count < frames) g_underruns.fetch_add(1, std::memory_order_relaxed);
    return noErr;
}

bool check_os(OSStatus status, const char *step) {
    if (status == noErr) return true;
    NSLog(@"PSP Audio %s failed: %d", step, static_cast<int>(status));
    return false;
}

} // namespace

extern "C" void psp_audio_push(const int16_t *samples, uint32_t frames) {
    if (!samples || frames == 0 || !g_accepting.load(std::memory_order_acquire)) return;

    const uint64_t w = g_write_idx.load(std::memory_order_relaxed);
    uint64_t r = g_read_idx.load(std::memory_order_acquire);
    const uint64_t free_frames = kCapacity - (w - r);

    if (frames > free_frames) {
        if (frames >= kCapacity) {
            samples += (frames - (kCapacity - 1)) * 2u;
            frames = kCapacity - 1;
        }
        const uint64_t drop = frames - std::min<uint64_t>(free_frames, kCapacity);
        g_read_idx.store(r + drop, std::memory_order_release);
        g_overruns.fetch_add(1, std::memory_order_relaxed);
    }

    for (uint32_t i = 0; i < frames; ++i) {
        const uint32_t pos = static_cast<uint32_t>((w + i) & kMask) * 2u;
        g_ring[pos + 0] = samples[i * 2 + 0];
        g_ring[pos + 1] = samples[i * 2 + 1];
    }
    g_write_idx.store(w + frames, std::memory_order_release);
}

extern "C" int psp_audio_start() {
    if (g_unit) {
        psp_audio_resume();
        return g_started ? 1 : 0;
    }

    clear_buffer();
    g_underruns.store(0);
    g_overruns.store(0);

    NSError *error = nil;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    [session setCategory:AVAudioSessionCategoryPlayback
                    mode:AVAudioSessionModeDefault
                 options:AVAudioSessionCategoryOptionMixWithOthers
                   error:&error];
    [session setPreferredSampleRate:44100.0 error:&error];
    [session setPreferredIOBufferDuration:0.015 error:&error];

    AudioComponentDescription desc{};
    desc.componentType = kAudioUnitType_Output;
    desc.componentSubType = kAudioUnitSubType_RemoteIO;
    desc.componentManufacturer = kAudioUnitManufacturer_Apple;

    AudioComponent comp = AudioComponentFindNext(nullptr, &desc);
    if (!comp || !check_os(AudioComponentInstanceNew(comp, &g_unit), "create")) return 0;

    AudioStreamBasicDescription fmt{};
    fmt.mSampleRate = 44100;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    fmt.mBytesPerPacket = 4;
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerFrame = 4;
    fmt.mChannelsPerFrame = 2;
    fmt.mBitsPerChannel = 16;

    if (!check_os(AudioUnitSetProperty(g_unit, kAudioUnitProperty_StreamFormat,
                                       kAudioUnitScope_Input, 0, &fmt, sizeof(fmt)), "format")) {
        psp_audio_stop();
        return 0;
    }

    AURenderCallbackStruct cb{};
    cb.inputProc = render_callback;
    if (!check_os(AudioUnitSetProperty(g_unit, kAudioUnitProperty_SetRenderCallback,
                                       kAudioUnitScope_Input, 0, &cb, sizeof(cb)), "callback") ||
        !check_os(AudioUnitInitialize(g_unit), "initialize")) {
        psp_audio_stop();
        return 0;
    }

    psp_audio_resume();
    if (!g_started) {
        psp_audio_stop();
        return 0;
    }
    return 1;
}

extern "C" void psp_audio_pause() {
    g_accepting.store(false);
    if (g_unit && g_started) {
        if (check_os(AudioOutputUnitStop(g_unit), "pause")) g_started = false;
    }
    clear_buffer();
}

extern "C" void psp_audio_resume() {
    if (!g_unit || g_started) return;
    NSError *error = nil;
    if (![AVAudioSession.sharedInstance setActive:YES error:&error]) {
        NSLog(@"PSP Audio resume: %@", error);
        return;
    }
    clear_buffer();
    g_accepting.store(true);
    g_started = check_os(AudioOutputUnitStart(g_unit), "start");
    if (!g_started) g_accepting.store(false);
}

extern "C" void psp_audio_stop() {
    psp_audio_pause();
    if (g_unit) {
        AudioUnitUninitialize(g_unit);
        AudioComponentInstanceDispose(g_unit);
        g_unit = nullptr;
    }
    g_started = false;
}

extern "C" void psp_audio_set_volume(float value) {
    g_volume.store(std::clamp(value, 0.0f, 1.0f));
}

extern "C" void psp_audio_set_muted(int value) {
    g_muted.store(value != 0);
}

extern "C" uint64_t psp_audio_underruns() { return g_underruns.load(); }
extern "C" uint64_t psp_audio_overruns() { return g_overruns.load(); }
