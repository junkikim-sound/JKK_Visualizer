#pragma once
// =====================================================================
// jkk_vis_audio.h - Lock-free REAPER Audio Tap + C++17 FFT & BS.1770-4
//
// Receives post-master stereo blocks directly from REAPER's
// Audio_RegHardwareHook on the audio thread (zero locks, zero allocs),
// and computes waveform ring, 4096-pt Hamming Radix-2 FFT, and
// K-weighted Momentary/Short-Term LUFS on the UI thread at 60/120 FPS.
// =====================================================================

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <vector>

namespace jkk_vis {

class AudioEngine {
public:
    static constexpr int kRingCap = 131072; // power of 2
    static constexpr int kRingMask = kRingCap - 1;
    static constexpr int kVisBufLen = 100000;
    static constexpr int kFftN = 4096;
    static constexpr int kFftHalf = kFftN / 2;
    static constexpr double kPi = 3.14159265358979323846;

    AudioEngine() {
        ring_l_.assign(kRingCap, 0.0);
        ring_r_.assign(kRingCap, 0.0);
        fft_in_.assign(kFftN, 0.0);
        hamming_.resize(kFftN);
        for (int i = 0; i < kFftN; ++i) {
            hamming_[i] = 0.54 - 0.46 * std::cos(2.0 * kPi * i / (kFftN - 1));
        }

        // Precompute bit-reversal table for 4096-point Radix-2 FFT
        bitrev_.resize(kFftN);
        constexpr int kBits = 12;
        for (int i = 0; i < kFftN; ++i) {
            int rev = 0;
            int x = i;
            for (int b = 0; b < kBits; ++b) {
                rev = (rev << 1) | (x & 1);
                x >>= 1;
            }
            bitrev_[i] = rev;
        }

        // Precompute twiddle factors for stages 1..12
        tw_cos_.resize(kFftHalf);
        tw_sin_.resize(kFftHalf);
        for (int k = 0; k < kFftHalf; ++k) {
            double ang = -2.0 * kPi * k / kFftN;
            tw_cos_[k] = std::cos(ang);
            tw_sin_[k] = std::sin(ang);
        }

        InitLufsFilters(48000.0);
    }

    // INTENTIONAL ARCHITECTURE: JKK_Visualizer receives audio EXCLUSIVELY from
    // JS: JKK Monitor JSFX via PushMonitorBlock(). Hardware output tapping via
    // Audio_RegHardwareHook is intentionally disabled so analysis reflects the
    // exact Monitoring FX slot where JKK Monitor is placed (pre-calibration EQ).
    void PushBlock(const double*, const double*, int, double) noexcept {
        return;
    }

    // Called on UI thread from JKK_Visualizer.lua when JKK Monitor gmem is active.
    // Prioritized over REAPER's post-Monitoring-FX hardware output hook.
    void PushMonitorBlock(const double* interleaved_lr, int frames, double srate, double now_sec) noexcept {
        monitor_last_seen_sec_ = now_sec;
        bool was_mon = monitor_active_.load(std::memory_order_relaxed);
        if (!was_mon) {
            monitor_active_.store(true, std::memory_order_release);
            // Drop stale post-EQ hardware samples on transition.
            read_idx_ = write_idx_.load(std::memory_order_acquire);
        }
        if (srate >= 8000.0 && srate <= 768000.0) {
            sample_rate_.store(srate, std::memory_order_relaxed);
        }
        if (!interleaved_lr || frames <= 0) return;
        uint64_t w = write_idx_.load(std::memory_order_relaxed);
        for (int i = 0; i < frames; ++i) {
            size_t slot = static_cast<size_t>((w + static_cast<uint64_t>(i)) & static_cast<uint64_t>(kRingMask));
            ring_l_[slot] = interleaved_lr[i * 2];
            ring_r_[slot] = interleaved_lr[i * 2 + 1];
        }
        write_idx_.store(w + static_cast<uint64_t>(frames), std::memory_order_release);
    }

    bool IsMonitorActive() const noexcept {
        return monitor_active_.load(std::memory_order_relaxed);
    }

    void ResetAnalysis(std::vector<double>& bus) {
        ResetLufsState(bus);
        std::fill(fft_in_.begin(), fft_in_.end(), 0.0);
        fft_wr_ = 0;
        if (bus.size() >= 302048) {
            std::fill(bus.begin() + 300000, bus.begin() + 302048, 0.0);
        }
        read_idx_ = write_idx_.load(std::memory_order_acquire);
    }

