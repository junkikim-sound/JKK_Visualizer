#pragma once
// =====================================================================
// jkk_vis_core.h  -  Platform-independent 60/120 FPS JKK Visualizer Engine
//
// Ports all 6 JKK_Visualizer modules (LUFS, Gonio, Symbiote + Living Fluid,
// Scope, Spectrum, Spectrogram) to compiled C++17 with dt-normalized
// smoothing/decay and fractional spectrogram scrolling so 30/60/120 FPS
// feel identical in timing while rendering silky-smoothly above REAPER's
// 30 Hz defer() ceiling.
// =====================================================================

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <sstream>
#include <string>
#include <vector>

namespace jkk_vis {

static constexpr double kPi = 3.14159265358979323846;
static constexpr double kLog10_20 = 20.0 / 2.30258509299404568402;
static constexpr int kBufLen = 100000;
static constexpr int kFftSize = 4096;
static constexpr int kFftBins = 2048;
static constexpr const char* kSection = "JKK_Visualizer";

struct Color {
    float r = 1.0f;
    float g = 1.0f;
    float b = 1.0f;
    float a = 1.0f;
};

struct Vec2 {
    float x = 0.0f;
    float y = 0.0f;
};

struct PixelDot {
    float x = 0.0f;
    float y = 0.0f;
    Color col;
};

enum class CursorKind {
    Arrow = 0,
    ResizeEW,
    ResizeNS,
    MoveAll,
};

enum BitmapId {
    kBitmapSpectrogram = 1,
    kBitmapLivingFluid = 2,
};

inline float Clamp01(float v) {
    return v < 0.0f ? 0.0f : (v > 1.0f ? 1.0f : v);
}

inline double ClampD(double v, double lo, double hi) {
    return v < lo ? lo : (v > hi ? hi : v);
}

// Convert 30 Hz per-frame smoothing factor k30 into equivalent factor for dt seconds.
inline double SmoothAlphaFrom30Hz(double k30, double dt) {
    if (k30 <= 0.0) return 0.0;
    if (k30 >= 0.9999) return 1.0;
    double frames = std::max(0.0, dt * 30.0);
    return 1.0 - std::pow(1.0 - k30, frames);
}

// Premultiplied BGRA8888 (little-endian uint32: B | G<<8 | R<<16 | A<<24).
// Matches both Direct2D DXGI_FORMAT_B8G8R8A8_UNORM (PREMULTIPLIED) and
// macOS CoreGraphics (kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little).
inline uint32_t PackPremulBGRA(float r, float g, float b, float a) {
    float ca = Clamp01(a);
    uint32_t ba = static_cast<uint32_t>(std::lround(ca * 255.0f));
    uint32_t br = static_cast<uint32_t>(std::lround(Clamp01(r) * ca * 255.0f));
    uint32_t bg = static_cast<uint32_t>(std::lround(Clamp01(g) * ca * 255.0f));
    uint32_t bb = static_cast<uint32_t>(std::lround(Clamp01(b) * ca * 255.0f));
    return (ba << 24) | (br << 16) | (bg << 8) | bb;
}

inline uint32_t PackOpaqueBGRA(float r, float g, float b) {
    uint32_t br = static_cast<uint32_t>(std::lround(Clamp01(r) * 255.0f));
    uint32_t bg = static_cast<uint32_t>(std::lround(Clamp01(g) * 255.0f));
    uint32_t bb = static_cast<uint32_t>(std::lround(Clamp01(b) * 255.0f));
    return 0xFF000000u | (br << 16) | (bg << 8) | bb;
}

struct InputState {
    float mouse_x = -1e6f;
    float mouse_y = -1e6f;
    bool hovered = false;
    bool left_down = false;
    bool middle_clicked = false;
    float wheel_delta = 0.0f; // Standard 120 per notch
};

class IHost {
public:
    virtual ~IHost() = default;
    virtual double ReadGmem(int index) = 0;
    virtual void WriteGmem(int index, double value) = 0;
    virtual std::string GetExtState(const char* section, const char* key) = 0;
    virtual void SetExtState(const char* section, const char* key, const char* value, bool persist) = 0;
    virtual bool HasExtState(const char* section, const char* key) = 0;
    virtual double TimePrecise() = 0;
    virtual int GetPlayState() = 0;
    virtual double GetCursorPosition() = 0;
    virtual void MainOnCommand(int command, int flag) = 0;
    virtual bool IsDocked() = 0;
    virtual void RequestToggleDock() = 0;
    virtual void QueueAction(const std::string& action) = 0;
};

// Publishes once-per-second runtime CPU telemetry into REAPER's in-memory
// ExtState("JKK_ProfilerRuntime", "JKK_Visualizer") using the exact wire
// format of JKK_CallbackMeter.lua so JKK Profiler measures the native C++
// engine accurately alongside Lua scripts.
class ProfilerReporter {
public:
    void Start(IHost& host, double now) {
        win_start_ = now;
        busy_sec_ = 0.0;
        peak_sec_ = 0.0;
        frames_ = 0;
        if (now > 0.0) {
            char buf[96];
            std::snprintf(buf, sizeof(buf), "%.9f|0.000|0.000|0.0", now);
            host.SetExtState("JKK_ProfilerRuntime", "JKK_Visualizer", buf, false);
        }
    }

    void Record(IHost& host, double elapsed_sec, double now, bool rendered = true) {
        if (now <= 0.0) return;
        if (win_start_ <= 0.0 || now < win_start_) {
            win_start_ = now;
            busy_sec_ = 0.0;
            peak_sec_ = 0.0;
            frames_ = 0;
        }
        if (elapsed_sec > 0.0) {
            busy_sec_ += elapsed_sec;
            if (elapsed_sec > peak_sec_) peak_sec_ = elapsed_sec;
        }
        if (rendered) ++frames_;
        double span = now - win_start_;
        if (span >= 1.0) {
            char buf[96];
            std::snprintf(buf, sizeof(buf), "%.9f|%.3f|%.3f|%.1f",
                          now,
                          1000.0 * busy_sec_ / span,
                          1000.0 * peak_sec_,
                          static_cast<double>(frames_) / span);
            host.SetExtState("JKK_ProfilerRuntime", "JKK_Visualizer", buf, false);
            win_start_ = now;
            busy_sec_ = 0.0;
            peak_sec_ = 0.0;
            frames_ = 0;
        }
    }

    void Reset() {
        win_start_ = 0.0;
        busy_sec_ = 0.0;
        peak_sec_ = 0.0;
        frames_ = 0;
    }

private:
    double win_start_ = 0.0;
    double busy_sec_ = 0.0;
    double peak_sec_ = 0.0;
    int frames_ = 0;
};

class IPainter {
public:
    virtual ~IPainter() = default;
    virtual void FillRect(float x, float y, float w, float h, const Color& c) = 0;
    virtual void StrokeRect(float x, float y, float w, float h, const Color& c, float width = 1.0f) = 0;
    virtual void DrawLine(float x1, float y1, float x2, float y2, const Color& c, float width = 1.0f) = 0;
    virtual void DrawPolyline(const Vec2* pts, int count, const Color& c, float width = 1.0f) = 0;
    virtual void FillTriangle(float x1, float y1, float x2, float y2, float x3, float y3, const Color& c) = 0;
    virtual void DrawDots(const PixelDot* dots, int count) = 0;
    virtual void MeasureText(const char* text, const char* family, float px, bool bold, float& out_w, float& out_h) = 0;
    virtual void DrawText(const char* text, float x, float y, const char* family, float px, bool bold, const Color& c) = 0;
    virtual void UploadBitmap(int id, int w, int h, const uint32_t* bgra_premul, int dirty_x0, int dirty_x1) = 0;
    virtual void BlitBitmap(int id, float sx, float sy, float sw, float sh, float dx, float dy, float dw, float dh) = 0;
    virtual void SetCursor(CursorKind kind) = 0;
};

// =====================================================================
// LivingFluidSolver - exact C++17 port of visualizer_livingfluid.lua
// =====================================================================
class LivingFluidSolver {
public:
    struct Point {
        double x = 0, y = 0, vx = 0, vy = 0, ax = 0, ay = 0;
        int neighbors = 0;
        double inward_x = 0, inward_y = 0;
    };
    struct Tip {
        int anchor_idx = 0;
        double age = 0, life = 1;
        double ux = 1, uy = 0;
        double bend = 0, radius = 0.22, length = 0.14, strength = 1, support = 1;
    };

    static constexpr int kCount = 64;
    static constexpr double kStep = 1.0 / 60.0;
    static constexpr double kSpacing = 0.135;
    static constexpr double kCohesion = 22.0;
    static constexpr double kRepulsion = 290.0;
    static constexpr double kViscosity = 4.0;
    static constexpr double kField = 1.8;
    static constexpr double kImpulse = 58.0;
    static constexpr double kKernel = 0.245;
    static constexpr double kThreshold = 0.36;
    static constexpr double kRestScale = 0.5625;
    static constexpr double kEnergyGrowth = 0.30;
    static constexpr double kEnergyPull = 3.4;
    static constexpr double kAttackRate = 22.0;
    static constexpr double kReleaseRate = 4.5;
    static constexpr double kDepthHalf = 2.2;
    static constexpr int kResolution = 96;
    static constexpr int kLiteResolution = 64;
    static constexpr double kRasterExtent = 2.8;
    static constexpr int kMaxSubsteps = 3;

    static constexpr double kTravelSoftEdge = 0.90;
    static constexpr double kTravelHardEdge = 1.10;
    static constexpr double kTravelCornerRadius = 0.34;
    static constexpr double kDriftCenterOffset = 0.44;
    static constexpr double kIdleDriftStrength = 0.24;
    static constexpr double kFlowFieldSpeed = 0.57;
    static constexpr double kFlowFieldScale = 1.35;
    static constexpr double kIdleCenterAttraction = 0.32;

    static constexpr double kMagneticForce = 7.0;
    static constexpr double kMagneticFocus = 0.22;
    static constexpr double kMagneticLifetimeMin = 0.65;
    static constexpr double kMagneticLifetimeMax = 2.40;
    static constexpr double kIdleMagneticRate = 0.23;
    static constexpr double kBassMagneticResponse = 1.7;
    static constexpr int kMagneticMaxFoci = 3;

    LivingFluidSolver() {
        points_.resize(kCount);
        for (int i = 0; i < kCount; ++i) {
            double idx1 = static_cast<double>(i + 1);
            double angle = idx1 * 2.399963;
            double radius = kSpacing * 0.53 * std::sqrt(idx1);
            points_[i].x = radius * std::cos(angle);
            points_[i].y = radius * std::sin(angle);
        }
        tip_seed_ = 123456789u;
    }

    double LastUpdate() const { return last_update_; }

    void Update(double now, double bass, double attack, double release) {
        if (!has_update_) {
            last_update_ = now;
            has_update_ = true;
            return;
        }
        double elapsed = now - last_update_;
        last_update_ = now;
        if (elapsed < 0.0 || elapsed > 0.35) {
            carry_ = 0.0;
            return;
        }
        double max_carry = kStep * kMaxSubsteps;
        carry_ = std::min(carry_ + elapsed, max_carry);
        double energy = 1.0 - std::exp(-std::max(0.0, bass));
        int steps = 0;
        while (carry_ >= kStep && steps < kMaxSubsteps) {
            Step(energy, attack, release);
            carry_ -= kStep;
            ++steps;
        }
    }

    void Draw(IPainter& painter, float cx, float cy, float side, double now,
              double bass, double attack, double release, bool lite,
              const Color& c1, const Color& c2, const Color& c3) {
        Update(now, bass, attack, release);
        if (side < 1.0f) return;

        int n = lite ? kLiteResolution : kResolution;
        int nn = n * n;
        if (static_cast<int>(density_.size()) != nn) {
            density_.assign(nn, 0.0f);
            pixels_.assign(nn, 0u);
        } else {
            std::fill(density_.begin(), density_.end(), 0.0f);
        }
        UpdatePalette(c1, c2, c3);

        double half_n = n * 0.5;
        double scale = n / kRasterExtent;
        double h = kKernel * scale;
        double inv_h = 1.0 / h;

        for (const auto& p : points_) {
            double px = half_n + p.x * scale;
            double py = half_n + p.y * scale;
            int r0 = std::max(0, static_cast<int>(std::floor(py - h)));
            int r1 = std::min(n - 1, static_cast<int>(std::floor(py + h)));
            for (int row = r0; row <= r1; ++row) {
                double dy = (row + 0.5 - py) * inv_h;
                double dy2 = dy * dy;
                if (dy2 < 1.0) {
                    double rem = 1.0 - dy2;
                    double span = std::sqrt(rem) * h;
                    int c0 = std::max(0, static_cast<int>(std::floor(px - span)));
                    int c1_col = std::min(n - 1, static_cast<int>(std::floor(px + span)));
                    int base = row * n;
                    for (int col = c0; col <= c1_col; ++col) {
                        double dx = (col + 0.5 - px) * inv_h;
                        double k = rem - dx * dx;
                        if (k > 0.0) {
                            float kf = static_cast<float>(k);
                            density_[base + col] += kf * kf * kf;
                        }
                    }
                }
            }
        }

        float alpha_mul = static_cast<float>(h * 0.85);
        for (int i = 0; i < nn; ++i) {
            float depth = density_[i] - static_cast<float>(kThreshold);
            if (depth <= 0.0f) {
                pixels_[i] = 0u;
            } else {
                int pidx = static_cast<int>(std::floor(255.0f * depth / (depth + static_cast<float>(kDepthHalf))));
                pidx = std::clamp(pidx, 0, 255);
                const Color& ink = palette_[pidx];
                float af = std::min(1.0f, depth * alpha_mul);
                pixels_[i] = PackPremulBGRA(ink.r, ink.g, ink.b, ink.a * af);
            }
        }

        painter.UploadBitmap(kBitmapLivingFluid, n, n, pixels_.data(), -1, -1);
        float width = side * static_cast<float>((kRestScale + kEnergyGrowth * fast_) * kRasterExtent / 2.4);
        painter.BlitBitmap(kBitmapLivingFluid, 0.0f, 0.0f, static_cast<float>(n), static_cast<float>(n),
                           cx - width * 0.5f, cy - width * 0.5f, width, width);
    }

private:
    double TipRandom() {
        tip_seed_ = static_cast<uint32_t>((static_cast<uint64_t>(tip_seed_) * 48271ull) % 2147483647ull);
        if (tip_seed_ == 0) tip_seed_ = 1;
        return static_cast<double>(tip_seed_) / 2147483647.0;
    }

