#ifdef _WIN32
#ifndef UNICODE
#define UNICODE
#endif
#ifndef _UNICODE
#define _UNICODE
#endif
// =====================================================================
// jkk_vis_win.cpp - Windows x64 Direct2D + DirectWrite + Win32 host
//
// Renders JKK Visualizer at true 60 / 120 FPS using Direct2D hardware
// acceleration and a high-resolution waitable timer pacing thread that
// posts coalesced ticks to REAPER's main UI thread (so all REAPER API
// calls remain 100% main-thread safe while escaping the 30 Hz timer).
// =====================================================================

#include "jkk_vis_host.h"
#include "jkk_vis_core.h"
#include "../../common/jkk_win_window_utils.h"
#include "jkk_vis_audio.h"

#include <windowsx.h>
#include <d2d1.h>
#include <dwrite.h>
#include <mmsystem.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <cwchar>
#include <deque>
#include <memory>
#include <mutex>
#include <sstream>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

#pragma comment(lib, "user32.lib")
#pragma comment(lib, "gdi32.lib")
#pragma comment(lib, "d2d1.lib")
#pragma comment(lib, "dwrite.lib")
#pragma comment(lib, "winmm.lib")

#ifndef CREATE_WAITABLE_TIMER_HIGH_RESOLUTION
#define CREATE_WAITABLE_TIMER_HIGH_RESOLUTION 0x00000002
#endif
#ifndef WM_DPICHANGED
#define WM_DPICHANGED 0x02E0
#endif

namespace jkk_vis {
namespace host {
namespace {

constexpr UINT WM_APP_TICK = WM_APP + 101;
constexpr wchar_t kWndClass[] = L"JKKVisualizerNativeWnd";
constexpr const char* kDockIdent = "JKK_Visualizer_Native";

template <typename T>
void SafeRelease(T*& p) {
    if (p) {
        p->Release();
        p = nullptr;
    }
}

void Utf8ToWideInto(const char* s, std::wstring& out) {
    out.clear();
    if (!s || !*s) return;
    int n = MultiByteToWideChar(CP_UTF8, 0, s, -1, nullptr, 0);
    if (n <= 1) return;
    out.resize(static_cast<size_t>(n - 1));
    MultiByteToWideChar(CP_UTF8, 0, s, -1, &out[0], n);
}

std::wstring Utf8ToWide(const char* s) {
    std::wstring w;
    Utf8ToWideInto(s, w);
    return w;
}

float GetWindowDpiScale(HWND hwnd) {
    using GetDpiForWindowFn = UINT(WINAPI*)(HWND);
    static GetDpiForWindowFn s_get_dpi_fn = []() -> GetDpiForWindowFn {
        HMODULE u32 = GetModuleHandleW(L"user32.dll");
        return u32 ? reinterpret_cast<GetDpiForWindowFn>(GetProcAddress(u32, "GetDpiForWindow")) : nullptr;
    }();
    if (s_get_dpi_fn) {
        UINT dpi = s_get_dpi_fn(hwnd);
        if (dpi >= 72 && dpi <= 480) return static_cast<float>(dpi) / 96.0f;
    }
    HDC hdc = GetDC(hwnd);
    int dpi = hdc ? GetDeviceCaps(hdc, LOGPIXELSX) : 96;
    if (hdc) ReleaseDC(hwnd, hdc);
    return (dpi > 0) ? (static_cast<float>(dpi) / 96.0f) : 1.0f;
}

struct FontKey {
    std::string family;
    int px_tenths = 140;
    bool bold = false;
    bool operator==(const FontKey& o) const {
        return px_tenths == o.px_tenths && bold == o.bold && family == o.family;
    }
};

struct FontKeyHash {
    size_t operator()(const FontKey& k) const {
        size_t h = std::hash<std::string>{}(k.family);
        h ^= static_cast<size_t>(k.px_tenths) * 2654435761u;
        if (k.bold) h ^= 0x9E3779B9u;
        return h;
    }
};

struct TextMetricKey {
    std::string family;
    std::string text;
    int px_tenths = 140;
    bool bold = false;
    bool operator==(const TextMetricKey& o) const {
        return px_tenths == o.px_tenths && bold == o.bold && text == o.text && family == o.family;
    }
};

struct TextMetricKeyHash {
    size_t operator()(const TextMetricKey& k) const {
        size_t h = std::hash<std::string>{}(k.text);
        h ^= std::hash<std::string>{}(k.family) + 0x9E3779B9u + (h << 6) + (h >> 2);
        h ^= static_cast<size_t>(k.px_tenths) * 2654435761u;
        if (k.bold) h ^= 0x85EBCA6Bu;
        return h;
    }
};

struct TextMetricVal { float w = 0.0f; float h = 0.0f; };

// =====================================================================
// Direct2D + DirectWrite IPainter implementation
// =====================================================================
class D2DPainter : public IPainter {
public:
    D2DPainter() = default;
    ~D2DPainter() override { Shutdown(); }

    bool InitFactories() {
        if (!d2d_factory_) {
            HRESULT hr = D2D1CreateFactory(D2D1_FACTORY_TYPE_SINGLE_THREADED, &d2d_factory_);
            if (FAILED(hr)) return false;
        }
        if (!dwrite_factory_) {
            HRESULT hr = DWriteCreateFactory(DWRITE_FACTORY_TYPE_SHARED, __uuidof(IDWriteFactory),
                                             reinterpret_cast<IUnknown**>(&dwrite_factory_));
            if (FAILED(hr)) return false;
        }
        return true;
    }

    void Shutdown() {
        DiscardDeviceResources();
        for (auto& kv : fonts_) SafeRelease(kv.second);
        fonts_.clear();
        text_metrics_.clear();
        SafeRelease(dwrite_factory_);
        SafeRelease(d2d_factory_);
    }

    void DiscardDeviceResources() {
        for (auto& kv : bitmaps_) SafeRelease(kv.second.bmp);
        bitmaps_.clear();
        drawing_ = false;
        brush_color_valid_ = false;
        SafeRelease(brush_);
        SafeRelease(rt_);
    }