    // Called on UI thread once per rendered frame (60 / 120 FPS).
    // Populates virtual gmem bus slots:
    //   0: vis ring write_idx
    //   1: sample rate
    //   20..23: LUFS Momentary, Short-Term, M-Peak, S-Peak
    //   30: LUFS reset trigger (consumed)
    //   10000..109999: L waveform ring
    //   110000..209999: R waveform ring
    //   300000..302047: 2048 unnormalized Hamming FFT magnitudes
    void Pump(std::vector<double>& bus, double now_sec = -1.0) {
        if (bus.size() < 302048) return;

        bool mon = monitor_active_.load(std::memory_order_relaxed);
        if (now_sec >= 0.0 && mon) {
            if (monitor_last_seen_sec_ < 0.0 || (now_sec - monitor_last_seen_sec_) > 0.75) {
                monitor_active_.store(false, std::memory_order_release);
                mon = false;
            }
        }
        double dt = 1.0 / 60.0;
        if (now_sec >= 0.0) {
            if (last_pump_sec_ >= 0.0 && now_sec > last_pump_sec_) {
                dt = std::clamp(now_sec - last_pump_sec_, 0.002, 0.05);
            }
            last_pump_sec_ = now_sec;
        }

        if (bus[30] > 0.0) {
            ResetLufsState(bus);
            bus[30] = 0.0;
        }

        double sr = sample_rate_.load(std::memory_order_relaxed);
        if (sr < 8000.0) sr = 48000.0;
        if (std::fabs(sr - last_sr_) > 0.5) {
            InitLufsFilters(sr);
            ResetLufsState(bus);
        }
        bus[1] = sr;

        uint64_t w = write_idx_.load(std::memory_order_acquire);
        if (w <= read_idx_) return;

        uint64_t avail = w - read_idx_;
        if (avail > static_cast<uint64_t>(kRingCap - 1024)) {
            read_idx_ = w - static_cast<uint64_t>(kRingCap - 1024);
            avail = w - read_idx_;
        }

        // Pace monitor bursts (30 Hz Lua delivery) evenly across 60/120 FPS frames.
        uint64_t to_drain = avail;
        if (mon && now_sec >= 0.0) {
            uint64_t target = std::max<uint64_t>(1, static_cast<uint64_t>(std::llround(sr * dt)));
            uint64_t max_backlog = std::max<uint64_t>(target * 2, static_cast<uint64_t>(std::llround(sr * 0.065)));
            if (avail > max_backlog) {
                to_drain = std::max(target, avail - (max_backlog / 2));
            } else {
                to_drain = std::min(avail, target);
            }
        }

        constexpr double kDenorm = 1e-24;
        for (uint64_t i = 0; i < to_drain; ++i) {
            size_t slot = static_cast<size_t>((read_idx_ + i) & static_cast<uint64_t>(kRingMask));
            double in_l = ring_l_[slot];
            double in_r = ring_r_[slot];
            double in_mono = (in_l + in_r) * 0.5;

            // Waveform ring
            bus[10000 + vis_wr_] = in_l;
            bus[110000 + vis_wr_] = in_r;
            vis_wr_ = (vis_wr_ + 1) % kVisBufLen;

            // FFT circular buffer
            fft_in_[fft_wr_] = in_mono;
            fft_wr_ = (fft_wr_ + 1) & (kFftN - 1);

            // BS.1770-4 K-weighting Stage 1 + Stage 2 (L)
            double in_ld = in_l + kDenorm;
            double l_s1 = f1b0_ * in_ld + f1b1_ * f1p1_l_ + f1b2_ * f1p2_l_ - f1a1_ * f1y1_l_ - f1a2_ * f1y2_l_;
            f1p2_l_ = f1p1_l_; f1p1_l_ = in_ld; f1y2_l_ = f1y1_l_; f1y1_l_ = l_s1;
            double l_k = f2b0_ * l_s1 + f2b1_ * f2p1_l_ + f2b2_ * f2p2_l_ - f2a1_ * f2y1_l_ - f2a2_ * f2y2_l_;
            f2p2_l_ = f2p1_l_; f2p1_l_ = l_s1; f2y2_l_ = f2y1_l_; f2y1_l_ = l_k;

            // BS.1770-4 K-weighting Stage 1 + Stage 2 (R)
            double in_rd = in_r + kDenorm;
            double r_s1 = f1b0_ * in_rd + f1b1_ * f1p1_r_ + f1b2_ * f1p2_r_ - f1a1_ * f1y1_r_ - f1a2_ * f1y2_r_;
            f1p2_r_ = f1p1_r_; f1p1_r_ = in_rd; f1y2_r_ = f1y1_r_; f1y1_r_ = r_s1;
            double r_k = f2b0_ * r_s1 + f2b1_ * f2p1_r_ + f2b2_ * f2p2_r_ - f2a1_ * f2y1_r_ - f2a2_ * f2y2_r_;
            f2p2_r_ = f2p1_r_; f2p1_r_ = r_s1; f2y2_r_ = f2y1_r_; f2y1_r_ = r_k;

            lval_ += (l_k * l_k + r_k * r_k);
            if (++win_pos_ >= win_len_) {
                win_pos_ = 0;
                m_buf_[m_cur_] = lval_;
                s_buf_[s_cur_] = lval_;
                m_cur_ = (m_cur_ + 1) % kMWinCnt;
                s_cur_ = (s_cur_ + 1) % kSWinCnt;
                lval_ = 0.0;

                double msum = 0.0;
                for (double v : m_buf_) msum += v;
                double m_pow = msum * inv_m_len_;

                double ssum = 0.0;
                for (double v : s_buf_) ssum += v;
                double s_pow = ssum * inv_s_len_;

                double real_m = (m_pow > 1e-18) ? (-0.691 + 10.0 * std::log10(m_pow)) : -144.0;
                if (real_m > m_peak_) m_peak_ = real_m;
                if (real_m > m_visual_) m_visual_ = real_m;
                else m_visual_ = std::max(-144.0, m_visual_ - 0.1);
                bus[20] = m_visual_;
                bus[22] = m_peak_;

                double real_s = (s_pow > 1e-18) ? (-0.691 + 10.0 * std::log10(s_pow)) : -144.0;
                if (real_s > s_peak_) s_peak_ = real_s;
                if (real_s > s_visual_) s_visual_ = real_s;
                else s_visual_ = std::max(-144.0, s_visual_ - 0.1);
                bus[21] = s_visual_;
                bus[23] = s_peak_;
            }
        }
        read_idx_ += to_drain;
        bus[0] = static_cast<double>(vis_wr_);

        ComputeFft(bus);
    }

private:
    static constexpr int kMWinCnt = 4;  // 400ms / 100ms
    static constexpr int kSWinCnt = 30; // 3000ms / 100ms