    static double SmoothUnit(double x) {
        x = ClampD(x, 0.0, 1.0);
        return x * x * (3.0 - 2.0 * x);
    }

    static void TravelBoundary(double x, double y, double half_width, double& dist, double& nx, double& ny) {
        double inset = half_width - kTravelCornerRadius;
        double dx = std::fabs(x) - inset;
        double dy = std::fabs(y) - inset;
        double ox = std::max(0.0, dx);
        double oy = std::max(0.0, dy);
        double len = std::sqrt(ox * ox + oy * oy);
        double sx = x < 0.0 ? -1.0 : 1.0;
        double sy = y < 0.0 ? -1.0 : 1.0;
        if (len > 0.0) {
            dist = len - kTravelCornerRadius;
            nx = sx * ox / len;
            ny = sy * oy / len;
        } else if (dx > dy) {
            dist = dx - kTravelCornerRadius;
            nx = sx;
            ny = 0.0;
        } else {
            dist = dy - kTravelCornerRadius;
            nx = 0.0;
            ny = sy;
        }
    }

    void ApplyMagneticTips(double dt) {
        double bass = std::min(1.0, 0.65 * fast_ + 0.35 * slow_ + 0.65 * kick_);
        double gain = 1.0 + kBassMagneticResponse * bass;
        double spawn_rate = kIdleMagneticRate * gain * gain;
        if (static_cast<int>(tips_.size()) < kMagneticMaxFoci && TipRandom() < 1.0 - std::exp(-spawn_rate * dt)) {
            int anchor = -1;
            double strength = 0.0;
            for (int tries = 0; tries < 10; ++tries) {
                int idx = static_cast<int>(std::floor(TipRandom() * points_.size()));
                idx = std::clamp(idx, 0, static_cast<int>(points_.size()) - 1);
                const auto& p = points_[idx];
                double exposure = std::sqrt(p.inward_x * p.inward_x + p.inward_y * p.inward_y);
                double bd, bnx, bny;
                TravelBoundary(p.x, p.y, kTravelSoftEdge, bd, bnx, bny);
                bool avail = (p.neighbors >= 2) && (exposure > 0.032 * p.neighbors) && (bd < -0.04);
                for (const auto& tip : tips_) {
                    double dx = p.x - points_[tip.anchor_idx].x;
                    double dy = p.y - points_[tip.anchor_idx].y;
                    if (dx * dx + dy * dy < kMagneticFocus * kMagneticFocus) {
                        avail = false;
                        break;
                    }
                }
                if (avail) {
                    anchor = idx;
                    strength = exposure;
                    break;
                }
            }
            if (anchor >= 0 && strength > 1e-9) {
                Tip tip;
                tip.anchor_idx = anchor;
                tip.age = 0.0;
                tip.life = kMagneticLifetimeMin + (kMagneticLifetimeMax - kMagneticLifetimeMin) * TipRandom();
                tip.ux = -points_[anchor].inward_x / strength;
                tip.uy = -points_[anchor].inward_y / strength;
                tip.bend = (TipRandom() - 0.5) * 1.2;
                tip.radius = kMagneticFocus * (0.80 + 0.40 * TipRandom());
                tip.length = 0.14 + 0.13 * TipRandom();
                tip.strength = 0.65 + 0.35 * TipRandom();
                tip.support = 1.0;
                tips_.push_back(tip);
            }
        }

        for (int i = static_cast<int>(tips_.size()) - 1; i >= 0; --i) {
            Tip& tip = tips_[i];
            tip.age += dt;
            if (tip.age >= tip.life) {
                tips_.erase(tips_.begin() + i);
                continue;
            }
            const auto& p = points_[tip.anchor_idx];
            double support = std::min(1.0, p.neighbors / 3.0);
            tip.support += (support - tip.support) * (1.0 - std::exp(-8.0 * dt));
            double attack_t = std::min(tip.life * 0.36, 0.44 / (1.0 + bass));
            double release_t = std::min(tip.life * 0.43, 0.48);
            double env = SmoothUnit(tip.age / attack_t) * SmoothUnit((tip.life - tip.age) / release_t);
            double bend = tip.bend * std::sin(tip.age * 2.0);
            double cb = std::cos(bend), sb = std::sin(bend);
            double ux = tip.ux * cb - tip.uy * sb;
            double uy = tip.uy * cb + tip.ux * sb;
            double length = tip.length * (1.0 + 0.45 * bass);
            double fx = p.x + ux * length;
            double fy = p.y + uy * length;
            double bd, bnx, bny;
            TravelBoundary(fx, fy, kTravelHardEdge - 0.07, bd, bnx, bny);
            double edge = SmoothUnit(-bd / 0.17);
            double force = kMagneticForce * gain * tip.strength * env * tip.support * edge;
            double inv_r = 1.0 / tip.radius;
            double inv_r_across = 1.0 / (0.63 * tip.radius);
            for (auto& q : points_) {
                double dx = q.x - p.x;
                double dy = q.y - p.y;
                double along = (dx * ux + dy * uy) * inv_r;
                double across = (dx * uy - dy * ux) * inv_r_across;
                double footprint = along * along + across * across;
                double falloff = std::max(0.0, 1.0 - footprint);
                if (falloff > 0.0) {
                    double tx = fx - q.x;
                    double ty = fy - q.y;
                    double pull = force * falloff * falloff / std::max(length, std::sqrt(tx * tx + ty * ty));
                    q.ax += tx * pull;
                    q.ay += ty * pull;
                }
            }
        }
    }

    void Step(double bass, double attack, double release) {
        double dt = kStep;
        clock_ += dt;
        double t = clock_;
        double rate = (bass > fast_) ? (kAttackRate * attack) : (kReleaseRate * release);
        fast_ += (bass - fast_) * (1.0 - std::exp(-rate * dt));
        slow_ += (fast_ - slow_) * (1.0 - std::exp(-2.0 * dt));
        double onset = fast_ - slow_;
        if (onset > 0.075 && !latched_) {
            bearing_ = std::fmod(bearing_ + 2.4 + std::sin(t * 1.37), 2.0 * kPi);
            if (bearing_ < 0.0) bearing_ += 2.0 * kPi;
            latched_ = true;
        } else if (onset < 0.04) {
            latched_ = false;
        }
        kick_ = std::max(kick_ * std::exp(-7.0 * dt), onset);

        double ux = std::cos(bearing_), uy = std::sin(bearing_);
        double wx = 0.47 * std::sin(t * 0.69 + std::sin(t * 0.33));
        double wy = 0.49 * std::cos(t * 0.81 + std::cos(t * 0.29));
        double phase = t * kFlowFieldSpeed;
        double quiet = 1.0 - SmoothUnit(0.75 * fast_ + 0.35 * slow_ + 1.4 * kick_);
        double center = 0.48 + (kIdleCenterAttraction - 0.48) * quiet;
        double drift = kIdleDriftStrength * quiet;
        double offset = kDriftCenterOffset * quiet;
        double center_x = offset * (0.74 * std::sin(phase * 0.61) + 0.26 * std::cos(phase * 0.31));
        double center_y = offset * (0.74 * std::cos(phase * 0.49) + 0.26 * std::sin(phase * 0.87));
        double c_wave = std::cos(t * 0.83);
        double field_gain = kField * (0.4 + kEnergyPull * fast_ + 0.6 * c_wave * c_wave);

        for (auto& p : points_) {
            double dx = wx - p.x;
            double dy = wy - p.y;
            double pull = field_gain * std::exp(-8.0 * (dx * dx + dy * dy));
            double along = p.x * ux + p.y * uy;
            double shock = kImpulse * kick_ * std::exp(-20.0 * (along - 0.32) * (along - 0.32));
            p.ax = dx * pull + ux * shock - center * (p.x - center_x) + 0.28 * std::sin(4.0 * p.y + t * 0.48);
            p.ay = dy * pull + uy * shock - center * (p.y - center_y) + 0.29 * std::cos(4.0 * p.x - t * 0.57);
            double fx = p.x * kFlowFieldScale;
            double fy = p.y * kFlowFieldScale;
            p.ax += drift * (0.68 * std::sin(fy + phase) + 0.32 * std::cos(fx - fy - phase * 0.61));
            p.ay += drift * (0.72 * std::cos(fx - phase * 0.83) + 0.28 * std::sin(fx + fy + phase * 0.47));
            p.neighbors = 0;
            p.inward_x = 0.0;
            p.inward_y = 0.0;
        }

        double reach = kSpacing * 2.15;
        double reach2 = reach * reach;
        double inv_reach = 1.0 / reach;
        double tip_dist2 = (kSpacing * 1.55) * (kSpacing * 1.55);
        int n_pts = static_cast<int>(points_.size());
        for (int i = 0; i < n_pts - 1; ++i) {
            auto& p = points_[i];
            for (int j = i + 1; j < n_pts; ++j) {
                auto& q = points_[j];
                double dx = q.x - p.x;
                if (dx <= -reach || dx >= reach) continue;
                double dy = q.y - p.y;
                if (dy <= -reach || dy >= reach) continue;
                double d2 = dx * dx + dy * dy;
                if (d2 >= reach2) continue;
                double d = std::sqrt(d2 > 1e-10 ? d2 : 1e-10);
                double weight = 1.0 - d * inv_reach;
                double strain = d - kSpacing;
                double force = strain * (strain < 0.0 ? kRepulsion : kCohesion) * weight / d;
                double visc = kViscosity * weight;
                double fx = dx * force + (q.vx - p.vx) * visc;
                double fy = dy * force + (q.vy - p.vy) * visc;
                p.ax += fx; p.ay += fy;
                q.ax -= fx; q.ay -= fy;
                if (d2 < tip_dist2) {
                    p.neighbors++; q.neighbors++;
                    p.inward_x += dx; p.inward_y += dy;
                    q.inward_x -= dx; q.inward_y -= dy;
                }
            }
        }

        ApplyMagneticTips(dt);

        double damping = std::exp(-1.3 * dt);
        for (auto& p : points_) {
            double dist, nx, ny;
            TravelBoundary(p.x, p.y, kTravelSoftEdge, dist, nx, ny);
            double wall = 95.0 * std::max(0.0, dist);
            double vx = (p.vx + (p.ax - wall * nx) * dt) * damping;
            double vy = (p.vy + (p.ay - wall * ny) * dt) * damping;
            double x = p.x + vx * dt;
            double y = p.y + vy * dt;
            TravelBoundary(x, y, kTravelHardEdge, dist, nx, ny);
            if (dist > 0.0) {
                x -= dist * nx;
                y -= dist * ny;
                double outward = std::max(0.0, vx * nx + vy * ny);
                vx -= outward * nx;
                vy -= outward * ny;
            }
            p.x = x; p.y = y; p.vx = vx; p.vy = vy;
        }
    }

    void UpdatePalette(const Color& c1, const Color& c2, const Color& c3) {
        auto same = [](const Color& a, const Color& b) {
            return a.r == b.r && a.g == b.g && a.b == b.b && a.a == b.a;
        };
        if (palette_valid_ && same(pal_c1_, c1) && same(pal_c2_, c2) && same(pal_c3_, c3)) return;
        pal_c1_ = c1; pal_c2_ = c2; pal_c3_ = c3;
        palette_valid_ = true;
        for (int i = 0; i < 256; ++i) {
            float depth = i / 255.0f;
            const Color& outer = (depth < 0.5f) ? c3 : c2;
            const Color& inner = (depth < 0.5f) ? c2 : c1;
            float blend = (i == 255) ? 1.0f : std::fmod(depth * 2.0f, 1.0f);
            float shade = 1.0f - 0.45f * depth;
            palette_[i] = Color{
                (outer.r + (inner.r - outer.r) * blend) * shade,
                (outer.g + (inner.g - outer.g) * blend) * shade,
                (outer.b + (inner.b - outer.b) * blend) * shade,
                outer.a + (inner.a - outer.a) * blend
            };
        }
    }