    bool EnsureRenderTarget(HWND hwnd, UINT phys_w, UINT phys_h, float dpi_scale) {
        if (!InitFactories()) return false;
        if (phys_w == 0 || phys_h == 0) return false;
        if (!rt_) {
            D2D1_RENDER_TARGET_PROPERTIES rt_props = D2D1::RenderTargetProperties(
                D2D1_RENDER_TARGET_TYPE_DEFAULT,
                D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_PREMULTIPLIED),
                96.0f * dpi_scale, 96.0f * dpi_scale);
            D2D1_HWND_RENDER_TARGET_PROPERTIES hwnd_props = D2D1::HwndRenderTargetProperties(
                hwnd, D2D1::SizeU(phys_w, phys_h), D2D1_PRESENT_OPTIONS_IMMEDIATELY);
            HRESULT hr = d2d_factory_->CreateHwndRenderTarget(rt_props, hwnd_props, &rt_);
            if (FAILED(hr) || !rt_) return false;
            rt_->SetAntialiasMode(D2D1_ANTIALIAS_MODE_PER_PRIMITIVE);
            rt_->SetTextAntialiasMode(D2D1_TEXT_ANTIALIAS_MODE_GRAYSCALE);
            hr = rt_->CreateSolidColorBrush(D2D1::ColorF(1.0f, 1.0f, 1.0f, 1.0f), &brush_);
            if (FAILED(hr) || !brush_) {
                DiscardDeviceResources();
                return false;
            }
            cur_w_ = phys_w;
            cur_h_ = phys_h;
            cur_dpi_ = dpi_scale;
        } else {
            if (phys_w != cur_w_ || phys_h != cur_h_) {
                rt_->Resize(D2D1::SizeU(phys_w, phys_h));
                cur_w_ = phys_w;
                cur_h_ = phys_h;
            }
            if (std::fabs(dpi_scale - cur_dpi_) > 0.01f) {
                rt_->SetDpi(96.0f * dpi_scale, 96.0f * dpi_scale);
                cur_dpi_ = dpi_scale;
            }
        }
        return true;
    }

    void BeginDraw() {
        drawing_ = false;
        brush_color_valid_ = false;
    }

    bool EndDraw() {
        if (!rt_ || !drawing_) return true;
        drawing_ = false;
        HRESULT hr = rt_->EndDraw();
        if (hr == D2DERR_RECREATE_TARGET) {
            DiscardDeviceResources();
            return false;
        }
        return SUCCEEDED(hr);
    }

    CursorKind DesiredCursor() const { return desired_cursor_; }

    // IPainter implementation
    void FillRect(float x, float y, float w, float h, const Color& c) override {
        if (!rt_ || !brush_ || w <= 0.0f || h <= 0.0f) return;
        EnsureDrawing();
        SetBrushColor(c);
        rt_->FillRectangle(D2D1::RectF(x, y, x + w, y + h), brush_);
    }

    void StrokeRect(float x, float y, float w, float h, const Color& c, float width) override {
        if (!rt_ || !brush_ || w <= 0.0f || h <= 0.0f) return;
        EnsureDrawing();
        SetBrushColor(c);
        rt_->DrawRectangle(D2D1::RectF(x + 0.5f, y + 0.5f, x + w - 0.5f, y + h - 0.5f), brush_, width);
    }

    void DrawLine(float x1, float y1, float x2, float y2, const Color& c, float width) override {
        if (!rt_ || !brush_) return;
        EnsureDrawing();
        SetBrushColor(c);
        rt_->DrawLine(D2D1::Point2F(x1, y1), D2D1::Point2F(x2, y2), brush_, width);
    }

    void DrawPolyline(const Vec2* pts, int count, const Color& c, float width) override {
        if (!rt_ || !brush_ || !pts || count < 2) return;
        EnsureDrawing();
        SetBrushColor(c);
        for (int i = 0; i < count - 1; ++i) {
            rt_->DrawLine(D2D1::Point2F(pts[i].x, pts[i].y),
                          D2D1::Point2F(pts[i + 1].x, pts[i + 1].y),
                          brush_, width);
        }
    }

    void FillTriangle(float x1, float y1, float x2, float y2, float x3, float y3, const Color& c) override {
        if (!rt_ || !brush_ || !d2d_factory_) return;
        EnsureDrawing();
        ID2D1PathGeometry* geo = nullptr;
        if (FAILED(d2d_factory_->CreatePathGeometry(&geo)) || !geo) return;
        ID2D1GeometrySink* sink = nullptr;
        if (SUCCEEDED(geo->Open(&sink)) && sink) {
            sink->BeginFigure(D2D1::Point2F(x1, y1), D2D1_FIGURE_BEGIN_FILLED);
            sink->AddLine(D2D1::Point2F(x2, y2));
            sink->AddLine(D2D1::Point2F(x3, y3));
            sink->EndFigure(D2D1_FIGURE_END_CLOSED);
            sink->Close();
            sink->Release();
            SetBrushColor(c);
            rt_->FillGeometry(geo, brush_);
        }
        geo->Release();
    }

    void DrawDots(const PixelDot* dots, int count) override {
        if (!rt_ || !brush_ || !dots || count <= 0) return;
        EnsureDrawing();
        for (int i = 0; i < count; ++i) {
            const auto& d = dots[i];
            SetBrushColor(d.col);
            rt_->FillRectangle(D2D1::RectF(d.x, d.y, d.x + 1.5f, d.y + 1.5f), brush_);
        }
    }

    void MeasureText(const char* text, const char* family, float px, bool bold, float& out_w, float& out_h) override {
        out_w = 0.0f;
        out_h = px;
        if (!dwrite_factory_ || !text || !*text) return;
        TextMetricKey mkey;
        mkey.family = (family && *family) ? family : "Segoe UI";
        mkey.text = text;
        mkey.px_tenths = std::max(60, static_cast<int>(std::lround(px * 10.0f)));
        mkey.bold = bold;
        auto mit = text_metrics_.find(mkey);
        if (mit != text_metrics_.end()) {
            out_w = mit->second.w;
            out_h = mit->second.h;
            return;
        }
        IDWriteTextFormat* fmt = GetFont(family, px, bold);
        if (!fmt) return;
        std::wstring ws = Utf8ToWide(text);
        IDWriteTextLayout* layout = nullptr;
        HRESULT hr = dwrite_factory_->CreateTextLayout(ws.c_str(), static_cast<UINT32>(ws.size()),
                                                       fmt, 4096.0f, 4096.0f, &layout);
        if (SUCCEEDED(hr) && layout) {
            DWRITE_TEXT_METRICS m{};
            if (SUCCEEDED(layout->GetMetrics(&m))) {
                out_w = m.widthIncludingTrailingWhitespace;
                out_h = m.height;
                if (text_metrics_.size() >= 256) text_metrics_.clear();
                text_metrics_[std::move(mkey)] = TextMetricVal{out_w, out_h};
            }
            layout->Release();
        }
    }

    void DrawText(const char* text, float x, float y, const char* family, float px, bool bold, const Color& c) override {
        if (!rt_ || !brush_ || !text || !*text) return;
        EnsureDrawing();
        IDWriteTextFormat* fmt = GetFont(family, px, bold);
        if (!fmt) return;
        Utf8ToWideInto(text, text_buf_);
        SetBrushColor(c);
        rt_->DrawText(text_buf_.c_str(), static_cast<UINT32>(text_buf_.size()), fmt,
                      D2D1::RectF(x, y, x + 2048.0f, y + px * 3.0f),
                      brush_, D2D1_DRAW_TEXT_OPTIONS_CLIP);
    }

