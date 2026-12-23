#pragma once
// =====================================================================
// jkk_wasapi_loopback.h - Standalone Windows WASAPI Loopback Capture
//
// Captures the default Windows audio render endpoint in shared loopback
// mode and forwards interleaved stereo double samples into the existing
// PushMonitorAudio(data, frames, srate) entry point used by both
// JKK_Visualizer and JKK_Capture.
//
// Zero external SDK dependency (uses standard Windows MMDevice/WASAPI).
// Used ONLY by Standalone EXE targets; REAPER DLL mode continues to
// exclusively consume JS: JKK Monitor (gmem = JKK_Monitor_v1).
// =====================================================================

#ifdef _WIN32

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif

#include <windows.h>
#include <audioclient.h>
#include <mmdeviceapi.h>

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <functional>
#include <thread>
#include <vector>

#ifdef _MSC_VER
#pragma comment(lib, "ole32.lib")
#pragma comment(lib, "uuid.lib")
#endif

namespace jkk::standalone {

class WasapiLoopbackCapture {
public:
    using AudioCallback = std::function<void(const double* interleaved_lr, int frames, double srate)>;

    WasapiLoopbackCapture() = default;
    ~WasapiLoopbackCapture() { Stop(); }

    WasapiLoopbackCapture(const WasapiLoopbackCapture&) = delete;
    WasapiLoopbackCapture& operator=(const WasapiLoopbackCapture&) = delete;

    // pump_silence: when true (e.g. JKK_Capture), emit zeroed frames while idle
    // so the 24h continuous timeline keeps scrolling smoothly even in silence.
    bool Start(AudioCallback cb, bool pump_silence = false) {
        if (running_.load(std::memory_order_acquire)) return true;
        callback_ = std::move(cb);
        pump_silence_ = pump_silence;
        stop_requested_.store(false, std::memory_order_release);
        running_.store(true, std::memory_order_release);
        thread_ = std::thread([this]() { ThreadMain(); });
        return true;
    }

    void Stop() {
        stop_requested_.store(true, std::memory_order_release);
        if (thread_.joinable()) {
            thread_.join();
        }
        running_.store(false, std::memory_order_release);
        callback_ = nullptr;
    }

    bool IsRunning() const {
        return running_.load(std::memory_order_acquire);
    }

private:
    static bool IsIeeeFloatFormat(const WAVEFORMATEX* fmt) {
        if (!fmt) return false;
        if (fmt->wFormatTag == WAVE_FORMAT_IEEE_FLOAT) return true;
        if (fmt->wFormatTag == WAVE_FORMAT_EXTENSIBLE && fmt->cbSize >= 22) {
            const auto* ext = reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(fmt);
            return IsEqualGUID(ext->SubFormat, KSDATAFORMAT_SUBTYPE_IEEE_FLOAT) != 0;
        }
        return false;
    }

    static bool IsPcmFormat(const WAVEFORMATEX* fmt) {
        if (!fmt) return false;
        if (fmt->wFormatTag == WAVE_FORMAT_PCM) return true;
        if (fmt->wFormatTag == WAVE_FORMAT_EXTENSIBLE && fmt->cbSize >= 22) {
            const auto* ext = reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(fmt);
            return IsEqualGUID(ext->SubFormat, KSDATAFORMAT_SUBTYPE_PCM) != 0;
        }
        return false;
    }