    std::vector<Point> points_;
    std::vector<Tip> tips_;
    std::vector<float> density_;
    std::vector<uint32_t> pixels_;
    std::array<Color, 256> palette_{};
    Color pal_c1_{}, pal_c2_{}, pal_c3_{};
    bool palette_valid_ = false;
    bool has_update_ = false;
    double last_update_ = 0.0;
    double clock_ = 0.0;
    double carry_ = 0.0;
    double fast_ = 0.0;
    double slow_ = 0.0;
    double kick_ = 0.0;
    double bearing_ = 0.0;
    bool latched_ = false;
    uint32_t tip_seed_ = 1u;
};

// =====================================================================
// VisualizerEngine - manages state, gmem sync, layout, interactions,
// and rendering of all 6 modules at arbitrary FPS (30/60/120+).
// =====================================================================
class VisualizerEngine {
public:
    struct ModuleRect {
        int order_pos = 0; // 0..5
        int mod_id = 1;    // 1..6
        float x = 0, y = 0, w = 0, h = 0;
    };

    explicit VisualizerEngine(IHost& host) : host_(host) {
        spec_smooth_vals_.assign(4096, -144.0);
        spec_peaks_.assign(4096, -144.0);
        spec_peak_times_.assign(4096, 0.0);
    }

    void Initialize() {
        LoadInitialSettings();
        last_signal_time_ = host_.TimePrecise();
        last_frame_time_ = last_signal_time_;
        last_lufs_cursor_pos_ = host_.GetCursorPosition();
        PublishMonitorRate();
    }

    void Shutdown() {
        // Restore default JSFX FFT interval & stop heartbeat
        host_.WriteGmem(390004, 0.0);
        host_.WriteGmem(390002, 0.0);
        host_.SetExtState(kSection, "VerticalLayout", std::to_string(layout_mode_).c_str(), true);
    }

    void SetFonts(const std::string& base_font, const std::string& lufs_font) {
        if (!base_font.empty()) font_name_ = base_font;
        if (!lufs_font.empty()) lufs_font_name_ = lufs_font;
    }

    void SetExternalLufsForceInf(bool force_inf) {
        ext_lufs_force_inf_ = force_inf;
    }

    int TargetFps() const { return target_fps_; }
    bool VerticalLayout() const { return layout_mode_ == 1; }
    bool PerfLite() const { return perf_lite_; }
    const std::string& SymbioteStyle() const { return symbiote_style_; }
    bool ModuleActive(int mod_id) const {
        if (mod_id < 1 || mod_id > 6) return false;
        return host_.ReadGmem(1150 + mod_id) == 1.0;
    }

    bool LufsResetThresholdEnabled() const { return lufs_reset_threshold_enabled_; }
    double LufsResetThresholdValue() const { return lufs_reset_threshold_value_; }
    bool LufsResetNotPlaying() const { return lufs_reset_not_playing_; }
    bool LufsResetCursorMoved() const { return lufs_reset_cursor_moved_; }
    bool LufsResetNoItem() const { return lufs_reset_no_item_; }

    void ToggleVerticalLayout() {
        layout_mode_ = 1 - layout_mode_;
        host_.SetExtState(kSection, "VerticalLayout", std::to_string(layout_mode_).c_str(), true);
        MarkDirty();
    }

    void ToggleModule(int mod_id) {
        if (mod_id < 1 || mod_id > 6) return;
        bool active = (host_.ReadGmem(1150 + mod_id) == 1.0);
        host_.WriteGmem(1150 + mod_id, active ? 0.0 : 1.0);
        std::ostringstream oss;
        for (int i = 1; i <= 6; ++i) {
            if (i > 1) oss << ',';
            oss << (host_.ReadGmem(1150 + i) == 1.0 ? 1 : 0);
        }
        host_.SetExtState(kSection, "ModuleActive", oss.str().c_str(), true);
        MarkDirty();
    }

    void SetSymbioteStyle(const std::string& style) {
        symbiote_style_ = (style == "original") ? "original" : "living_fluid";
        host_.SetExtState(kSection, "SymbioteStyle", symbiote_style_.c_str(), true);
        MarkDirty();
    }

    void SetTargetFps(int fps) {
        fps = std::clamp(fps, 5, 240);
        target_fps_ = fps;
        host_.SetExtState(kSection, "TargetFps", std::to_string(fps).c_str(), true);
        PublishMonitorRate();
        MarkDirty();
    }

    void ToggleLufsResetThreshold() {
        lufs_reset_threshold_enabled_ = !lufs_reset_threshold_enabled_;
        host_.SetExtState(kSection, "LufsResetThresholdEnabled", lufs_reset_threshold_enabled_ ? "1" : "0", true);
    }

    void SetLufsResetThresholdValue(double val) {
        lufs_reset_threshold_value_ = ClampD(val, -90.0, -20.0);
        host_.SetExtState(kSection, "LufsResetThresholdValue", std::to_string(lufs_reset_threshold_value_).c_str(), true);
    }

    void ToggleLufsResetNotPlaying() {
        lufs_reset_not_playing_ = !lufs_reset_not_playing_;
        host_.SetExtState(kSection, "LufsResetNotPlaying", lufs_reset_not_playing_ ? "1" : "0", true);
    }

    void ToggleLufsResetCursorMoved() {
        lufs_reset_cursor_moved_ = !lufs_reset_cursor_moved_;
        host_.SetExtState(kSection, "LufsResetCursorMoved", lufs_reset_cursor_moved_ ? "1" : "0", true);
    }

    void ToggleLufsResetNoItem() {
        lufs_reset_no_item_ = !lufs_reset_no_item_;
        host_.SetExtState(kSection, "LufsResetNoItemAtCursor", lufs_reset_no_item_ ? "1" : "0", true);
    }

    void MarkDirty() {
        standby_frames_ = 0;
        dirty_ = true;
    }

    double MeasuredFps() const { return measured_fps_; }
    double LastFrameMs() const { return last_frame_ms_; }

    // Renders one frame into painter of dimensions (width, height).
    // Returns false if skipped due to standby/low-CPU (caller can retain previous frame).
    bool RenderFrame(IPainter& painter, float width, float height, const InputState& input) {
        double frame_start = host_.TimePrecise();
        double dt = frame_start - last_frame_time_;
        if (dt <= 0.0 || dt > 0.25) dt = 1.0 / std::max(1, target_fps_);
        last_frame_time_ = frame_start;

        // Smoothed measured FPS
        double inst_fps = 1.0 / std::max(1e-4, dt);
        measured_fps_ = (measured_fps_ <= 0.0) ? inst_fps : (measured_fps_ * 0.9 + inst_fps * 0.1);

        // Heartbeat echo for JKK Monitor JSFX
        double hb = host_.ReadGmem(390001);
        if (hb > 0.0) host_.WriteGmem(390002, hb);

        // Periodically refresh ExtState-only preferences (every ~0.5s)
        if (frame_start - last_ext_poll_ >= 0.5) {
            PollExtState();
            last_ext_poll_ = frame_start;
        }

        UpdateSettingsFromGmem();
        CheckLufsAutoReset();

        // Top 30px global gain wheel / middle-click reset
        if ((input.wheel_delta != 0.0f || input.middle_clicked) &&
            input.mouse_y >= 0.0f && input.mouse_y < 30.0f &&
            input.mouse_x >= 0.0f && input.mouse_x <= width) {
            static constexpr int kTargetGmems[5] = {2, 6, 7, 8, 9};
            double change = (input.wheel_delta / 120.0) * 0.02;
            if (input.wheel_delta != 0.0f && std::fabs(change) < 0.01) {
                change = (input.wheel_delta > 0.0f) ? 0.02 : -0.02;
            }
            for (int mem : kTargetGmems) {
                double g = input.middle_clicked ? 0.5 : ClampD(host_.ReadGmem(mem) + change, 0.0, 1.0);
                host_.WriteGmem(mem, g);
                std::string key = "Gain_" + std::to_string(mem);
                host_.SetExtState(kSection, key.c_str(), FormatDouble(g, 4).c_str(), true);
            }
        }

        double mom_val = host_.ReadGmem(20);
        bool is_mouse_in = input.hovered && input.mouse_x >= 0.0f && input.mouse_x <= width &&
                           input.mouse_y >= 0.0f && input.mouse_y <= height;
        if (mom_val > -100.0 || is_mouse_in || input.left_down) {
            last_signal_time_ = frame_start;
        }
        is_standby_ = (frame_start - last_signal_time_) > 2.0;

        int wnd_sig = static_cast<int>(width) * 7919 + static_cast<int>(height) * 31 + (host_.IsDocked() ? 1 : 0);
        bool fluid_visible = (symbiote_style_ == "living_fluid") && (host_.ReadGmem(1153) == 1.0);
        if (perf_lite_ && is_standby_ &&
            (!fluid_visible || (frame_start - living_.LastUpdate()) < 0.09) &&
            standby_frames_ >= 2 && wnd_sig == standby_sig_ &&
            !dirty_ && !is_mouse_in && !input.left_down && drag_mode_ == DragMode::None) {
            return false;
        }
        if (is_standby_) standby_frames_++;
        else standby_frames_ = 0;
        standby_sig_ = wnd_sig;
        dirty_ = false;

        // Clear background
        painter.FillRect(0.0f, 0.0f, width, height, bg_col_);

        // Layout calculation
        std::vector<ModuleRect> rects = ComputeLayout(width, height);
        bool vert = (layout_mode_ == 1);

        // Hover & drag state machine for border resize / header reorder
        constexpr float kBorderHit = 5.0f;
        constexpr float kHeaderH = 24.0f;
        constexpr float kMinPx = 40.0f;

        int hover_border = -1;
        int hover_header = -1;
        if (is_mouse_in) {
            for (int k = 0; k < static_cast<int>(rects.size()) - 1; ++k) {
                float bpos = vert ? rects[k + 1].y : rects[k + 1].x;
                float mpos = vert ? input.mouse_y : input.mouse_x;
                if (std::fabs(mpos - bpos) <= kBorderHit) {
                    hover_border = k;
                    break;
                }
            }
            if (hover_border < 0) {
                for (int k = 0; k < static_cast<int>(rects.size()); ++k) {
                    const auto& r = rects[k];
                    if (input.mouse_x >= r.x && input.mouse_x < r.x + r.w &&
                        input.mouse_y >= r.y && input.mouse_y < r.y + kHeaderH) {
                        hover_header = k;
                        break;
                    }
                }
            }
        }

        if (input.left_down && !mouse_was_down_) {
            if (hover_border >= 0) {
                drag_mode_ = DragMode::Resize;
                drag_resize_k_ = hover_border;
            } else if (hover_header >= 0) {
                drag_mode_ = DragMode::ArmReorder;
                drag_src_k_ = hover_header;
                drag_start_x_ = input.mouse_x;
                drag_start_y_ = input.mouse_y;
            }
        } else if (input.left_down && drag_mode_ == DragMode::ArmReorder) {
            if (std::fabs(input.mouse_x - drag_start_x_) + std::fabs(input.mouse_y - drag_start_y_) > 6.0f) {
                drag_mode_ = DragMode::Reorder;
            }
        }

        if (drag_mode_ == DragMode::Resize && input.left_down) {
            int k = drag_resize_k_;
            if (k >= 0 && k + 1 < static_cast<int>(rects.size())) {
                const auto& r1 = rects[k];
                const auto& r2 = rects[k + 1];
                float span = vert ? (r1.h + r2.h) : (r1.w + r2.w);
                if (span > kMinPx * 2.0f) {
                    float origin = vert ? r1.y : r1.x;
                    float mpos = vert ? input.mouse_y : input.mouse_x;
                    float new1 = std::clamp(mpos - origin, kMinPx, span - kMinPx);
                    double combined = module_ratios_[r1.mod_id - 1] + module_ratios_[r2.mod_id - 1];
                    module_ratios_[r1.mod_id - 1] = combined * (new1 / span);
                    module_ratios_[r2.mod_id - 1] = combined - module_ratios_[r1.mod_id - 1];
                    host_.WriteGmem(1200 + r1.mod_id, module_ratios_[r1.mod_id - 1]);
                    host_.WriteGmem(1200 + r2.mod_id, module_ratios_[r2.mod_id - 1]);
                    rects = ComputeLayout(width, height);
                }
            }
        }

        if (!input.left_down && mouse_was_down_) {
            if (drag_mode_ == DragMode::Reorder) {
                int target_k = -1;
                for (int k = 0; k < static_cast<int>(rects.size()); ++k) {
                    const auto& r = rects[k];
                    if (input.mouse_x >= r.x && input.mouse_x < r.x + r.w &&
                        input.mouse_y >= r.y && input.mouse_y < r.y + r.h) {
                        target_k = k;
                        break;
                    }
                }
                if (target_k >= 0 && drag_src_k_ >= 0 && target_k != drag_src_k_ &&
                    drag_src_k_ < static_cast<int>(rects.size())) {
                    int src_pos = rects[drag_src_k_].order_pos;
                    int dst_pos = rects[target_k].order_pos;
                    int item = ui_order_[src_pos];
                    if (src_pos < dst_pos) {
                        for (int p = src_pos; p < dst_pos; ++p) ui_order_[p] = ui_order_[p + 1];
                    } else {
                        for (int p = src_pos; p > dst_pos; --p) ui_order_[p] = ui_order_[p - 1];
                    }
                    ui_order_[dst_pos] = item;
                    std::ostringstream oss;
                    for (int i = 0; i < 6; ++i) {
                        host_.WriteGmem(1101 + i, ui_order_[i]);
                        if (i > 0) oss << ',';
                        oss << ui_order_[i];
                    }
                    host_.SetExtState(kSection, "ModuleOrder", oss.str().c_str(), true);
                    rects = ComputeLayout(width, height);
                }
            } else if (drag_mode_ == DragMode::Resize) {
                std::ostringstream oss;
                for (int i = 0; i < 6; ++i) {
                    if (i > 0) oss << ',';
                    oss << FormatDouble(module_ratios_[i], 4);
                }
                host_.SetExtState(kSection, "ModuleRatios", oss.str().c_str(), true);
            }
            drag_mode_ = DragMode::None;
        }
        mouse_was_down_ = input.left_down;
        bool ui_drag = (drag_mode_ != DragMode::None);

        // Draw each active module
        double s2 = host_.ReadGmem(3);
        for (int k = 0; k < static_cast<int>(rects.size()); ++k) {
            const auto& r = rects[k];
            int target_gmem = ModuleGainGmem(r.mod_id);

            if ((input.wheel_delta != 0.0f || input.middle_clicked) && target_gmem > 0 &&
                input.mouse_y >= r.y + 30.0f && input.mouse_x >= r.x &&
                input.mouse_x <= r.x + r.w && input.mouse_y <= r.y + r.h) {
                double change = (input.wheel_delta / 120.0) * 0.02;
                if (input.wheel_delta != 0.0f && std::fabs(change) < 0.01) {
                    change = (input.wheel_delta > 0.0f) ? 0.02 : -0.02;
                }
                double g = input.middle_clicked ? 0.5 : ClampD(host_.ReadGmem(target_gmem) + change, 0.0, 1.0);
                host_.WriteGmem(target_gmem, g);
                std::string key = "Gain_" + std::to_string(target_gmem);
                host_.SetExtState(kSection, key.c_str(), FormatDouble(g, 4).c_str(), true);
            }

            double mod_raw_gain = (target_gmem > 0) ? host_.ReadGmem(target_gmem) : 0.5;
            double specific_gain = 0.0 + (2.0 - 0.0) * mod_raw_gain;
            double specific_zoom = 0.0 + (2.5 - 0.0) * mod_raw_gain;
            double specific_ceil = 100.0 + (20.0 - 100.0) * mod_raw_gain;
            double floor_db = -45.0 + (-45.0 - (-45.0)) * s2;

            if (r.w >= 1.0f && r.h >= 1.0f) {
                switch (r.mod_id) {
                    case 1: DrawLufs(painter, r.x, r.y, r.w, r.h, input, ui_drag); break;
                    case 2: DrawGonio(painter, r.x, r.y, r.w, r.h, specific_gain, dt, frame_start, input); break;
                    case 3: DrawSymbiote(painter, r.x, r.y, r.w, r.h, specific_gain, dt, frame_start); break;
                    case 4: DrawScope(painter, r.x, r.y, r.w, r.h, specific_zoom, frame_start, input, ui_drag); break;
                    case 5: DrawSpectrum(painter, r.x, r.y, r.w, r.h, specific_ceil, floor_db, dt, frame_start, input, ui_drag, width); break;
                    case 6: DrawSpectrogram(painter, r.x, r.y, r.w, r.h, mod_raw_gain, dt, input, ui_drag, width); break;
                    default: break;
                }
            }

            if (k > 0) {
                if (vert) painter.DrawLine(0.0f, r.y, width, r.y, line_col_);
                else painter.DrawLine(r.x, 0.0f, r.x, height, line_col_);
            }
        }

        // Drag overlays & cursor feedback
        if (drag_mode_ == DragMode::Reorder) {
            painter.SetCursor(CursorKind::MoveAll);
            for (int k = 0; k < static_cast<int>(rects.size()); ++k) {
                const auto& r = rects[k];
                if (k != drag_src_k_ && input.mouse_x >= r.x && input.mouse_x < r.x + r.w &&
                    input.mouse_y >= r.y && input.mouse_y < r.y + r.h) {
                    painter.FillRect(r.x, r.y, r.w, r.h, {1, 1, 1, 0.08f});
                    painter.StrokeRect(r.x, r.y, r.w - 1.0f, r.h - 1.0f, {1, 1, 1, 0.5f});
                }
            }
            if (drag_src_k_ >= 0 && drag_src_k_ < static_cast<int>(rects.size())) {
                const auto& sr = rects[drag_src_k_];
                painter.FillRect(sr.x, sr.y, sr.w, sr.h, {0, 0, 0, 0.35f});
                const char* label = ModuleName(sr.mod_id);
                float fsz = TitleFontPx();
                float tw = 0, th = 0;
                painter.MeasureText(label, font_name_.c_str(), fsz, false, tw, th);
                float bx = input.mouse_x + 12.0f;
                float by = input.mouse_y - th - 12.0f;
                painter.FillRect(bx - 6.0f, by - 4.0f, tw + 12.0f, th + 8.0f, {bg_col_.r, bg_col_.g, bg_col_.b, 0.9f});
                painter.StrokeRect(bx - 6.0f, by - 4.0f, tw + 12.0f, th + 8.0f, {1, 1, 1, 0.9f});
                painter.DrawText(label, bx, by, font_name_.c_str(), fsz, false, {1, 1, 1, 1});
            }
        } else if (hover_border >= 0 || drag_mode_ == DragMode::Resize) {
            painter.SetCursor(vert ? CursorKind::ResizeNS : CursorKind::ResizeEW);
            int k = (drag_mode_ == DragMode::Resize) ? drag_resize_k_ : hover_border;
            if (k >= 0 && k + 1 < static_cast<int>(rects.size())) {
                const auto& r2 = rects[k + 1];
                if (vert) painter.FillRect(0.0f, r2.y - 1.0f, width, 3.0f, {1, 1, 1, 0.25f});
                else painter.FillRect(r2.x - 1.0f, 0.0f, 3.0f, height, {1, 1, 1, 0.25f});
            }
        } else if (hover_header >= 0) {
            painter.SetCursor(CursorKind::MoveAll);
            const auto& r = rects[hover_header];
            painter.FillRect(r.x, r.y, r.w, kHeaderH, {1, 1, 1, 0.06f});
        } else {
            painter.SetCursor(CursorKind::Arrow);
        }

        last_frame_ms_ = (host_.TimePrecise() - frame_start) * 1000.0;
        return true;
    }