    void UploadBitmap(int id, int w, int h, const uint32_t* bgra_premul, int dirty_x0, int dirty_x1) override {
        if (!rt_ || !bgra_premul || w <= 0 || h <= 0 || w > 16384 || h > 16384) return;
        auto& slot = bitmaps_[id];
        UINT32 stride = static_cast<UINT32>(w) * 4u;
        if (!slot.bmp || slot.w != w || slot.h != h) {
            SafeRelease(slot.bmp);
            D2D1_BITMAP_PROPERTIES props = D2D1::BitmapProperties(
                D2D1::PixelFormat(DXGI_FORMAT_B8G8R8A8_UNORM, D2D1_ALPHA_MODE_PREMULTIPLIED));
            if (SUCCEEDED(rt_->CreateBitmap(D2D1::SizeU(static_cast<UINT32>(w), static_cast<UINT32>(h)),
                                            bgra_premul, stride, props, &slot.bmp))) {
                slot.w = w;
                slot.h = h;
            }
            return;
        }
        if (dirty_x0 >= 0 && dirty_x1 >= dirty_x0 && dirty_x1 < w) {
            D2D1_RECT_U r{
                static_cast<UINT32>(dirty_x0),
                0u,
                static_cast<UINT32>(dirty_x1 + 1),
                static_cast<UINT32>(h)
            };
            slot.bmp->CopyFromMemory(&r, bgra_premul + dirty_x0, stride);
        } else {
            D2D1_RECT_U r{0u, 0u, static_cast<UINT32>(w), static_cast<UINT32>(h)};
            slot.bmp->CopyFromMemory(&r, bgra_premul, stride);
        }
    }

    void BlitBitmap(int id, float sx, float sy, float sw, float sh, float dx, float dy, float dw, float dh) override {
        if (!rt_ || dw <= 0.0f || dh <= 0.0f || sw <= 0.0f || sh <= 0.0f) return;
        auto it = bitmaps_.find(id);
        if (it == bitmaps_.end() || !it->second.bmp) return;
        EnsureDrawing();
        rt_->DrawBitmap(it->second.bmp,
                        D2D1::RectF(dx, dy, dx + dw, dy + dh),
                        1.0f,
                        D2D1_BITMAP_INTERPOLATION_MODE_LINEAR,
                        D2D1::RectF(sx, sy, sx + sw, sy + sh));
    }

    void SetCursor(CursorKind kind) override {
        desired_cursor_ = kind;
    }

private:
    struct BitmapSlot {
        ID2D1Bitmap* bmp = nullptr;
        int w = 0;
        int h = 0;
    };

    IDWriteTextFormat* GetFont(const char* family, float px, bool bold) {
        if (!dwrite_factory_) return nullptr;
        FontKey key;
        key.family = (family && *family) ? family : "Segoe UI";
        key.px_tenths = std::max(60, static_cast<int>(std::lround(px * 10.0f)));
        key.bold = bold;
        auto it = fonts_.find(key);
        if (it != fonts_.end()) return it->second;
        if (fonts_.size() >= 64) {
            for (auto& kv : fonts_) SafeRelease(kv.second);
            fonts_.clear();
        }
        std::wstring wf = Utf8ToWide(key.family.c_str());
        if (wf.empty()) wf = L"Segoe UI";
        // ReaImGui sizes fonts by full line height (ascent + descent), whereas DirectWrite
        // sizes by em-square (~15-18% taller for the same px). Scale em-size to match.
        float dwrite_em = std::max(5.0f, static_cast<float>(key.px_tenths) * 0.1f * 0.85f);
        IDWriteTextFormat* fmt = nullptr;
        HRESULT hr = dwrite_factory_->CreateTextFormat(
            wf.c_str(), nullptr,
            bold ? DWRITE_FONT_WEIGHT_BOLD : DWRITE_FONT_WEIGHT_REGULAR,
            DWRITE_FONT_STYLE_NORMAL,
            DWRITE_FONT_STRETCH_NORMAL,
            dwrite_em,
            L"", &fmt);
        if (FAILED(hr) || !fmt) return nullptr;
        fmt->SetWordWrapping(DWRITE_WORD_WRAPPING_NO_WRAP);
        fonts_[key] = fmt;
        return fmt;
    }

    ID2D1Factory* d2d_factory_ = nullptr;
    IDWriteFactory* dwrite_factory_ = nullptr;
    ID2D1HwndRenderTarget* rt_ = nullptr;
    ID2D1SolidColorBrush* brush_ = nullptr;
    UINT cur_w_ = 0;
    UINT cur_h_ = 0;
    float cur_dpi_ = 1.0f;
    CursorKind desired_cursor_ = CursorKind::Arrow;
    inline void EnsureDrawing() {
        if (!drawing_ && rt_) {
            rt_->BeginDraw();
            drawing_ = true;
            brush_color_valid_ = false;
        }
    }

    inline void SetBrushColor(const Color& c) {
        if (!brush_color_valid_ ||
            c.r != last_brush_color_.r || c.g != last_brush_color_.g ||
            c.b != last_brush_color_.b || c.a != last_brush_color_.a) {
            brush_->SetColor(D2D1::ColorF(c.r, c.g, c.b, c.a));
            last_brush_color_ = c;
            brush_color_valid_ = true;
        }
    }

    bool drawing_ = false;
    bool brush_color_valid_ = false;
    Color last_brush_color_{};
    std::unordered_map<FontKey, IDWriteTextFormat*, FontKeyHash> fonts_;
    std::unordered_map<TextMetricKey, TextMetricVal, TextMetricKeyHash> text_metrics_;
    std::unordered_map<int, BitmapSlot> bitmaps_;
    std::wstring text_buf_;
};

// =====================================================================
// WinHost - owns HWND, pacing thread, VisualizerEngine, and IHost bridge
// =====================================================================
class WinHost : public IHost {
public:
    WinHost() : bus_(400000, 0.0) {
        bus_[1] = 48000.0;
        bus_[20] = -144.0;
        bus_[21] = -144.0;
        bus_[22] = -144.0;
        bus_[23] = -144.0;
    }

    void Init(const ReaperApi& api, HINSTANCE hinst) {
        api_ = api;
        hinst_ = hinst;
    }

    void Shutdown() {
        Close();
        painter_.Shutdown();
        if (class_registered_) {
            UnregisterClassW(kWndClass, hinst_);
            class_registered_ = false;
        }
    }