    void InitLufsFilters(double srate) {
        last_sr_ = srate;
        // ITU-R BS.1770-4 Stage 1: pre-filter high shelf (+4 dB @ 1681.97 Hz)
        double db = 3.999843853973347;
        double f0 = 1681.974450955533;
        double Q = 0.7071752369554196;
        double K = std::tan(kPi * f0 / srate);
        double Vh = std::pow(10.0, db / 20.0);
        double Vb = std::pow(Vh, 0.4996667741545416);
        double a0 = 1.0 + K / Q + K * K;
        f1a1_ = 2.0 * (K * K - 1.0) / a0;
        f1a2_ = (1.0 - K / Q + K * K) / a0;
        f1b0_ = (Vh + Vb * K / Q + K * K) / a0;
        f1b1_ = 2.0 * (K * K - Vh) / a0;
        f1b2_ = (Vh - Vb * K / Q + K * K) / a0;

        // Stage 2: RLB high-pass (38.14 Hz)
        f0 = 38.13547087602444;
        Q = 0.5003270373238773;
        K = std::tan(kPi * f0 / srate);
        double a0_2 = 1.0 + K / Q + K * K;
        f2a1_ = 2.0 * (K * K - 1.0) / a0_2;
        f2a2_ = (1.0 - K / Q + K * K) / a0_2;
        f2b0_ = 1.0;
        f2b1_ = -2.0;
        f2b2_ = 1.0;

        win_len_ = std::max(1, static_cast<int>(0.1 * srate));
        inv_m_len_ = 1.0 / (static_cast<double>(kMWinCnt) * win_len_);
        inv_s_len_ = 1.0 / (static_cast<double>(kSWinCnt) * win_len_);
    }