    static const char* ModuleName(int mod_id) {
        static constexpr const char* kNames[6] = {"LUFS", "Gonio", "Symbiote", "Scope", "Spectrum", "Spectrogram"};
        return (mod_id >= 1 && mod_id <= 6) ? kNames[mod_id - 1] : "?";
    }

private:
    enum class DragMode { None, Resize, ArmReorder, Reorder };

    struct GonioPeak { float px, py; double time; };
    struct ScopeBucket { int64_t id = -1; double min_v = 0.0; double max_v = 0.0; };

    static int ModuleGainGmem(int mod_id) {
        switch (mod_id) {
            case 2: return 2;
            case 3: return 7;
            case 4: return 6;
            case 5: return 8;
            case 6: return 9;
            default: return 0;
        }
    }

    static std::string FormatDouble(double v, int prec) {
        char buf[64];
        std::snprintf(buf, sizeof(buf), "%.*f", prec, v);
        return buf;
    }

    static std::string FreqToNote(double freq) {
        if (freq <= 0.0) return "N/A";
        static constexpr const char* kNotes[12] = {"C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"};
        double n = 12.0 * std::log2(freq / 440.0) + 69.0;
        int midi_int = static_cast<int>(std::floor(n + 0.5));
        int note_idx = ((midi_int % 12) + 12) % 12;
        int octave = static_cast<int>(std::floor(midi_int / 12.0)) - 1;
        return std::string(kNotes[note_idx]) + std::to_string(octave);
    }

    float TitleFontPx() const {
        return std::max(6.0f, static_cast<float>(14.0 * font_scale_));
    }

    double ParseExtDouble(const char* key, double fallback) {
        std::string s = host_.GetExtState(kSection, key);
        if (s.empty()) return fallback;
        char* end = nullptr;
        double v = std::strtod(s.c_str(), &end);
        return (end != s.c_str()) ? v : fallback;
    }

    void PublishMonitorRate() {
        // Tell jkk_monitor.jsfx to raise FFT update frequency when running >30 FPS.
        double interval_ms = 20.0;
        if (target_fps_ >= 90) interval_ms = 8.0;
        else if (target_fps_ >= 45) interval_ms = 12.0;
        host_.WriteGmem(390004, interval_ms);
    }

    void PollExtState() {
        perf_lite_ = (host_.GetExtState(kSection, "PerfLite") == "1");
        int new_fps = static_cast<int>(std::lround(ParseExtDouble("TargetFps", 60.0)));
        new_fps = std::clamp(new_fps, 5, 240);
        if (new_fps != target_fps_) {
            target_fps_ = new_fps;
            PublishMonitorRate();
        }
        std::string sym = host_.GetExtState(kSection, "SymbioteStyle");
        if (sym == "original" || sym == "living_fluid") symbiote_style_ = sym;
        layout_mode_ = (host_.GetExtState(kSection, "VerticalLayout") == "1") ? 1 : 0;

        lufs_reset_threshold_enabled_ = (host_.GetExtState(kSection, "LufsResetThresholdEnabled") == "1");
        lufs_reset_threshold_value_ = ParseExtDouble("LufsResetThresholdValue", -60.0);
        lufs_reset_not_playing_ = (host_.GetExtState(kSection, "LufsResetNotPlaying") == "1");
        lufs_reset_cursor_moved_ = (host_.GetExtState(kSection, "LufsResetCursorMoved") == "1");
        lufs_reset_no_item_ = (host_.GetExtState(kSection, "LufsResetNoItemAtCursor") == "1");
    }

    void LoadInitialSettings() {
        PollExtState();

        for (int i = 1000; i <= 1100; ++i) {
            std::string key = "MEM_" + std::to_string(i);
            if (host_.HasExtState(kSection, key.c_str())) {
                host_.WriteGmem(i, ParseExtDouble(key.c_str(), 0.0));
            }
        }
        if (host_.ReadGmem(1003) == 0.0) {
            InitDefaultColors();
        }

        if (host_.HasExtState(kSection, "ModuleOrder")) {
            std::string s = host_.GetExtState(kSection, "ModuleOrder");
            std::stringstream ss(s);
            std::string tok;
            int idx = 0;
            while (std::getline(ss, tok, ',') && idx < 6) {
                int n = std::atoi(tok.c_str());
                if (n >= 1 && n <= 6) {
                    ui_order_[idx] = n;
                    host_.WriteGmem(1101 + idx, n);
                    ++idx;
                }
            }
        } else {
            for (int i = 0; i < 6; ++i) host_.WriteGmem(1101 + i, ui_order_[i]);
        }

        if (host_.HasExtState(kSection, "ModuleActive")) {
            std::string s = host_.GetExtState(kSection, "ModuleActive");
            std::stringstream ss(s);
            std::string tok;
            int idx = 1;
            while (std::getline(ss, tok, ',') && idx <= 6) {
                host_.WriteGmem(1150 + idx, (tok == "1") ? 1.0 : 0.0);
                ++idx;
            }
        } else {
            for (int i = 1; i <= 6; ++i) host_.WriteGmem(1150 + i, 1.0);
        }

        if (host_.HasExtState(kSection, "ModuleRatios")) {
            std::string s = host_.GetExtState(kSection, "ModuleRatios");
            std::stringstream ss(s);
            std::string tok;
            int idx = 0;
            while (std::getline(ss, tok, ',') && idx < 6) {
                double n = std::atof(tok.c_str());
                if (n > 0.001) {
                    module_ratios_[idx] = n;
                    host_.WriteGmem(1201 + idx, n);
                }
                ++idx;
            }
        } else {
            for (int i = 0; i < 6; ++i) host_.WriteGmem(1201 + i, module_ratios_[i]);
        }

        double fs = ParseExtDouble("FontScale", 0.0);
        if (fs > 0.0) host_.WriteGmem(1300, fs);
        double ls = ParseExtDouble("LufsValScale", 0.0);
        if (ls > 0.0) host_.WriteGmem(1301, ls);

        static constexpr int kGainSlots[5] = {2, 6, 7, 8, 9};
        for (int mem : kGainSlots) {
            std::string key = "Gain_" + std::to_string(mem);
            host_.WriteGmem(mem, ParseExtDouble(key.c_str(), 0.5));
        }
        host_.WriteGmem(4, ParseExtDouble("Attack", 1.0));
        host_.WriteGmem(5, ParseExtDouble("Release", 1.0));
    }