    bool Open() {
        if (hwnd_ && IsWindow(hwnd_)) {
            if (IsDocked() && api_.DockWindowActivate) {
                api_.DockWindowActivate(hwnd_);
            } else {
                RECT r{};
                if (GetWindowRect(hwnd_, &r)) {
                    int rx = static_cast<int>(r.left);
                    int ry = static_cast<int>(r.top);
                    int rw = static_cast<int>(r.right - r.left);
                    int rh = static_cast<int>(r.bottom - r.top);
                    int ox = rx, oy = ry, ow = rw, oh = rh;
                    EnsureVisibleRect(rx, ry, rw, rh, true);
                    if (rx != ox || ry != oy || rw != ow || rh != oh) {
                        SetWindowPos(hwnd_, HWND_TOP, rx, ry, rw, rh, SWP_SHOWWINDOW);
                    }
                }
                ShowWindow(hwnd_, IsIconic(hwnd_) ? SW_RESTORE : SW_SHOW);
                BringWindowToTop(hwnd_);
                SetForegroundWindow(hwnd_);
            }
            return true;
        }

        if (!RegisterWndClass()) return false;

        int rx = 0, ry = 0, rw = 1000, rh = 240;
        bool has_rect = ParseSavedRect(rx, ry, rw, rh);
        EnsureVisibleRect(rx, ry, rw, rh, has_rect);

        DWORD style = WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN;
        hwnd_ = CreateWindowExW(
            0, kWndClass, L"JKK Visualizer", style,
            rx, ry,
            rw, rh,
            api_.hwnd_main, nullptr, hinst_, this);
        if (!hwnd_) return false;

        engine_ = std::make_unique<VisualizerEngine>(*this);
        engine_->Initialize();
        if (!base_font_.empty() || !lufs_font_.empty()) {
            engine_->SetFonts(base_font_, lufs_font_);
        }
        engine_->SetExternalLufsForceInf(lufs_force_inf_);

        RegisterAudioHook();
        profiler_.Start(*this, TimePrecise());

        bool want_dock = (GetExtState(kSection, "NativeDock") == "1");
        if (want_dock && api_.DockWindowAddEx) {
            api_.DockWindowAddEx(hwnd_, "JKK Visualizer", kDockIdent, true);
            if (api_.DockWindowRefreshForHWND) api_.DockWindowRefreshForHWND(hwnd_);
            else if (api_.DockWindowRefresh) api_.DockWindowRefresh();
        } else {
            ShowWindow(hwnd_, SW_SHOW);
            UpdateWindow(hwnd_);
        }

        was_docked_ = IsDocked();
        StartPacing();
        return true;
    }

    void Close() {
        StopPacing();
        UnregisterAudioHook();
        ClearProfiler();
        if (hwnd_ && IsWindow(hwnd_)) {
            SaveWindowPlacement();
            if (IsDocked() && api_.DockWindowRemove) {
                api_.DockWindowRemove(hwnd_);
            }
            HWND h = hwnd_;
            hwnd_ = nullptr;
            DestroyWindow(h);
        }
        if (engine_) {
            engine_->Shutdown();
            engine_.reset();
        }
        was_docked_ = false;
        painter_.DiscardDeviceResources();
    }

    bool IsOpen() const {
        return hwnd_ != nullptr && IsWindow(hwnd_) != 0;
    }

    void ToggleDock() {
        if (!IsOpen() || !api_.DockWindowAddEx || !api_.DockWindowRemove) return;
        if (IsDocked()) {
            api_.DockWindowRemove(hwnd_);
            SetExtState(kSection, "NativeDock", "0", true);
            if (GetParent(hwnd_) != nullptr) {
                SetParent(hwnd_, nullptr);
            }
            SetWindowLongPtrW(hwnd_, GWL_STYLE, WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN | WS_VISIBLE);
            LONG_PTR ex = GetWindowLongPtrW(hwnd_, GWL_EXSTYLE);
            ex &= ~static_cast<LONG_PTR>(WS_EX_MDICHILD);
            SetWindowLongPtrW(hwnd_, GWL_EXSTYLE, ex);
            if (api_.hwnd_main && IsWindow(api_.hwnd_main)) {
                SetWindowLongPtrW(hwnd_, GWLP_HWNDPARENT, reinterpret_cast<LONG_PTR>(api_.hwnd_main));
            }
            int rx = 0, ry = 0, rw = 1000, rh = 240;
            bool has_rect = ParseSavedRect(rx, ry, rw, rh);
            EnsureVisibleRect(rx, ry, rw, rh, has_rect);
            SetWindowPos(hwnd_, HWND_TOP, rx, ry, rw, rh, SWP_FRAMECHANGED | SWP_SHOWWINDOW);
            ShowWindow(hwnd_, SW_SHOWNORMAL);
            BringWindowToTop(hwnd_);
            SetForegroundWindow(hwnd_);
            SaveFloatingRect();
        } else {
            SaveFloatingRect();
            SetExtState(kSection, "NativeDock", "1", true);
            api_.DockWindowAddEx(hwnd_, "JKK Visualizer", kDockIdent, true);
            if (api_.DockWindowRefreshForHWND) api_.DockWindowRefreshForHWND(hwnd_);
            else if (api_.DockWindowRefresh) api_.DockWindowRefresh();
        }
        if (engine_) engine_->MarkDirty();
    }

    void SetFonts(const char* base_font, const char* lufs_font) {
        if (base_font && *base_font) base_font_ = base_font;
        if (lufs_font && *lufs_font) lufs_font_ = lufs_font;
        if (engine_) {
            engine_->SetFonts(base_font_, lufs_font_);
            engine_->MarkDirty();
        }
    }

    void SetLufsForceInf(bool force_inf) {
        lufs_force_inf_ = force_inf;
        if (engine_) engine_->SetExternalLufsForceInf(force_inf);
    }

    void SetParam(int slot, double value) {
        if (slot >= 0 && slot < static_cast<int>(bus_.size())) {
            bus_[static_cast<size_t>(slot)] = value;
            if (engine_) engine_->MarkDirty();
        }
    }

    bool PollAction(char* out_buf, int out_sz) {
        if (!out_buf || out_sz <= 0) return false;
        out_buf[0] = '\0';
        std::lock_guard<std::mutex> lk(action_mu_);
        if (actions_.empty()) return false;
        std::string a = std::move(actions_.front());
        actions_.pop_front();
        std::snprintf(out_buf, static_cast<size_t>(out_sz), "%s", a.c_str());
        return true;
    }

    void PushMonitorAudio(const double* interleaved_lr, int frames, double srate) {
        audio_.PushMonitorBlock(interleaved_lr, frames, srate, TimePrecise());
    }