    void ResetLufsState(std::vector<double>& bus) {
        f1p1_l_ = f1p2_l_ = f1y1_l_ = f1y2_l_ = 0.0;
        f2p1_l_ = f2p2_l_ = f2y1_l_ = f2y2_l_ = 0.0;
        f1p1_r_ = f1p2_r_ = f1y1_r_ = f1y2_r_ = 0.0;
        f2p1_r_ = f2p2_r_ = f2y1_r_ = f2y2_r_ = 0.0;
        win_pos_ = 0;
        m_cur_ = 0;
        s_cur_ = 0;
        lval_ = 0.0;
        m_buf_.fill(0.0);
        s_buf_.fill(0.0);
        m_visual_ = -144.0;
        s_visual_ = -144.0;
        m_peak_ = -144.0;
        s_peak_ = -144.0;
        if (bus.size() > 23) {
            bus[20] = -144.0;
            bus[21] = -144.0;
            bus[22] = -144.0;
            bus[23] = -144.0;
        }
    }

    void ComputeFft(std::vector<double>& bus) {
        // Load Hamming-windowed samples in bit-reversed order
        for (int i = 0; i < kFftN; ++i) {
            int src = (fft_wr_ + i) & (kFftN - 1);
            int dst = bitrev_[i];
            fft_re_[dst] = fft_in_[src] * hamming_[i];
            fft_im_[dst] = 0.0;
        }

        // Iterative Radix-2 Cooley-Tukey FFT
        for (int len = 2; len <= kFftN; len <<= 1) {
            int half = len >> 1;
            int step = kFftN / len;
            for (int base = 0; base < kFftN; base += len) {
                for (int j = 0; j < half; ++j) {
                    int tw = j * step;
                    double wr = tw_cos_[tw];
                    double wi = tw_sin_[tw];
                    int u = base + j;
                    int v = u + half;
                    double tr = wr * fft_re_[v] - wi * fft_im_[v];
                    double ti = wr * fft_im_[v] + wi * fft_re_[v];
                    fft_re_[v] = fft_re_[u] - tr;
                    fft_im_[v] = fft_im_[u] - ti;
                    fft_re_[u] += tr;
                    fft_im_[u] += ti;
                }
            }
        }

        for (int k = 0; k < kFftHalf; ++k) {
            double re = fft_re_[k];
            double im = fft_im_[k];
            bus[300000 + k] = std::sqrt(re * re + im * im);
        }
    }

    // Lock-free SPSC ring (written on audio thread, read on UI thread)
    std::vector<double> ring_l_;
    std::vector<double> ring_r_;
    std::atomic<uint64_t> write_idx_{0};
    std::atomic<double> sample_rate_{48000.0};
    std::atomic<bool> monitor_active_{false};
    double monitor_last_seen_sec_ = -1.0;
    double last_pump_sec_ = -1.0;
    uint64_t read_idx_ = 0;

    // UI-thread analysis state
    int vis_wr_ = 0;
    int fft_wr_ = 0;
    std::vector<double> fft_in_;
    std::vector<double> hamming_;
    std::vector<int> bitrev_;
    std::vector<double> tw_cos_;
    std::vector<double> tw_sin_;
    std::array<double, kFftN> fft_re_{};
    std::array<double, kFftN> fft_im_{};

    // BS.1770-4 K-weighting state
    double last_sr_ = 48000.0;
    double f1a1_ = 0, f1a2_ = 0, f1b0_ = 1, f1b1_ = 0, f1b2_ = 0;
    double f2a1_ = 0, f2a2_ = 0, f2b0_ = 1, f2b1_ = -2, f2b2_ = 1;
    double f1p1_l_ = 0, f1p2_l_ = 0, f1y1_l_ = 0, f1y2_l_ = 0;
    double f2p1_l_ = 0, f2p2_l_ = 0, f2y1_l_ = 0, f2y2_l_ = 0;
    double f1p1_r_ = 0, f1p2_r_ = 0, f1y1_r_ = 0, f1y2_r_ = 0;
    double f2p1_r_ = 0, f2p2_r_ = 0, f2y1_r_ = 0, f2y2_r_ = 0;
    int win_len_ = 4800;
    int win_pos_ = 0;
    int m_cur_ = 0;
    int s_cur_ = 0;
    double inv_m_len_ = 1.0 / (4.0 * 4800.0);
    double inv_s_len_ = 1.0 / (30.0 * 4800.0);
    double lval_ = 0.0;
    std::array<double, kMWinCnt> m_buf_{};
    std::array<double, kSWinCnt> s_buf_{};
    double m_visual_ = -144.0;
    double s_visual_ = -144.0;
    double m_peak_ = -144.0;
    double s_peak_ = -144.0;
};

} // namespace jkk_vis