    void InitDefaultColors() {
        auto w4 = [&](int base, double r, double g, double b, double a) {
            host_.WriteGmem(base + 0, r);
            host_.WriteGmem(base + 1, g);
            host_.WriteGmem(base + 2, b);
            host_.WriteGmem(base + 3, a);
        };
        w4(1000, 30.0 / 255.0, 30.0 / 255.0, 30.0 / 255.0, 1.0);
        w4(1010, 200.0 / 255.0, 200.0 / 255.0, 200.0 / 255.0, 0.3);
        w4(1020, 180.0 / 255.0, 180.0 / 255.0, 180.0 / 255.0, 1.0);
        w4(1030, 6.0 / 255.0, 143.0 / 255.0, 195.0 / 255.0, 0.1);
        w4(1040, 6.0 / 255.0, 143.0 / 255.0, 195.0 / 255.0, 0.8);
        w4(1050, 227.0 / 255.0, 219.0 / 255.0, 142.0 / 255.0, 1.0);
        w4(1060, 180.0 / 255.0, 180.0 / 255.0, 180.0 / 255.0, 1.0);
    }

    void UpdateSettingsFromGmem() {
        double att = host_.ReadGmem(4);
        double rel = host_.ReadGmem(5);
        signal_attack_ = (att > 0.0) ? att : 1.0;
        signal_release_ = (rel > 0.0) ? rel : 1.0;

        double lufs_sc = host_.ReadGmem(1301);
        lufs_val_scale_ = (lufs_sc > 0.0) ? lufs_sc : 1.0;
        double fsc = host_.ReadGmem(1300);
        font_scale_ = (fsc > 0.0) ? fsc : 1.0;

        for (int i = 0; i < 6; ++i) {
            double rv = host_.ReadGmem(1201 + i);
            if (rv > 0.001) module_ratios_[i] = rv;
            int ov = static_cast<int>(host_.ReadGmem(1101 + i));
            if (ov >= 1 && ov <= 6) ui_order_[i] = ov;
        }

        if (host_.ReadGmem(1003) == 0.0) return;

        auto r4 = [&](int base) -> Color {
            return Color{
                static_cast<float>(host_.ReadGmem(base + 0)),
                static_cast<float>(host_.ReadGmem(base + 1)),
                static_cast<float>(host_.ReadGmem(base + 2)),
                static_cast<float>(host_.ReadGmem(base + 3))
            };
        };
        Color new_bg = r4(1000);
        if (new_bg.r != bg_col_.r || new_bg.g != bg_col_.g || new_bg.b != bg_col_.b) {
            specg_w_ = 0; // force spectrogram background clear on theme change
        }
        bg_col_ = new_bg;
        line_col_ = r4(1010);
        text_col_ = r4(1020);
        c1_col_ = r4(1030);
        c2_col_ = r4(1040);
        c3_col_ = r4(1050);
        peak_col_ = r4(1060);
    }

    void CheckLufsAutoReset() {
        lufs_force_inf_ = ext_lufs_force_inf_;
        if (lufs_reset_threshold_enabled_) {
            double mom_val = host_.ReadGmem(20);
            bool below = (mom_val <= lufs_reset_threshold_value_);
            if (below && !lufs_was_below_threshold_) host_.WriteGmem(30, 1.0);
            lufs_was_below_threshold_ = below;
        }
        if (lufs_reset_not_playing_ && (host_.GetPlayState() & 1) == 0) {
            lufs_force_inf_ = true;
            host_.WriteGmem(30, 1.0);
        }
        if (lufs_reset_cursor_moved_) {
            double cur = host_.GetCursorPosition();
            if (cur != last_lufs_cursor_pos_) host_.WriteGmem(30, 1.0);
            last_lufs_cursor_pos_ = cur;
        }
    }

    std::vector<ModuleRect> ComputeLayout(float width, float height) const {
        double total_ratio = 0.0;
        int active_count = 0;
        for (int i = 0; i < 6; ++i) {
            int mod_id = ui_order_[i];
            if (host_.ReadGmem(1150 + mod_id) == 1.0) {
                total_ratio += module_ratios_[mod_id - 1];
                ++active_count;
            }
        }
        if (total_ratio <= 0.0) total_ratio = 1.0;

        std::vector<ModuleRect> rects;
        rects.reserve(active_count);
        bool vert = (layout_mode_ == 1);
        float cur = 0.0f;
        int drawn = 0;
        for (int i = 0; i < 6; ++i) {
            int mod_id = ui_order_[i];
            if (host_.ReadGmem(1150 + mod_id) != 1.0) continue;
            ++drawn;
            double ratio = module_ratios_[mod_id - 1] / total_ratio;
            ModuleRect r;
            r.order_pos = i;
            r.mod_id = mod_id;
            if (vert) {
                r.x = 0.0f;
                r.y = cur;
                r.w = width;
                r.h = (drawn == active_count) ? (height - cur) : std::floor(height * static_cast<float>(ratio));
                cur += r.h;
            } else {
                r.x = cur;
                r.y = 0.0f;
                r.h = height;
                r.w = (drawn == active_count) ? (width - cur) : std::floor(width * static_cast<float>(ratio));
                cur += r.w;
            }
            rects.push_back(r);
        }
        return rects;
    }

    Color EvalGradient(float t, bool use_alpha) const {
        constexpr float kMid = 0.5f;
        constexpr float kSteep = 1.2f;
        t = Clamp01(t);
        if (t < kMid) {
            float curve = std::pow(t / kMid, kSteep);
            return Color{
                c1_col_.r + (c2_col_.r - c1_col_.r) * curve,
                c1_col_.g + (c2_col_.g - c1_col_.g) * curve,
                c1_col_.b + (c2_col_.b - c1_col_.b) * curve,
                use_alpha ? (c1_col_.a + (c2_col_.a - c1_col_.a) * curve) : 1.0f
            };
        }
        float curve = std::pow((t - kMid) / (1.0f - kMid), kSteep);
        return Color{
            c2_col_.r + (c3_col_.r - c2_col_.r) * curve,
            c2_col_.g + (c3_col_.g - c2_col_.g) * curve,
            c2_col_.b + (c3_col_.b - c2_col_.b) * curve,
            use_alpha ? (c2_col_.a + (c3_col_.a - c2_col_.a) * curve) : 1.0f
        };
    }

    // ---- Module 1: LUFS --------------------------------------------------
    void DrawLufs(IPainter& painter, float x, float y, float w, float h, const InputState& input, bool ui_drag) {
        double mom_val = host_.ReadGmem(20);
        double short_val = host_.ReadGmem(21);
        double mom_peak = host_.ReadGmem(22);
        double short_peak = host_.ReadGmem(23);
        if (lufs_force_inf_) mom_val = short_val = mom_peak = short_peak = -144.0;

        float base_label_size = static_cast<float>(11.0 * font_scale_);
        float base_val_size = static_cast<float>(24.0 * lufs_val_scale_);
        float base_peak_size = static_cast<float>(13.0 * lufs_val_scale_);

        painter.FillRect(x, y, w, h, bg_col_);

        float unit_w = w * 0.5f;
        float m_cx = x + unit_w * 0.5f;
        float s_cx = x + unit_w * 1.5f;

        auto fmt_val = [](double v, bool zero_as_inf) -> std::string {
            if (v <= -100.0 || (zero_as_inf && v == 0.0)) return "- Inf";
            char b[32];
            std::snprintf(b, sizeof(b), "%.1f", v);
            return b;
        };
        std::string m_str = fmt_val(mom_val, false);
        std::string s_str = fmt_val(short_val, false);
        std::string mp_str = fmt_val(mom_peak, false);
        std::string sp_str = fmt_val(short_peak, true);

        const char* m_label = "MOMENTARY";
        const char* s_label = "SHORT-TERM";
        float lw = 0, lab_h = 0, slw = 0, tmp_h = 0;
        painter.MeasureText(m_label, font_name_.c_str(), base_label_size, false, lw, lab_h);
        painter.MeasureText(s_label, font_name_.c_str(), base_label_size, false, slw, tmp_h);
        float col_text_w = unit_w - 6.0f;
        if (std::max(lw, slw) > col_text_w) {
            m_label = "MOM";
            s_label = "SHORT";
            painter.MeasureText(m_label, font_name_.c_str(), base_label_size, false, lw, lab_h);
            painter.MeasureText(s_label, font_name_.c_str(), base_label_size, false, slw, tmp_h);
        }
        if (std::max(lw, slw) > col_text_w) {
            m_label = "M";
            s_label = "S";
            painter.MeasureText(m_label, font_name_.c_str(), base_label_size, false, lw, lab_h);
            painter.MeasureText(s_label, font_name_.c_str(), base_label_size, false, slw, tmp_h);
        }
        float label_y = y + 6.0f;
        float avail_top = label_y + lab_h + 2.0f;
        if (std::max(lw, slw) <= col_text_w) {
            painter.DrawText(m_label, m_cx - lw * 0.5f, label_y, font_name_.c_str(), base_label_size, false, text_col_);
            painter.DrawText(s_label, s_cx - slw * 0.5f, label_y, font_name_.c_str(), base_label_size, false, text_col_);
        }

        float peak_ratio = base_peak_size / std::max(1.0f, base_val_size);
        float num_w = 0, ref_h = 0, inf_w = 0;
        painter.MeasureText("-100.0", lufs_font_name_.c_str(), 32.0f, true, num_w, ref_h);
        painter.MeasureText("- Inf", lufs_font_name_.c_str(), 32.0f, true, inf_w, tmp_h);
        float rows_h = std::max(1.0f, y + h - 10.0f - avail_top);
        float val_size = std::max(1.0f, std::min({
            rows_h * 0.43f * static_cast<float>(lufs_val_scale_),
            32.0f * rows_h / ((1.0f + peak_ratio) * std::max(1.0f, ref_h)),
            32.0f * col_text_w / std::max({1.0f, num_w, inf_w})
        }));
        val_size = std::max(1.0f, std::floor(val_size + 0.5f));
        float peak_size = std::max(1.0f, std::floor(val_size * peak_ratio + 0.5f));

        float zero_w = 0, peak_h = 0, vh = 0;
        painter.MeasureText("0", lufs_font_name_.c_str(), peak_size, true, zero_w, peak_h);
        float peak_y = y + h - 6.0f - peak_h;
        float avail_h = peak_y - 4.0f - avail_top;
        painter.MeasureText("0", lufs_font_name_.c_str(), val_size, true, zero_w, vh);
        float val_y = avail_top + std::max(0.0f, (avail_h - vh) * 0.5f);

        float mw = 0, sw = 0, mpw = 0, spw = 0;
        painter.MeasureText(m_str.c_str(), lufs_font_name_.c_str(), val_size, true, mw, tmp_h);
        painter.MeasureText(s_str.c_str(), lufs_font_name_.c_str(), val_size, true, sw, tmp_h);
        painter.DrawText(m_str.c_str(), m_cx - mw * 0.5f, val_y, lufs_font_name_.c_str(), val_size, true, c2_col_);
        painter.DrawText(s_str.c_str(), s_cx - sw * 0.5f, val_y, lufs_font_name_.c_str(), val_size, true, c2_col_);

        painter.MeasureText(mp_str.c_str(), lufs_font_name_.c_str(), peak_size, true, mpw, tmp_h);
        painter.MeasureText(sp_str.c_str(), lufs_font_name_.c_str(), peak_size, true, spw, tmp_h);
        painter.DrawText(mp_str.c_str(), m_cx - mpw * 0.5f, peak_y, lufs_font_name_.c_str(), peak_size, true, c3_col_);
        painter.DrawText(sp_str.c_str(), s_cx - spw * 0.5f, peak_y, lufs_font_name_.c_str(), peak_size, true, c3_col_);

        painter.DrawLine(x + unit_w, y + 12.0f, x + unit_w, y + h - 12.0f, line_col_);

        if (input.left_down && !ui_drag &&
            input.mouse_x >= x && input.mouse_x <= x + w &&
            input.mouse_y >= y + 24.0f && input.mouse_y <= y + h) {
            host_.WriteGmem(30, 1.0);
            painter.FillRect(x, y, w, h, {1, 1, 1, 0.15f});
        }
    }