    bool GetStats(char* out_buf, int out_sz) {
        if (!out_buf || out_sz <= 0) return false;
        uint64_t blks = audio_blocks_.load(std::memory_order_relaxed);
        int nch = last_out_nch_.load(std::memory_order_relaxed);
        const char* src = audio_.IsMonitorActive() ? "monitor" : "hardware";
        if (!engine_) {
            std::snprintf(out_buf, static_cast<size_t>(out_sz),
                          "fps=0.0;frame_ms=0.0;target_fps=60;backend=Direct2D;source=%s;hook=%d;blocks=%llu;out_nch=%d",
                          src, audio_hook_active_ ? 1 : 0, static_cast<unsigned long long>(blks), nch);
            return true;
        }
        std::snprintf(out_buf, static_cast<size_t>(out_sz),
                      "fps=%.1f;frame_ms=%.2f;target_fps=%d;backend=Direct2D;source=%s;hook=%d;blocks=%llu;out_nch=%d",
                      engine_->MeasuredFps(), engine_->LastFrameMs(), engine_->TargetFps(),
                      src, audio_hook_active_ ? 1 : 0, static_cast<unsigned long long>(blks), nch);
        return true;
    }

    // IHost implementation (backed by lock-free native AudioEngine + parameter bus)
    double ReadGmem(int index) override {
        if (index < 0 || index >= static_cast<int>(bus_.size())) return 0.0;
        return bus_[static_cast<size_t>(index)];
    }

    void WriteGmem(int index, double value) override {
        if (index >= 0 && index < static_cast<int>(bus_.size())) {
            bus_[static_cast<size_t>(index)] = value;
        }
    }

    std::string GetExtState(const char* section, const char* key) override {
        if (!api_.GetExtState) return "";
        const char* v = api_.GetExtState(section, key);
        return v ? std::string(v) : std::string();
    }

    void SetExtState(const char* section, const char* key, const char* value, bool persist) override {
        if (api_.SetExtState) api_.SetExtState(section, key, value ? value : "", persist);
    }

    bool HasExtState(const char* section, const char* key) override {
        return api_.HasExtState ? api_.HasExtState(section, key) : false;
    }

    double TimePrecise() override {
        return api_.time_precise ? api_.time_precise() : 0.0;
    }

    int GetPlayState() override {
        return api_.GetPlayState ? api_.GetPlayState() : 0;
    }

    double GetCursorPosition() override {
        return api_.GetCursorPosition ? api_.GetCursorPosition() : 0.0;
    }

    void MainOnCommand(int command, int flag) override {
        if (api_.Main_OnCommand) api_.Main_OnCommand(command, flag);
    }

    bool IsDocked() override {
        if (!hwnd_ || !api_.DockIsChildOfDock) return false;
        return api_.DockIsChildOfDock(hwnd_, nullptr) >= 0;
    }

    void RequestToggleDock() override {
        ToggleDock();
    }

    void QueueAction(const std::string& action) override {
        std::lock_guard<std::mutex> lk(action_mu_);
        actions_.push_back(action);
    }

private:
    bool RegisterWndClass() {
        if (class_registered_) return true;
        WNDCLASSEXW wc{};
        wc.cbSize = sizeof(wc);
        wc.style = CS_HREDRAW | CS_VREDRAW | CS_DBLCLKS;
        wc.lpfnWndProc = &WinHost::WndProcStatic;
        wc.hInstance = hinst_;
        wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
        wc.hbrBackground = nullptr;
        wc.lpszClassName = kWndClass;
        if (!RegisterClassExW(&wc)) {
            DWORD err = GetLastError();
            if (err != ERROR_CLASS_ALREADY_EXISTS) return false;
        }
        class_registered_ = true;
        return true;
    }

    RECT GetFallbackWorkArea() const {
        return jkk_common::GetFallbackWorkArea(api_.hwnd_main);
    }

    bool IsRectVisibleOnScreen(int x, int y, int w, int h) const {
        return jkk_common::IsRectVisibleOnScreen(x, y, w, h);
    }

    void EnsureVisibleRect(int& x, int& y, int& w, int& h, bool has_saved_rect) const {
        jkk_common::EnsureVisibleRect(api_.hwnd_main, x, y, w, h, has_saved_rect);
    }

    bool ParseSavedRect(int& x, int& y, int& w, int& h) {
        return jkk_common::ParseRectString(GetExtState(kSection, "NativeRect"), x, y, w, h);
    }

    void SaveFloatingRect() {
        if (!hwnd_ || !IsWindow(hwnd_) || IsDocked() || IsIconic(hwnd_)) return;
        RECT r{};
        if (GetWindowRect(hwnd_, &r) && jkk_common::IsRectVisibleOnScreen(r)) {
            int x = static_cast<int>(r.left);
            int y = static_cast<int>(r.top);
            int w = static_cast<int>(r.right - r.left);
            int h = static_cast<int>(r.bottom - r.top);
            SetExtState(kSection, "NativeRect", jkk_common::FormatRectString(x, y, w, h).c_str(), true);
        }
    }

    void SaveWindowPlacement() {
        bool docked = IsDocked();
        SetExtState(kSection, "NativeDock", docked ? "1" : "0", true);
        if (!docked) SaveFloatingRect();
    }

    void StartPacing() {
        StopPacing();
        timeBeginPeriod(1);
        timer_period_set_ = true;
        pacing_running_.store(true);
        tick_pending_.store(false);
        target_fps_atomic_.store(engine_ ? engine_->TargetFps() : 60);

        HWND target_hwnd = hwnd_;
        pacing_thread_ = std::thread([this, target_hwnd]() {
            HANDLE hTimer = CreateWaitableTimerExW(nullptr, nullptr,
                                                   CREATE_WAITABLE_TIMER_HIGH_RESOLUTION,
                                                   TIMER_ALL_ACCESS);
            if (!hTimer) {
                hTimer = CreateWaitableTimerW(nullptr, FALSE, nullptr);
            }

            while (pacing_running_.load(std::memory_order_relaxed)) {
                int fps = std::clamp(target_fps_atomic_.load(std::memory_order_relaxed), 5, 240);
                int64_t interval_100ns = -static_cast<int64_t>(10000000LL / fps);

                if (hTimer) {
                    LARGE_INTEGER due{};
                    due.QuadPart = interval_100ns;
                    SetWaitableTimer(hTimer, &due, 0, nullptr, nullptr, FALSE);
                    DWORD wait_ms = static_cast<DWORD>(std::clamp(1000 / fps + 20, 20, 250));
                    WaitForSingleObject(hTimer, wait_ms);
                } else {
                    std::this_thread::sleep_for(std::chrono::microseconds(1000000 / fps));
                }

                if (!pacing_running_.load(std::memory_order_relaxed)) break;
                if (!tick_pending_.exchange(true, std::memory_order_acq_rel)) {
                    if (!PostMessageW(target_hwnd, WM_APP_TICK, 0, 0)) {
                        tick_pending_.store(false, std::memory_order_release);
                    }
                }
            }

            if (hTimer) CloseHandle(hTimer);
        });
    }