    static void ConvertToStereoDouble(const BYTE* src,
                                      UINT32 frames,
                                      const WAVEFORMATEX* fmt,
                                      DWORD flags,
                                      std::vector<double>& out_lr) {
        out_lr.resize(static_cast<std::size_t>(frames) * 2u);
        if (frames == 0) return;

        if ((flags & AUDCLNT_BUFFERFLAGS_SILENT) != 0 || !src) {
            std::fill(out_lr.begin(), out_lr.end(), 0.0);
            return;
        }

        const int ch = std::max<int>(1, fmt->nChannels);
        const int bits = fmt->wBitsPerSample;
        const bool is_float = IsIeeeFloatFormat(fmt);
        const bool is_pcm = IsPcmFormat(fmt);

        for (UINT32 i = 0; i < frames; ++i) {
            double l = 0.0;
            double r = 0.0;

            if (is_float && bits == 32) {
                const auto* f = reinterpret_cast<const float*>(src) + static_cast<std::size_t>(i) * ch;
                l = static_cast<double>(f[0]);
                r = (ch >= 2) ? static_cast<double>(f[1]) : l;
            } else if (is_float && bits == 64) {
                const auto* d = reinterpret_cast<const double*>(src) + static_cast<std::size_t>(i) * ch;
                l = d[0];
                r = (ch >= 2) ? d[1] : l;
            } else if (is_pcm && bits == 16) {
                const auto* s = reinterpret_cast<const int16_t*>(src) + static_cast<std::size_t>(i) * ch;
                constexpr double kScale = 1.0 / 32768.0;
                l = static_cast<double>(s[0]) * kScale;
                r = (ch >= 2) ? static_cast<double>(s[1]) * kScale : l;
            } else if (is_pcm && bits == 24) {
                const BYTE* p = src + static_cast<std::size_t>(i) * fmt->nBlockAlign;
                auto read24 = [](const BYTE* b) -> double {
                    int32_t v = (static_cast<int32_t>(b[2]) << 24) |
                                (static_cast<int32_t>(b[1]) << 16) |
                                (static_cast<int32_t>(b[0]) << 8);
                    return static_cast<double>(v >> 8) / 8388608.0;
                };
                l = read24(p);
                r = (ch >= 2) ? read24(p + 3) : l;
            } else if (is_pcm && bits == 32) {
                const auto* s = reinterpret_cast<const int32_t*>(src) + static_cast<std::size_t>(i) * ch;
                constexpr double kScale = 1.0 / 2147483648.0;
                l = static_cast<double>(s[0]) * kScale;
                r = (ch >= 2) ? static_cast<double>(s[1]) * kScale : l;
            }

            if (!std::isfinite(l)) l = 0.0;
            if (!std::isfinite(r)) r = 0.0;
            out_lr[static_cast<std::size_t>(i) * 2u]      = l;
            out_lr[static_cast<std::size_t>(i) * 2u + 1u] = r;
        }
    }

    void PumpSilenceFallback(double srate, int ms_sleep) {
        if (pump_silence_ && callback_) {
            const int frames = std::max(64, static_cast<int>(srate * (ms_sleep / 1000.0)));
            silence_buf_.assign(static_cast<std::size_t>(frames) * 2u, 0.0);
            callback_(silence_buf_.data(), frames, srate);
        }
        Sleep(static_cast<DWORD>(ms_sleep));
    }

    void ThreadMain() {
        const HRESULT com_hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
        const bool com_init = SUCCEEDED(com_hr);

        while (!stop_requested_.load(std::memory_order_acquire)) {
            IMMDeviceEnumerator* enumerator = nullptr;
            IMMDevice* device = nullptr;
            IAudioClient* client = nullptr;
            IAudioCaptureClient* capture = nullptr;
            WAVEFORMATEX* mix_fmt = nullptr;

            HRESULT hr = CoCreateInstance(
                __uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL,
                __uuidof(IMMDeviceEnumerator), reinterpret_cast<void**>(&enumerator));
            if (FAILED(hr) || !enumerator) {
                PumpSilenceFallback(48000.0, 20);
                continue;
            }

            hr = enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device);
            if (FAILED(hr) || !device) {
                enumerator->Release();
                PumpSilenceFallback(48000.0, 20);
                continue;
            }

            hr = device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr,
                                  reinterpret_cast<void**>(&client));
            if (FAILED(hr) || !client) {
                device->Release();
                enumerator->Release();
                PumpSilenceFallback(48000.0, 20);
                continue;
            }