    // ---- Module 2: Goniometer -------------------------------------------
    void DrawGonio(IPainter& painter, float x, float y, float w, float h,
                   double gain, double dt, double now, const InputState& input) {
        double srate = host_.ReadGmem(1);
        if (srate <= 0.0) srate = 44100.0;

        double base_trail = 2000.0 * (srate / 44100.0);
        double rel_denom = std::max(0.05, signal_release_ * 0.5);
        int trail_len = std::min(kBufLen - 1, std::max(1, static_cast<int>(std::floor(base_trail / rel_denom))));

        bool is_hover = (input.hovered && input.mouse_x >= x && input.mouse_x <= x + w &&
                         input.mouse_y >= y && input.mouse_y <= y + h);
        if (is_hover) trail_len = std::min(kBufLen - 1, trail_len * 3);

        float cx = x + w * 0.5f;
        float cy = y + h * 0.45f;
        float dim_limit = std::min(w, h);
        float guide_size = dim_limit * 0.37f;
        double dot_size = dim_limit * 0.25 * std::max(0.0, gain);
        double safe_dot_size = std::max(1e-6, dot_size);
        double visual_limit = guide_size / (2.0 * safe_dot_size);
        double inv_visual_limit = (dot_size > 1e-6 && visual_limit > 1e-9) ? (1.0 / visual_limit) : 0.0;

        Color guide_col{line_col_.r, line_col_.g, line_col_.b, Clamp01(line_col_.a * 1.5f)};
        painter.DrawLine(cx - guide_size, cy - guide_size, cx + guide_size, cy + guide_size, guide_col);
        painter.DrawLine(cx + guide_size, cy - guide_size, cx - guide_size, cy + guide_size, guide_col);

        int write_idx = ((static_cast<int>(std::floor(host_.ReadGmem(0))) % kBufLen) + kBufLen) % kBufLen;
        int max_points = perf_lite_ ? 1000 : 2000;
        int base_stride = perf_lite_ ? 4 : 2;
        int gonio_stride = std::max(base_stride, static_cast<int>(std::ceil(static_cast<double>(trail_len) / max_points)));
        double inv_trail_len = 1.0 / std::max(1, trail_len);
        double sum_lr = 0.0, sum_ll = 0.0, sum_rr = 0.0;

        gonio_dots_.clear();
        gonio_dots_.reserve(max_points + 4);
        for (int i = 0; i <= trail_len; i += gonio_stride) {
            int idx = ((write_idx - i - 1) % kBufLen + kBufLen) % kBufLen;
            double l = host_.ReadGmem(10000 + idx);
            double r = host_.ReadGmem(110000 + idx);
            sum_lr += l * r;
            sum_ll += l * l;
            sum_rr += r * r;

            double abs_l = std::fabs(l);
            double abs_r = std::fabs(r);
            double l_scaled = (l >= 0.0 ? 1.0 : -1.0) * std::pow(abs_l, 0.8);
            double r_scaled = (r >= 0.0 ? 1.0 : -1.0) * std::pow(abs_r, 0.8);

            double peak_intensity = std::max(abs_l, abs_r);
            double cl = ClampD(l_scaled, -visual_limit, visual_limit);
            double cr = ClampD(r_scaled, -visual_limit, visual_limit);
            float px = cx + static_cast<float>((cr - cl) * dot_size);
            float py = cy - static_cast<float>((cr + cl) * dot_size);

            if (peak_intensity >= 1.0 && gonio_peaks_.size() < 150) {
                gonio_peaks_.push_back({px, py, now});
            }

            float t = static_cast<float>(std::min(1.0, peak_intensity * inv_visual_limit));
            Color col = EvalGradient(t, false);
            col.a = static_cast<float>(std::max(0.0, 1.0 - (i * inv_trail_len)));
            gonio_dots_.push_back({px, py, col});
        }
        if (!gonio_dots_.empty()) {
            painter.DrawDots(gonio_dots_.data(), static_cast<int>(gonio_dots_.size()));
        }

        for (int i = static_cast<int>(gonio_peaks_.size()) - 1; i >= 0; --i) {
            if (now - gonio_peaks_[i].time > 2.0) {
                gonio_peaks_.erase(gonio_peaks_.begin() + i);
            } else {
                painter.FillRect(gonio_peaks_[i].px - 1.0f, gonio_peaks_[i].py - 1.0f, 2.0f, 2.0f,
                                 {c3_col_.r, c3_col_.g, c3_col_.b, 1.0f});
            }
        }

        double denom = std::sqrt(sum_ll * sum_rr);
        double cur_phase = (denom > 1e-6) ? ClampD(sum_lr / denom, -1.0, 1.0) : 0.0;
        phase_smooth_ += (cur_phase - phase_smooth_) * SmoothAlphaFrom30Hz(0.1, dt);

        float bar_h = 4.0f;
        float bar_w = std::min(w * 0.6f, guide_size * 2.0f);
        float bar_x = x + (w - bar_w) * 0.5f;
        float bar_y = y + h - bar_h - 8.0f;

        painter.StrokeRect(bar_x, bar_y, bar_w, bar_h, line_col_);
        painter.DrawLine(bar_x + bar_w * 0.5f, bar_y - 2.0f, bar_x + bar_w * 0.5f, bar_y + bar_h + 2.0f, line_col_);

        float ind_x = bar_x + (bar_w * 0.5f) + static_cast<float>(phase_smooth_) * (bar_w * 0.5f);
        Color ind_col = (phase_smooth_ >= 0.0) ? Color{c2_col_.r, c2_col_.g, c2_col_.b, 0.8f} : Color{1.0f, 0.0f, 0.0f, 0.8f};
        painter.FillRect(ind_x - 1.0f, bar_y - 2.0f, 3.0f, bar_h + 4.0f, ind_col);

        float small_px = std::max(6.0f, static_cast<float>(10.0 * font_scale_));
        float tw_m = 0, th_m = 0, tw_p = 0, th_p = 0;
        painter.MeasureText("-1", font_name_.c_str(), small_px, false, tw_m, th_m);
        painter.DrawText("-1", bar_x - tw_m - 5.0f, bar_y + bar_h - th_m * 0.5f, font_name_.c_str(), small_px, false, ind_col);
        painter.MeasureText("+1", font_name_.c_str(), small_px, false, tw_p, th_p);
        painter.DrawText("+1", bar_x + bar_w + 5.0f, bar_y + bar_h - th_p * 0.5f, font_name_.c_str(), small_px, false, ind_col);

        painter.DrawText("Gonio", x + 5.0f, y + 5.0f, font_name_.c_str(), TitleFontPx(), false, text_col_);
    }

    // ---- Module 3: Symbiote / Living Fluid ------------------------------
    void DrawSymbiote(IPainter& painter, float x, float y, float w, float h,
                      double gain, double dt, double now) {
        if (std::min(w, h) <= 10.0f) return;

        float fixed_cx = x + w * 0.5f;
        float fixed_cy = y + h * 0.5f;

        int write_idx = ((static_cast<int>(std::floor(host_.ReadGmem(0))) % kBufLen) + kBufLen) % kBufLen;
        int idx = ((write_idx - 1) % kBufLen + kBufLen) % kBufLen;
        double l = host_.ReadGmem(10000 + idx);
        double r = host_.ReadGmem(110000 + idx);
        double target_vol = (std::fabs(l) + std::fabs(r)) * 0.5 * gain;
        double target_width = std::fabs(l - r) * gain;
        s_width_smooth_ += (target_width - s_width_smooth_) * SmoothAlphaFrom30Hz(0.1, dt);

        double bass_sum = 0.0;
        for (int k = 2; k <= 16; ++k) bass_sum += host_.ReadGmem(300000 + k);
        double current_bass = (bass_sum / 16.0) * gain * 0.032;

        if (symbiote_style_ == "living_fluid") {
            living_.Draw(painter, fixed_cx, fixed_cy, std::min(w, h), now,
                         current_bass, signal_attack_, signal_release_, perf_lite_,
                         c1_col_, c2_col_, c3_col_);
            painter.DrawText("Symbiote", x + 5.0f, y + 5.0f, font_name_.c_str(), TitleFontPx(), false, text_col_);
            return;
        }

        // Original layered blob style (dt-normalized for 60/120 FPS)
        double size_attack = 0.3 * signal_attack_;
        double size_release = 0.3 * signal_release_;
        double smoothing = (current_bass > s_bass_smooth_) ? size_attack : size_release;
        s_bass_smooth_ += (current_bass - s_bass_smooth_) * SmoothAlphaFrom30Hz(ClampD(smoothing, 0.0, 0.999), dt);

        double spike_raw = (current_bass > 1.7) ? std::min(0.5, (current_bass - 0.25) * 2.0) : 0.0;
        double spike_sm = (spike_raw > sym_spikiness_) ? (size_attack * 1.5) : size_release;
        sym_spikiness_ += (spike_raw - sym_spikiness_) * SmoothAlphaFrom30Hz(ClampD(spike_sm, 0.0, 0.999), dt);

        sym_time_accum_ += std::min(0.1, dt) * (0.3 + target_vol * 12.0);

        double drift_x = std::sin(now * 0.7) * 10.0 + std::cos(now * 0.7 * 1.3) * 5.0;
        double drift_y = std::cos(now * 0.7 * 0.8) * 10.0 + std::sin(now * 0.7 * 1.7) * 5.0;
        float cx = fixed_cx + static_cast<float>(drift_x);
        float cy = fixed_cy + static_cast<float>(drift_y);

        double sym_base_r = std::min(w, h) * 0.45 * 0.3;
        double max_allowed_r = std::min(w, h) * 0.5 - 5.0;
        double raw_r_dyn = sym_base_r * (1.0 + s_bass_smooth_ * 0.5);
        double stretch = 1.0 + s_width_smooth_ * 2.0;

        int pts_count = perf_lite_ ? 64 : 96;
        int layers_count = perf_lite_ ? 10 : 14;
        sym_dx_.resize(pts_count + 1);
        sym_dy_.resize(pts_count + 1);
        double two_pi_over_n = (2.0 * kPi) / pts_count;

        for (int i = 0; i <= pts_count; ++i) {
            double angle = i * two_pi_over_n;
            double n1 = std::sin(angle * 3.0 + sym_time_accum_ * 5.0);
            double n2 = std::cos(angle * 5.0 - sym_time_accum_ * 1.0);
            double wobble = (n1 + n2) * 0.12;
            double spike = std::sin(angle * 8.0 + sym_time_accum_) * sym_spikiness_ * 0.3;
            double r_final = raw_r_dyn * (1.0 + wobble + spike);
            double dx = std::cos(angle) * r_final * stretch;
            double dy = std::sin(angle) * r_final * stretch;
            double adx = dx + drift_x;
            double ady = dy + drift_y;
            double dist = std::sqrt(adx * adx + ady * ady);
            if (dist > max_allowed_r && dist > 1e-6) {
                double sc = max_allowed_r / dist;
                dx = adx * sc - drift_x;
                dy = ady * sc - drift_y;
            }
            sym_dx_[i] = static_cast<float>(dx);
            sym_dy_[i] = static_cast<float>(dy);
        }

        for (int j = layers_count; j >= 1; --j) {
            float lt = static_cast<float>(j) / layers_count;
            Color col = EvalGradient(lt, true);
            float fx = cx + sym_dx_[0] * lt;
            float fy = cy + sym_dy_[0] * lt;
            float px = fx, py = fy;
            for (int i = 1; i <= pts_count; ++i) {
                float nx = cx + sym_dx_[i] * lt;
                float ny = cy + sym_dy_[i] * lt;
                painter.FillTriangle(cx, cy, px, py, nx, ny, col);
                px = nx; py = ny;
            }
            painter.FillTriangle(cx, cy, px, py, fx, fy, col);
        }

        sym_outline_.resize(pts_count + 1);
        for (int i = 0; i <= pts_count; ++i) {
            sym_outline_[i] = {cx + sym_dx_[i], cy + sym_dy_[i]};
        }
        painter.DrawPolyline(sym_outline_.data(), pts_count + 1, {c3_col_.r, c3_col_.g, c3_col_.b, 1.0f}, 2.0f);
        painter.DrawText("Symbiote", x + 5.0f, y + 5.0f, font_name_.c_str(), TitleFontPx(), false, text_col_);
    }