    void StopPacing() {
        pacing_running_.store(false);
        if (pacing_thread_.joinable()) {
            pacing_thread_.join();
        }
        tick_pending_.store(false);
        if (timer_period_set_) {
            timeEndPeriod(1);
            timer_period_set_ = false;
        }
    }

public:
    void OnAudioBlock(int len, double srate, audio_hook_register_t* reg) noexcept {
        audio_blocks_.fetch_add(1, std::memory_order_relaxed);
        int nch = reg->output_nch;
        last_out_nch_.store(nch, std::memory_order_relaxed);
        if (nch <= 0 || len <= 0) return;

        int pair = active_out_pair_.load(std::memory_order_relaxed);
        if (pair * 2 >= nch) pair = 0;

        auto pair_has_signal = [&](int p) -> bool {
            const ReaSample* l = reg->GetBuffer(true, p * 2);
            const ReaSample* r = (p * 2 + 1 < nch) ? reg->GetBuffer(true, p * 2 + 1) : nullptr;
            int step = std::max(1, len / 16);
            for (int i = 0; i < len; i += step) {
                if ((l && std::fabs(l[i]) > 1e-9) || (r && std::fabs(r[i]) > 1e-9)) return true;
            }
            return false;
        };

        if (nch > 2 && !pair_has_signal(pair)) {
            int max_pairs = std::min(nch / 2, 16);
            for (int p = 0; p < max_pairs; ++p) {
                if (p != pair && pair_has_signal(p)) {
                    pair = p;
                    active_out_pair_.store(p, std::memory_order_relaxed);
                    break;
                }
            }
        }

        const ReaSample* left = reg->GetBuffer(true, pair * 2);
        const ReaSample* right = (pair * 2 + 1 < nch) ? reg->GetBuffer(true, pair * 2 + 1) : left;
        if (left) {
            audio_.PushBlock(left, right ? right : left, len, srate);
        }
    }

private:
    void RegisterAudioHook();

    void UnregisterAudioHook() {
        if (!audio_hook_active_ || !api_.Audio_RegHardwareHook) return;
        api_.Audio_RegHardwareHook(false, &audio_hook_);
        audio_hook_active_ = false;
    }

    void ClearProfiler() {
        profiler_.Reset();
        if (api_.DeleteExtState) {
            api_.DeleteExtState("JKK_ProfilerRuntime", "JKK_Visualizer", false);
        } else {
            SetExtState("JKK_ProfilerRuntime", "JKK_Visualizer", "", false);
        }
    }

    void RenderNow() {
        double t0 = TimePrecise();
        if (!hwnd_ || !engine_) return;

        // Guard against REAPER-initiated undock moving the window off-screen.
        const bool cur_docked = IsDocked();
        if (was_docked_ && !cur_docked) {
            if (jkk_common::RecoverOffscreenUndock(hwnd_, api_.hwnd_main, 1000, 240)) {
                SaveFloatingRect();
            }
        }
        was_docked_ = cur_docked;

        if (!IsWindowVisible(hwnd_) || IsIconic(hwnd_)) {
            profiler_.Record(*this, 0.0, t0, false);
            return;
        }
        audio_.Pump(bus_, t0);
        RECT rc{};
        if (!GetClientRect(hwnd_, &rc)) {
            double t1 = TimePrecise();
            profiler_.Record(*this, t1 - t0, t1, false);
            return;
        }
        UINT phys_w = static_cast<UINT>(std::max<LONG>(0, rc.right - rc.left));
        UINT phys_h = static_cast<UINT>(std::max<LONG>(0, rc.bottom - rc.top));
        if (phys_w == 0 || phys_h == 0) {
            double t1 = TimePrecise();
            profiler_.Record(*this, t1 - t0, t1, false);
            return;
        }

        if (dpi_scale_ <= 0.0f) dpi_scale_ = GetWindowDpiScale(hwnd_);
        float dpi = dpi_scale_;
        float dip_w = static_cast<float>(phys_w) / dpi;
        float dip_h = static_cast<float>(phys_h) / dpi;

        if (!painter_.EnsureRenderTarget(hwnd_, phys_w, phys_h, dpi)) {
            double t1 = TimePrecise();
            profiler_.Record(*this, t1 - t0, t1, false);
            return;
        }

        InputState in = input_;
        input_.wheel_delta = 0.0f;
        input_.middle_clicked = false;

        // Check if engine wants to skip standby draw before BeginDraw
        // Note: BeginDraw/EndDraw only runs when a frame is rendered or first time.
        painter_.BeginDraw();
        bool drawn = engine_->RenderFrame(painter_, dip_w, dip_h, in);
        if (drawn) {
            painter_.EndDraw();
        } else {
            // Retain previous visual by simply finishing with no-op (or redrawing only on dirty).
            // D2D clears nothing unless we draw, so EndDraw preserves swapchain or we skip BeginDraw.
            painter_.EndDraw();
        }

        double t1 = TimePrecise();
        profiler_.Record(*this, t1 - t0, t1, drawn);
        target_fps_atomic_.store(engine_->TargetFps(), std::memory_order_relaxed);
    }

    void ShowContextMenu(int screen_x, int screen_y) {
        if (!engine_ || !hwnd_) return;

        enum MenuId {
            ID_VERTICAL = 1001,
            ID_OPEN_EDITOR,
            ID_TOGGLE_DOCK,
            ID_ADD_MONITOR,
            ID_TOGGLE_LOOPBACK,
            ID_NATIVE_ENGINE,
            ID_SYM_FLUID,
            ID_SYM_ORIG,
            ID_LUFS_THRESH_EN,
            ID_LUFS_NOT_PLAYING,
            ID_LUFS_CURSOR,
            ID_LUFS_NO_ITEM,
            ID_FPS_BASE = 1100,
            ID_MOD_BASE = 1200,
            ID_THRESH_BASE = 1300,
        };

        HMENU menu = CreatePopupMenu();

        // Zone 2: View & Mode Options
        AppendMenuW(menu, MF_STRING | (engine_->VerticalLayout() ? MF_CHECKED : 0), ID_VERTICAL, L":: Vertical layout");

        // Modules submenu
        HMENU mod_menu = CreatePopupMenu();
        for (int id = 1; id <= 6; ++id) {
            std::wstring wname = L":: " + Utf8ToWide(VisualizerEngine::ModuleName(id));
            UINT flags = MF_STRING | (engine_->ModuleActive(id) ? MF_CHECKED : 0);
            AppendMenuW(mod_menu, flags, ID_MOD_BASE + id, wname.c_str());
        }
        AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(mod_menu), L":: Modules");