            hr = client->GetMixFormat(&mix_fmt);
            if (FAILED(hr) || !mix_fmt) {
                client->Release();
                device->Release();
                enumerator->Release();
                PumpSilenceFallback(48000.0, 20);
                continue;
            }

            const double srate = static_cast<double>(mix_fmt->nSamplesPerSec > 0 ? mix_fmt->nSamplesPerSec : 48000);
            // 50 ms shared loopback ring buffer
            const REFERENCE_TIME buf_duration = 500000;
            hr = client->Initialize(
                AUDCLNT_SHAREMODE_SHARED,
                AUDCLNT_STREAMFLAGS_LOOPBACK,
                buf_duration,
                0,
                mix_fmt,
                nullptr);
            if (FAILED(hr)) {
                CoTaskMemFree(mix_fmt);
                client->Release();
                device->Release();
                enumerator->Release();
                PumpSilenceFallback(srate, 20);
                continue;
            }

            hr = client->GetService(__uuidof(IAudioCaptureClient), reinterpret_cast<void**>(&capture));
            if (FAILED(hr) || !capture) {
                CoTaskMemFree(mix_fmt);
                client->Release();
                device->Release();
                enumerator->Release();
                PumpSilenceFallback(srate, 20);
                continue;
            }

            hr = client->Start();
            if (SUCCEEDED(hr)) {
                std::vector<double> stereo_lr;
                ULONGLONG last_emit_ms = GetTickCount64();

                while (!stop_requested_.load(std::memory_order_acquire)) {
                    UINT32 packet_frames = 0;
                    hr = capture->GetNextPacketSize(&packet_frames);
                    if (FAILED(hr)) break; // device invalidated -> reconnect

                    bool emitted = false;
                    while (packet_frames > 0 && !stop_requested_.load(std::memory_order_acquire)) {
                        BYTE* data = nullptr;
                        UINT32 num_frames = 0;
                        DWORD flags = 0;
                        hr = capture->GetBuffer(&data, &num_frames, &flags, nullptr, nullptr);
                        if (FAILED(hr)) break;

                        if (num_frames > 0 && callback_) {
                            ConvertToStereoDouble(data, num_frames, mix_fmt, flags, stereo_lr);
                            callback_(stereo_lr.data(), static_cast<int>(num_frames), srate);
                            emitted = true;
                            last_emit_ms = GetTickCount64();
                        }

                        capture->ReleaseBuffer(num_frames);
                        hr = capture->GetNextPacketSize(&packet_frames);
                        if (FAILED(hr)) break;
                    }

                    if (FAILED(hr)) break;

                    if (!emitted) {
                        const ULONGLONG now_ms = GetTickCount64();
                        if (pump_silence_ && (now_ms - last_emit_ms) >= 16) {
                            const int elapsed_ms = static_cast<int>(std::min<ULONGLONG>(now_ms - last_emit_ms, 40));
                            const int frames = std::max(64, static_cast<int>(srate * (elapsed_ms / 1000.0)));
                            silence_buf_.assign(static_cast<std::size_t>(frames) * 2u, 0.0);
                            if (callback_) callback_(silence_buf_.data(), frames, srate);
                            last_emit_ms = now_ms;
                        }
                        Sleep(4);
                    }
                }

                client->Stop();
            }

            capture->Release();
            CoTaskMemFree(mix_fmt);
            client->Release();
            device->Release();
            enumerator->Release();
        }

        if (com_init) CoUninitialize();
        running_.store(false, std::memory_order_release);
    }

    AudioCallback callback_{};
    bool pump_silence_ = false;
    std::atomic<bool> stop_requested_{false};
    std::atomic<bool> running_{false};
    std::thread thread_{};
    std::vector<double> silence_buf_{};
};

} // namespace jkk::standalone

#endif // _WIN32