    // ---- Module 4: Scope ------------------------------------------------
    void DrawScope(IPainter& painter, float x, float y, float w, float h,
                   double zoom, double now, const InputState& input, bool ui_drag) {
        float cy = y + h * 0.5f;
        bool is_hover = (input.hovered && input.mouse_x >= x && input.mouse_x <= x + w &&
                         input.mouse_y >= y && input.mouse_y <= y + h);
        bool is_user_frozen = is_hover && input.left_down && !ui_drag;
        bool is_frozen = is_user_frozen || is_standby_;

        double srate = host_.ReadGmem(1);
        if (srate <= 0.0) srate = 44100.0;
        double scope_speed_scaled = (is_hover ? 0.3 : 0.1) * (srate / 44100.0);
        int sample_count = std::max(1, std::min(kBufLen, static_cast<int>(std::floor(kBufLen * scope_speed_scaled))));
        int columns = std::max(1, static_cast<int>(std::floor(w)));
        int samples_per_col = std::max(1, static_cast<int>(std::ceil(static_cast<double>(sample_count) / columns)));
        int write_idx = ((static_cast<int>(std::floor(host_.ReadGmem(0))) % kBufLen) + kBufLen) % kBufLen;

        bool reset = !scope_init_ || scope_cols_ != columns || scope_step_ != samples_per_col ||
                     scope_srate_ != srate || (now - scope_time_) >= (kBufLen / srate);
        if (reset) {
            scope_init_ = true;
            scope_cols_ = columns;
            scope_step_ = samples_per_col;
            scope_srate_ = srate;
            scope_index_ = write_idx;
            scope_time_ = now;
            scope_abs_ = write_idx - std::min(kBufLen, (columns + 1) * samples_per_col);
            scope_buckets_.assign(columns + 2, ScopeBucket{});
            scope_snapshot_.assign(columns, {0.0, 0.0});
            scope_hold_ = false;
        }

        int64_t delta = ((write_idx - scope_index_) % kBufLen + kBufLen) % kBufLen;
        int64_t end_sample = reset ? static_cast<int64_t>(write_idx) : (scope_abs_ + delta);
        int64_t span = end_sample - scope_abs_;
        int64_t sample_stride = (span > 4096) ? std::max<int64_t>(1, span / 4096) : 1;

        int ring_size = columns + 2;
        for (int64_t s = scope_abs_; s < end_sample; s += sample_stride) {
            int64_t bid = static_cast<int64_t>(std::floor(static_cast<double>(s) / samples_per_col));
            int slot = static_cast<int>(((bid % ring_size) + ring_size) % ring_size);
            int gidx = static_cast<int>(((s % kBufLen) + kBufLen) % kBufLen);
            double val = host_.ReadGmem(10000 + gidx);
            auto& b = scope_buckets_[slot];
            if (b.id != bid) {
                b.id = bid;
                b.min_v = val;
                b.max_v = val;
            } else {
                if (val < b.min_v) b.min_v = val;
                if (val > b.max_v) b.max_v = val;
            }
        }
        scope_abs_ = end_sample;
        scope_index_ = write_idx;
        scope_time_ = now;

        if (!is_frozen || !scope_hold_) {
            int64_t last_bucket = static_cast<int64_t>(std::floor(static_cast<double>(end_sample) / samples_per_col)) - 1;
            for (int m = 0; m < columns; ++m) {
                int64_t id = last_bucket - columns + 1 + m;
                int slot = static_cast<int>(((id % ring_size) + ring_size) % ring_size);
                const auto& b = scope_buckets_[slot];
                if (b.id == id) scope_snapshot_[m] = {b.min_v, b.max_v};
                else scope_snapshot_[m] = {0.0, 0.0};
            }
        }
        scope_hold_ = is_frozen;

        for (int m = 0; m < columns; ++m) {
            double min_v = scope_snapshot_[m].first;
            double max_v = scope_snapshot_[m].second;
            double abs_peak = std::max(std::fabs(max_v), std::fabs(min_v));
            float y_top = std::clamp(cy - static_cast<float>(max_v * zoom * 0.5 * h), y, y + h);
            float y_bot = std::clamp(cy - static_cast<float>(min_v * zoom * 0.5 * h), y, y + h);
            float t = static_cast<float>(std::min(1.0, abs_peak * zoom));
            Color col = EvalGradient(t, true);
            if (std::fabs(y_bot - y_top) < 1.0f) {
                painter.FillRect(x + m, y_top, 1.0f, 1.0f, col);
            } else {
                painter.DrawLine(x + m + 0.5f, y_top, x + m + 0.5f, y_bot, col);
            }
        }

        painter.DrawText("Scope", x + 5.0f, y + 5.0f, font_name_.c_str(), TitleFontPx(), false, text_col_);
        if (is_user_frozen) DrawFreezeBadge(painter, x, y, w);
    }

    // ---- Module 5: Spectrum ---------------------------------------------
    void DrawSpectrum(IPainter& painter, float x, float y, float w, float h,
                      double ceil_db, double floor_db, double dt, double now,
                      const InputState& input, bool ui_drag, float total_w) {
        bool is_hover = (input.hovered && input.mouse_x >= x && input.mouse_x <= x + w &&
                         input.mouse_y >= y && input.mouse_y <= y + h);
        bool is_user_frozen = is_hover && input.left_down && !ui_drag;
        bool is_frozen = is_user_frozen || is_standby_;

        double dt_scale30 = dt * 30.0;
        double area_decay = ((is_hover && !is_frozen) ? 1.0 : 2.0) * signal_release_ * dt_scale30;
        double peak_decay = 1.0 * signal_release_ * dt_scale30;
        double attack_coef = SmoothAlphaFrom30Hz(std::min(0.999, 0.8 * signal_attack_), dt);

        double range = ceil_db - floor_db;
        if (std::fabs(range) < 1e-6) range = 1.0;
        double inv_range = 1.0 / range;
        double srate = host_.ReadGmem(1);
        if (srate <= 0.0) srate = 48000.0;
        double max_k = std::min(static_cast<double>(kFftBins - 1), 48000.0 * kFftSize / srate);
        double k_max_log = std::log(std::max(2.0, max_k));

        int columns = std::max(1, static_cast<int>(std::ceil(w)));
        if (columns != spec_columns_ || srate != spec_srate_) {
            spec_columns_ = columns;
            spec_srate_ = srate;
            spec_smooth_vals_.assign(columns, floor_db - 10.0);
            spec_peaks_.assign(columns, -144.0);
            spec_peak_times_.assign(columns, 0.0);
            spec_k1_.resize(columns);
            spec_k2_.resize(columns);
            spec_kfrac_.resize(columns);
            for (int px = 0; px < columns; ++px) {
                double k = std::exp(((px + 0.5) / columns) * k_max_log);
                int ki = static_cast<int>(std::floor(k));
                spec_k1_[px] = 300000 + std::clamp(ki, 0, kFftBins - 1);
                spec_k2_[px] = 300000 + std::clamp(ki + 1, 0, kFftBins - 1);
                spec_kfrac_[px] = k - ki;
            }
        }

        spec_peak_line_.resize(columns);
        int last_k1 = -1, last_k2 = -1;
        double last_m1 = 0.0, last_m2 = 0.0;

        for (int px = 0; px < columns; ++px) {
            int k1 = spec_k1_[px];
            int k2 = spec_k2_[px];
            double m1 = (k1 == last_k1) ? last_m1 : (k1 == last_k2 ? last_m2 : host_.ReadGmem(k1));
            double m2 = (k2 == last_k2) ? last_m2 : (k2 == k1 ? m1 : host_.ReadGmem(k2));
            last_k1 = k1; last_m1 = m1; last_k2 = k2; last_m2 = m2;
            double mag = m1 + (m2 - m1) * spec_kfrac_[px];

            double pure_db = std::log(mag + 1e-7) * kLog10_20;
            double raw_db = (pure_db < -120.0) ? (floor_db - 10.0) : pure_db;

            double smooth_db = spec_smooth_vals_[px];
            if (!is_frozen) {
                if (raw_db >= smooth_db) smooth_db += (raw_db - smooth_db) * attack_coef;
                else smooth_db -= area_decay;
                spec_smooth_vals_[px] = smooth_db;
            }

            double cur_peak = spec_peaks_[px];
            if (!is_frozen) {
                if (raw_db >= cur_peak) {
                    spec_peaks_[px] = raw_db;
                    spec_peak_times_[px] = now;
                } else if ((now - spec_peak_times_[px]) > 0.5) {
                    spec_peaks_[px] = cur_peak - peak_decay;
                }
            }
            double peak_db = spec_peaks_[px];

            float t_raw = Clamp01(static_cast<float>((smooth_db - floor_db) * inv_range));
            float t = std::pow(t_raw, 1.5f);
            float dy = y + h - (t * h);

            float pt_raw = Clamp01(static_cast<float>((peak_db - floor_db) * inv_range));
            float pt = std::pow(pt_raw, 1.5f);
            float pdy = y + h - (pt * h);

            float dx = x + static_cast<float>(px);
            Color sc = EvalGradient(t, true);
            float inv_a = 1.0f - sc.a;
            Color solid{
                sc.r * sc.a + bg_col_.r * inv_a,
                sc.g * sc.a + bg_col_.g * inv_a,
                sc.b * sc.a + bg_col_.b * inv_a,
                1.0f
            };
            float col_w = std::min(1.0f, x + w - dx);
            if (y + h - dy > 0.0f && col_w > 0.0f) {
                painter.FillRect(dx, dy, col_w, y + h - dy, solid);
            }
            spec_peak_line_[px] = {dx + 0.5f, pdy};
        }

        if (columns >= 2) {
            // Skip peak segments resting on the bottom floor (y + h) so silence
            // does not leave a stray white baseline along the bottom edge.
            const float floor_y = y + h - 0.5f;
            int seg_start = -1;
            for (int px = 0; px <= columns; ++px) {
                bool active = (px < columns) && (spec_peak_line_[px].y < floor_y);
                if (active) {
                    if (seg_start < 0) seg_start = px;
                } else if (seg_start >= 0) {
                    int seg_len = px - seg_start;
                    if (seg_len >= 2) {
                        painter.DrawPolyline(spec_peak_line_.data() + seg_start, seg_len, peak_col_, 1.0f);
                    } else if (seg_len == 1) {
                        const Vec2& pt_v = spec_peak_line_[seg_start];
                        painter.FillRect(pt_v.x - 0.5f, pt_v.y - 0.5f, 1.0f, 1.0f, peak_col_);
                    }
                    seg_start = -1;
                }
            }
        }

        // Frequency grid lines
        static constexpr double kFreqs[3] = {100.0, 1000.0, 10000.0};
        static constexpr const char* kLabels[3] = {"100", "1k", "10k"};
        float fsz = TitleFontPx();
        for (int i = 0; i < 3; ++i) {
            double k = kFreqs[i] * kFftSize / srate;
            if (k > 0.0) {
                double xn = std::log(k) / k_max_log;
                if (xn > 0.0 && xn < 1.0) {
                    float gx = x + static_cast<float>(xn * w);
                    painter.DrawLine(gx, y, gx, y + h, line_col_);
                    painter.DrawText(kLabels[i], gx + 2.0f, y + h - 22.0f, font_name_.c_str(), fsz, false, line_col_);
                }
            }
        }

        // Hover crosshair + Hz/Note tooltip
        if (is_hover) {
            double xn = (input.mouse_x - x) / std::max(1.0f, w);
            double kv = std::exp(xn * k_max_log);
            double hz = kv * srate / kFftSize;
            char info[64];
            std::snprintf(info, sizeof(info), "%.0f Hz (%s)", hz, FreqToNote(hz).c_str());
            DrawTooltip(painter, info, input.mouse_x, input.mouse_y, total_w, {1, 1, 1, 1});
            painter.DrawLine(input.mouse_x, y, input.mouse_x, y + h, {line_col_.r, line_col_.g, line_col_.b, 0.3f});
        }

        painter.DrawText("Spectrum", x + 5.0f, y + 5.0f, font_name_.c_str(), fsz, false, text_col_);
        if (is_user_frozen) DrawFreezeBadge(painter, x, y, w);
    }

    // ---- Module 6: Spectrogram (Waterfall) ------------------------------
    void EnsureSpectrogramLut() {
        auto same = [](const Color& a, const Color& b) {
            return a.r == b.r && a.g == b.g && a.b == b.b && a.a == b.a;
        };
        if (specg_lut_valid_ && same(specg_bg_, bg_col_) && same(specg_c1_, c1_col_) &&
            same(specg_c2_, c2_col_) && same(specg_c3_, c3_col_)) {
            return;
        }
        specg_bg_ = bg_col_; specg_c1_ = c1_col_; specg_c2_ = c2_col_; specg_c3_ = c3_col_;
        specg_lut_valid_ = true;
        specg_bg_u32_ = PackOpaqueBGRA(bg_col_.r, bg_col_.g, bg_col_.b);
        float w_c2_a = c2_col_.a * 0.7f;
        for (int i = 0; i < 256; ++i) {
            float intensity = i / 255.0f;
            float cr, cg, cb, ca;
            if (intensity < 0.5f) {
                float tc = intensity * 2.0f;
                cr = c1_col_.r + (c2_col_.r - c1_col_.r) * tc;
                cg = c1_col_.g + (c2_col_.g - c1_col_.g) * tc;
                cb = c1_col_.b + (c2_col_.b - c1_col_.b) * tc;
                ca = c1_col_.a + (w_c2_a - c1_col_.a) * tc;
            } else {
                float tc = (intensity - 0.5f) * 2.0f;
                cr = c2_col_.r + (c3_col_.r - c2_col_.r) * tc;
                cg = c2_col_.g + (c3_col_.g - c2_col_.g) * tc;
                cb = c2_col_.b + (c3_col_.b - c2_col_.b) * tc;
                ca = w_c2_a + (c3_col_.a - w_c2_a) * tc;
            }
            ca = Clamp01(ca);
            float inv_a = 1.0f - ca;
            specg_lut_[i] = PackOpaqueBGRA(cr * ca + bg_col_.r * inv_a,
                                           cg * ca + bg_col_.g * inv_a,
                                           cb * ca + bg_col_.b * inv_a);
        }
    }