        // Symbiote Style submenu
        HMENU sym_menu = CreatePopupMenu();
        AppendMenuW(sym_menu, MF_STRING | (engine_->SymbioteStyle() == "living_fluid" ? MF_CHECKED : 0),
                    ID_SYM_FLUID, L":: Living Fluid");
        AppendMenuW(sym_menu, MF_STRING | (engine_->SymbioteStyle() == "original" ? MF_CHECKED : 0),
                    ID_SYM_ORIG, L":: Original");
        AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(sym_menu), L":: Symbiote Style");

        // LUFS Reset submenu
        HMENU lufs_menu = CreatePopupMenu();
        AppendMenuW(lufs_menu, MF_STRING | (engine_->LufsResetThresholdEnabled() ? MF_CHECKED : 0),
                    ID_LUFS_THRESH_EN, L":: Threshold Reset");
        static constexpr int kThreshOpts[] = {-70, -60, -50, -40};
        for (int i = 0; i < 4; ++i) {
            wchar_t lbl[36];
            swprintf(lbl, 36, L"::   Threshold: %d dB", kThreshOpts[i]);
            UINT flags = MF_STRING | (std::lround(engine_->LufsResetThresholdValue()) == kThreshOpts[i] ? MF_CHECKED : 0);
            AppendMenuW(lufs_menu, flags, ID_THRESH_BASE + i, lbl);
        }
        AppendMenuW(lufs_menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(lufs_menu, MF_STRING | (engine_->LufsResetNotPlaying() ? MF_CHECKED : 0),
                    ID_LUFS_NOT_PLAYING, L":: When not playing");
        AppendMenuW(lufs_menu, MF_STRING | (engine_->LufsResetCursorMoved() ? MF_CHECKED : 0),
                    ID_LUFS_CURSOR, L":: When cursor moves");
        AppendMenuW(lufs_menu, MF_STRING | (engine_->LufsResetNoItem() ? MF_CHECKED : 0),
                    ID_LUFS_NO_ITEM, L":: When no item at cursor");
        AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(lufs_menu), L":: LUFS Reset");

        // Target FPS submenu
        HMENU fps_menu = CreatePopupMenu();
        static constexpr int kFpsOpts[] = {120, 60, 30, 15, 10, 6, 5};
        for (int i = 0; i < 7; ++i) {
            wchar_t lbl[32];
            swprintf(lbl, 32, L":: %d FPS", kFpsOpts[i]);
            UINT flags = MF_STRING | (engine_->TargetFps() == kFpsOpts[i] ? MF_CHECKED : 0);
            AppendMenuW(fps_menu, flags, ID_FPS_BASE + i, lbl);
        }
        AppendMenuW(menu, MF_POPUP, reinterpret_cast<UINT_PTR>(fps_menu), L":: Target FPS");

        // Zone 3: Tool Setup & Utilities
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_STRING, ID_OPEN_EDITOR, L":: Open Visualizer Editor");
        AppendMenuW(menu, MF_STRING, ID_ADD_MONITOR, L":: Add JKK Monitor...");
        std::string lb_state = GetExtState("JKK_Visualizer", "UseLoopback");
        AppendMenuW(menu, MF_STRING | (lb_state == "1" ? MF_CHECKED : 0), ID_TOGGLE_LOOPBACK, L":: OS Loopback (External Audio)");

        // Zone 4: Window & App Management (always at bottom)
        AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
        AppendMenuW(menu, MF_STRING, ID_TOGGLE_DOCK, IsDocked() ? L":: Undock window" : L":: Dock window");
        AppendMenuW(menu, MF_STRING | MF_CHECKED, ID_NATIVE_ENGINE, L":: Use Native Engine");