    void DrawSpectrogram(IPainter& painter, float x, float y, float w, float h,
                         double gain, double dt, const InputState& input,
                         bool ui_drag, float total_w) {
        bool is_hover = (input.hovered && input.mouse_x >= x && input.mouse_x <= x + w &&
                         input.mouse_y >= y && input.mouse_y <= y + h);
        bool is_user_frozen = is_hover && input.left_down && !ui_drag;
        bool is_frozen = is_user_frozen || is_standby_;

        EnsureSpectrogramLut();

        int res_w = std::max(1, static_cast<int>(std::floor(w)));
        int res_h = std::max(1, static_cast<int>(std::floor(h)));
        bool full_upload = false;
        if (res_w != specg_w_ || res_h != specg_h_) {
            specg_w_ = res_w;
            specg_h_ = res_h;
            specg_pixels_.assign(res_w * res_h, specg_bg_u32_);
            specg_last_col_.clear();
            specg_cursor_ = 0;
            specg_scroll_accum_ = 0.0;
            full_upload = true;
        }

        double srate = host_.ReadGmem(1);
        if (srate <= 0.0) srate = 48000.0;
        constexpr double kScaleExp = 3.0;
        constexpr double kMinHz = 50.0;
        double min_bin = kMinHz * kFftSize / srate;
        double num_bins = kFftSize * 0.5;
        double bin_range = num_bins - min_bin;

        if (specg_bin_h_ != res_h || specg_bin_sr_ != srate) {
            specg_bin_h_ = res_h;
            specg_bin_sr_ = srate;
            specg_i1_.resize(res_h);
            specg_i2_.resize(res_h);
            specg_t_.resize(res_h);
            specg_raw_col_.resize(res_h);
            specg_db_col_.resize(res_h);
            for (int yp = 0; yp < res_h; ++yp) {
                double ny = static_cast<double>(res_h - 1 - yp) / res_h;
                double idx_f = min_bin + bin_range * std::pow(ny, kScaleExp);
                int i1 = static_cast<int>(std::floor(idx_f));
                specg_i1_[yp] = 300000 + std::clamp(i1, 0, kFftBins - 1);
                specg_i2_[yp] = 300000 + std::clamp(i1 + 1, 0, kFftBins - 1);
                specg_t_[yp] = idx_f - i1;
            }
        }

        // Time-consistent scroll speed: 180 px/s normal (6 px @ 30 Hz), 45 px/s on hover.
        int advance = 0;
        if (!is_frozen) {
            double px_per_sec = is_hover ? 45.0 : 180.0;
            specg_scroll_accum_ += px_per_sec * dt;
            advance = std::min(res_w, static_cast<int>(std::floor(specg_scroll_accum_)));
            specg_scroll_accum_ -= advance;
        }

        int dirty0 = -1, dirty1 = -1;
        if (!is_frozen && advance > 0) {
            for (int yp = 0; yp < res_h; ++yp) {
                double p1 = host_.ReadGmem(specg_i1_[yp]);
                double p2 = host_.ReadGmem(specg_i2_[yp]);
                double raw = p1 + (p2 - p1) * specg_t_[yp];
                specg_raw_col_[yp] = (raw < 1e-10) ? 1e-10 : raw;
            }
            for (int row = 0; row < res_h; ++row) {
                double a = specg_raw_col_[row > 0 ? row - 1 : 0];
                double b = specg_raw_col_[row];
                double c = specg_raw_col_[row < res_h - 1 ? row + 1 : res_h - 1];
                specg_db_col_[row] = std::log((a + 2.0 * b + c) * 0.25) * kLog10_20;
            }
            if (static_cast<int>(specg_last_col_.size()) != res_h) {
                specg_last_col_ = specg_db_col_;
            }

            double thresh_db = -20.0;
            double thresh_low = thresh_db - 6.0;
            double gain_boost = (gain * 0.5) * 60.0;
            double inv_6 = 1.0 / 6.0;
            double inv_60 = 1.0 / 60.0;

            bool wrapped = false;
            for (int s = 0; s < advance; ++s) {
                int col_x = (specg_cursor_ + s) % res_w;
                if (s == 0) { dirty0 = dirty1 = col_x; }
                else {
                    if (col_x < dirty0) wrapped = true;
                    dirty0 = std::min(dirty0, col_x);
                    dirty1 = std::max(dirty1, col_x);
                }
                double ht = static_cast<double>(s + 1) / advance;
                ht = ht * ht * (3.0 - 2.0 * ht);
                double inv_ht = 1.0 - ht;
                for (int yp = 0; yp < res_h; ++yp) {
                    double interp_db = specg_last_col_[yp] * inv_ht + specg_db_col_[yp] * ht;
                    uint32_t px_val = specg_bg_u32_;
                    if (interp_db > thresh_low) {
                        double fade = std::min(1.0, (interp_db - thresh_low) * inv_6);
                        fade = fade * fade * (3.0 - 2.0 * fade);
                        double eff_db = (interp_db > thresh_db ? (interp_db - thresh_db) : 0.0) + gain_boost;
                        double intensity = fade * eff_db * inv_60;
                        if (intensity > 0.0) {
                            if (intensity > 1.0) intensity = 1.0;
                            px_val = specg_lut_[static_cast<int>(std::floor(intensity * 255.0 + 0.5))];
                        }
                    }
                    specg_pixels_[yp * res_w + col_x] = px_val;
                }
            }
            if (wrapped) { dirty0 = 0; dirty1 = res_w - 1; }
            specg_last_col_ = specg_db_col_;
            specg_cursor_ = (specg_cursor_ + advance) % res_w;
        }

        if (full_upload) {
            painter.UploadBitmap(kBitmapSpectrogram, res_w, res_h, specg_pixels_.data(), -1, -1);
        } else if (dirty0 >= 0) {
            painter.UploadBitmap(kBitmapSpectrogram, res_w, res_h, specg_pixels_.data(), dirty0, dirty1);
        }

        float block_w = w / res_w;
        float split_x = specg_cursor_ * block_w;
        if (w - split_x > 0.0f) {
            painter.BlitBitmap(kBitmapSpectrogram, static_cast<float>(specg_cursor_), 0.0f,
                               static_cast<float>(res_w - specg_cursor_), static_cast<float>(res_h),
                               x, y, w - split_x, h);
        }
        if (split_x > 0.0f) {
            painter.BlitBitmap(kBitmapSpectrogram, 0.0f, 0.0f,
                               static_cast<float>(specg_cursor_), static_cast<float>(res_h),
                               x + w - split_x, y, split_x, h);
        }

        float fsz = TitleFontPx();
        auto draw_freq_line = [&](double hz_val, const char* label) {
            double tb = hz_val * kFftSize / srate;
            if (tb < min_bin) return;
            double ny = std::pow((tb - min_bin) / bin_range, 1.0 / kScaleExp);
            float ly = y + static_cast<float>((1.0 - ny) * h);
            painter.DrawLine(x, ly, x + w, ly, {line_col_.r, line_col_.g, line_col_.b, line_col_.a * 0.5f});
            painter.DrawText(label, x + 5.0f, ly - 12.0f, font_name_.c_str(), fsz, false,
                             {text_col_.r, text_col_.g, text_col_.b, text_col_.a / 3.0f});
        };
        draw_freq_line(10000.0, "10k");
        draw_freq_line(1000.0, "1k");
        draw_freq_line(100.0, "100");

        if (is_hover) {
            double ny = 1.0 - ((input.mouse_y - y) / std::max(1.0f, h));
            double idx_f = min_bin + bin_range * std::pow(ClampD(ny, 0.0, 1.0), kScaleExp);
            double hz = idx_f * srate / kFftSize;
            char info[64];
            std::snprintf(info, sizeof(info), "%.0f Hz (%s)", hz, FreqToNote(hz).c_str());
            DrawTooltip(painter, info, input.mouse_x, input.mouse_y, total_w, text_col_);
            painter.DrawLine(x, input.mouse_y, x + w, input.mouse_y, {line_col_.r, line_col_.g, line_col_.b, 0.3f});
        }

        painter.DrawText("Spectrogram", x + 5.0f, y + 5.0f, font_name_.c_str(), fsz, false, text_col_);
        if (is_user_frozen) DrawFreezeBadge(painter, x, y, w);
    }

    void DrawTooltip(IPainter& painter, const char* text, float mx, float my, float total_w, const Color& fg) {
        float fsz = TitleFontPx();
        float tw = 0, th = 0;
        painter.MeasureText(text, font_name_.c_str(), fsz, false, tw, th);
        float tx = mx + 10.0f;
        float ty = my - 20.0f;
        if (tx + tw > total_w) tx = mx - tw - 10.0f;
        if (ty < 0.0f) ty = my + 20.0f;
        painter.FillRect(tx - 4.0f, ty - 2.0f, tw + 8.0f, th + 4.0f, {bg_col_.r, bg_col_.g, bg_col_.b, 0.9f});
        painter.StrokeRect(tx - 4.0f, ty - 2.0f, tw + 8.0f, th + 4.0f, {line_col_.r, line_col_.g, line_col_.b, 0.5f});
        painter.DrawText(text, tx, ty, font_name_.c_str(), fsz, false, fg);
    }

    void DrawFreezeBadge(IPainter& painter, float x, float y, float w) {
        float fsz = TitleFontPx();
        float fw = 0, fh = 0;
        painter.MeasureText("FREEZE", font_name_.c_str(), fsz, false, fw, fh);
        painter.DrawText("FREEZE", x + w - fw - 5.0f, y + 5.0f, font_name_.c_str(), fsz, false,
                         {227.0f / 255.0f, 219.0f / 255.0f, 142.0f / 255.0f, 1.0f});
    }

    IHost& host_;
    LivingFluidSolver living_;

    // Settings & theme
    int target_fps_ = 60;
    int layout_mode_ = 0;
    bool perf_lite_ = false;
    std::string symbiote_style_ = "living_fluid";
    std::string font_name_ = "Arial";
    std::string lufs_font_name_ = "Arial";
    double font_scale_ = 1.0;
    double lufs_val_scale_ = 1.0;
    double signal_attack_ = 1.0;
    double signal_release_ = 1.0;

    std::array<int, 6> ui_order_{1, 2, 3, 4, 6, 5};
    std::array<double, 6> module_ratios_{0.10, 0.12, 0.12, 0.12, 0.39, 0.15};

    Color bg_col_{30.f/255.f, 30.f/255.f, 30.f/255.f, 1.0f};
    Color line_col_{200.f/255.f, 200.f/255.f, 200.f/255.f, 0.3f};
    Color text_col_{180.f/255.f, 180.f/255.f, 180.f/255.f, 1.0f};
    Color c1_col_{6.f/255.f, 143.f/255.f, 195.f/255.f, 0.1f};
    Color c2_col_{6.f/255.f, 143.f/255.f, 195.f/255.f, 0.8f};
    Color c3_col_{227.f/255.f, 219.f/255.f, 142.f/255.f, 1.0f};
    Color peak_col_{180.f/255.f, 180.f/255.f, 180.f/255.f, 1.0f};

    // LUFS auto-reset
    bool lufs_reset_threshold_enabled_ = false;
    double lufs_reset_threshold_value_ = -60.0;
    bool lufs_reset_not_playing_ = false;
    bool lufs_reset_cursor_moved_ = false;
    bool lufs_reset_no_item_ = false;
    bool lufs_was_below_threshold_ = false;
    bool lufs_force_inf_ = false;
    bool ext_lufs_force_inf_ = false;
    double last_lufs_cursor_pos_ = 0.0;

    // Timing & standby
    double last_signal_time_ = 0.0;
    double last_frame_time_ = 0.0;
    double last_ext_poll_ = 0.0;
    double measured_fps_ = 0.0;
    double last_frame_ms_ = 0.0;
    bool is_standby_ = false;
    bool dirty_ = true;
    int standby_frames_ = 0;
    int standby_sig_ = 0;

    // Drag state
    DragMode drag_mode_ = DragMode::None;
    int drag_resize_k_ = -1;
    int drag_src_k_ = -1;
    float drag_start_x_ = 0.0f;
    float drag_start_y_ = 0.0f;
    bool mouse_was_down_ = false;

    // Gonio state
    std::vector<PixelDot> gonio_dots_;
    std::vector<GonioPeak> gonio_peaks_;
    double phase_smooth_ = 0.0;

    // Symbiote state
    double s_width_smooth_ = 0.0;
    double s_bass_smooth_ = 0.0;
    double sym_spikiness_ = 0.0;
    double sym_time_accum_ = 0.0;
    std::vector<float> sym_dx_, sym_dy_;
    std::vector<Vec2> sym_outline_;

    // Scope state
    bool scope_init_ = false;
    int scope_cols_ = 0;
    int scope_step_ = 0;
    double scope_srate_ = 0.0;
    int64_t scope_abs_ = 0;
    int scope_index_ = 0;
    double scope_time_ = 0.0;
    bool scope_hold_ = false;
    std::vector<ScopeBucket> scope_buckets_;
    std::vector<std::pair<double, double>> scope_snapshot_;

    // Spectrum state
    int spec_columns_ = 0;
    double spec_srate_ = 0.0;
    std::vector<int> spec_k1_, spec_k2_;
    std::vector<double> spec_kfrac_;
    std::vector<double> spec_smooth_vals_, spec_peaks_, spec_peak_times_;
    std::vector<Vec2> spec_peak_line_;

    // Spectrogram state
    bool specg_lut_valid_ = false;
    Color specg_bg_{}, specg_c1_{}, specg_c2_{}, specg_c3_{};
    uint32_t specg_bg_u32_ = 0xFF1E1E1Eu;
    std::array<uint32_t, 256> specg_lut_{};
    int specg_w_ = 0, specg_h_ = 0;
    int specg_cursor_ = 0;
    double specg_scroll_accum_ = 0.0;
    int specg_bin_h_ = 0;
    double specg_bin_sr_ = 0.0;
    std::vector<int> specg_i1_, specg_i2_;
    std::vector<double> specg_t_, specg_raw_col_, specg_db_col_, specg_last_col_;
    std::vector<uint32_t> specg_pixels_;
};

} // namespace jkk_vis