        UINT cmd = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, screen_x, screen_y, 0, hwnd_, nullptr);
        DestroyMenu(menu);

        if (cmd == ID_VERTICAL) engine_->ToggleVerticalLayout();
        else if (cmd == ID_OPEN_EDITOR) QueueAction("open_editor");
        else if (cmd == ID_TOGGLE_DOCK) ToggleDock();
        else if (cmd == ID_ADD_MONITOR) QueueAction("add_monitor");
        else if (cmd == ID_TOGGLE_LOOPBACK) QueueAction("toggle_loopback");
        else if (cmd == ID_NATIVE_ENGINE) {
            SetExtState("JKK_Visualizer", "UseNativeEngine", "0", true);
            QueueAction("switch_legacy");
        }
        else if (cmd == ID_SYM_FLUID) engine_->SetSymbioteStyle("living_fluid");
        else if (cmd == ID_SYM_ORIG) engine_->SetSymbioteStyle("original");
        else if (cmd == ID_LUFS_THRESH_EN) engine_->ToggleLufsResetThreshold();
        else if (cmd == ID_LUFS_NOT_PLAYING) engine_->ToggleLufsResetNotPlaying();
        else if (cmd == ID_LUFS_CURSOR) engine_->ToggleLufsResetCursorMoved();
        else if (cmd == ID_LUFS_NO_ITEM) engine_->ToggleLufsResetNoItem();
        else if (cmd >= ID_FPS_BASE && cmd < ID_FPS_BASE + 7) {
            engine_->SetTargetFps(kFpsOpts[cmd - ID_FPS_BASE]);
            target_fps_atomic_.store(engine_->TargetFps(), std::memory_order_relaxed);
        } else if (cmd >= ID_MOD_BASE + 1 && cmd <= ID_MOD_BASE + 6) {
            engine_->ToggleModule(static_cast<int>(cmd - ID_MOD_BASE));
        } else if (cmd >= ID_THRESH_BASE && cmd < ID_THRESH_BASE + 4) {
            engine_->SetLufsResetThresholdValue(static_cast<double>(kThreshOpts[cmd - ID_THRESH_BASE]));
        }
    }

    static LRESULT CALLBACK WndProcStatic(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
        WinHost* self = nullptr;
        if (msg == WM_NCCREATE) {
            auto* cs = reinterpret_cast<CREATESTRUCTW*>(lp);
            self = reinterpret_cast<WinHost*>(cs->lpCreateParams);
            SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
        } else {
            self = reinterpret_cast<WinHost*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
        }
        return self ? self->WndProc(hwnd, msg, wp, lp) : DefWindowProcW(hwnd, msg, wp, lp);
    }

    LRESULT WndProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
        switch (msg) {
            case WM_APP_TICK:
                tick_pending_.store(false, std::memory_order_release);
                RenderNow();
                return 0;

            case WM_ERASEBKGND:
                return 1;

            case WM_PAINT: {
                PAINTSTRUCT ps{};
                BeginPaint(hwnd, &ps);
                RenderNow();
                EndPaint(hwnd, &ps);
                return 0;
            }

            case WM_DPICHANGED:
                dpi_scale_ = GetWindowDpiScale(hwnd);
                if (engine_) engine_->MarkDirty();
                RenderNow();
                return 0;

            case WM_SIZE:
                dpi_scale_ = GetWindowDpiScale(hwnd);
                if (engine_) engine_->MarkDirty();
                RenderNow();
                return 0;

            case WM_MOUSEMOVE: {
                if (!tracking_mouse_) {
                    TRACKMOUSEEVENT tme{sizeof(tme), TME_LEAVE, hwnd, 0};
                    TrackMouseEvent(&tme);
                    tracking_mouse_ = true;
                }
                float inv = 1.0f / std::max(0.5f, dpi_scale_);
                input_.mouse_x = static_cast<float>(GET_X_LPARAM(lp)) * inv;
                input_.mouse_y = static_cast<float>(GET_Y_LPARAM(lp)) * inv;
                input_.hovered = true;
                return 0;
            }

            case WM_MOUSELEAVE:
                tracking_mouse_ = false;
                input_.hovered = false;
                input_.mouse_x = -1e6f;
                input_.mouse_y = -1e6f;
                return 0;

            case WM_LBUTTONDOWN:
                SetCapture(hwnd);
                SetFocus(hwnd);
                input_.left_down = true;
                return 0;

            case WM_LBUTTONUP:
                if (GetCapture() == hwnd) ReleaseCapture();
                input_.left_down = false;
                return 0;

            case WM_MBUTTONDOWN:
                input_.middle_clicked = true;
                return 0;

            case WM_MOUSEWHEEL:
                input_.wheel_delta += static_cast<float>(GET_WHEEL_DELTA_WPARAM(wp));
                return 0;

            case WM_RBUTTONUP: {
                POINT pt{GET_X_LPARAM(lp), GET_Y_LPARAM(lp)};
                ClientToScreen(hwnd, &pt);
                ShowContextMenu(pt.x, pt.y);
                return 0;
            }

            case WM_SETCURSOR:
                if (LOWORD(lp) == HTCLIENT) {
                    LPCWSTR id = IDC_ARROW;
                    switch (painter_.DesiredCursor()) {
                        case CursorKind::ResizeEW: id = IDC_SIZEWE; break;
                        case CursorKind::ResizeNS: id = IDC_SIZENS; break;
                        case CursorKind::MoveAll: id = IDC_SIZEALL; break;
                        default: break;
                    }
                    ::SetCursor(LoadCursorW(nullptr, id));
                    return TRUE;
                }
                break;

            case WM_KEYDOWN:
                if (wp == VK_SPACE) {
                    MainOnCommand(40044, 0);
                    return 0;
                } else if (wp == VK_ESCAPE && !IsDocked()) {
                    Close();
                    return 0;
                }
                break;

            case WM_EXITSIZEMOVE:
                if (!IsDocked()) SaveFloatingRect();
                return 0;

            case WM_CLOSE:
                Close();
                return 0;

            case WM_DESTROY:
                StopPacing();
                UnregisterAudioHook();
                ClearProfiler();
                if (engine_) {
                    engine_->Shutdown();
                    engine_.reset();
                }
                painter_.DiscardDeviceResources();
                if (hwnd_ == hwnd) hwnd_ = nullptr;
                return 0;
        }
        return DefWindowProcW(hwnd, msg, wp, lp);
    }

    ReaperApi api_{};
    HINSTANCE hinst_ = nullptr;
    HWND hwnd_ = nullptr;
    bool class_registered_ = false;
    bool tracking_mouse_ = false;
    bool was_docked_ = false;
    bool timer_period_set_ = false;
    bool audio_hook_active_ = false;
    float dpi_scale_ = 1.0f;

    std::string base_font_;
    std::string lufs_font_;
    bool lufs_force_inf_ = false;

    std::vector<double> bus_;
    AudioEngine audio_;
    audio_hook_register_t audio_hook_{};
    std::atomic<uint64_t> audio_blocks_{0};
    std::atomic<int> last_out_nch_{0};
    std::atomic<int> active_out_pair_{0};

    D2DPainter painter_;
    std::unique_ptr<VisualizerEngine> engine_;
    ProfilerReporter profiler_;
    InputState input_{};

    std::thread pacing_thread_;
    std::atomic<bool> pacing_running_{false};
    std::atomic<bool> tick_pending_{false};
    std::atomic<int> target_fps_atomic_{60};

    std::mutex action_mu_;
    std::deque<std::string> actions_;
};

WinHost g_host;

// REAPER SDK requires userdata1 & userdata2 to remain zeroed (host-owned).
// Route audio callback directly to the singleton WinHost instance.
void OnReaperAudioBuffer(bool isPost, int len, double srate, audio_hook_register_t* reg) {
    if (!isPost || !reg || !reg->GetBuffer || len <= 0) return;
    g_host.OnAudioBlock(len, srate, reg);
}

void WinHost::RegisterAudioHook() {
    // INTENTIONAL ARCHITECTURE: JKK_Visualizer receives audio exclusively from
    // JS: JKK Monitor JSFX via JKK_Visualizer_PushMonitorAudio (never Audio_RegHardwareHook).
    audio_.ResetAnalysis(bus_);
    audio_blocks_.store(0, std::memory_order_relaxed);
}

} // namespace

void Init(const ReaperApi& api, JKK_HINSTANCE hinst) {
    g_host.Init(api, hinst);
}

void Shutdown() {
    g_host.Shutdown();
}

bool Open() {
    return g_host.Open();
}

void Close() {
    g_host.Close();
}

bool IsOpen() {
    return g_host.IsOpen();
}

void ToggleDock() {
    g_host.ToggleDock();
}

void SetFonts(const char* base_font, const char* lufs_font) {
    g_host.SetFonts(base_font, lufs_font);
}

void SetLufsForceInf(bool force_inf) {
    g_host.SetLufsForceInf(force_inf);
}

void SetParam(int slot, double value) {
    g_host.SetParam(slot, value);
}

bool PollAction(char* out_buf, int out_sz) {
    return g_host.PollAction(out_buf, out_sz);
}

void PushMonitorAudio(const double* interleaved_lr, int frames, double srate) {
    g_host.PushMonitorAudio(interleaved_lr, frames, srate);
}

bool GetStats(char* out_buf, int out_sz) {
    return g_host.GetStats(out_buf, out_sz);
}

} // namespace host
} // namespace jkk_vis
#endif
