#ifdef __APPLE__
// =====================================================================
// jkk_vis_mac.mm - macOS Universal (x86_64 + arm64) Cocoa/CoreGraphics
// + CVDisplayLink host for JKK_Visualizer.
//
// Uses CVDisplayLink synchronized to the display's VSync (60 Hz / 120 Hz
// ProMotion), dispatching coalesced redraws to the main UI queue so all
// REAPER API access remains main-thread safe while escaping 30 Hz defer.
// =====================================================================

#import <Cocoa/Cocoa.h>
#import <CoreText/CoreText.h>
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/QuartzCore.h>

#include "jkk_vis_host.h"
#include "jkk_vis_core.h"
#include "../../common/jkk_mac_window_utils.h"
#include "jkk_vis_audio.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

namespace jkk_vis {
namespace host {
class MacHost;
}
}

@interface JKKVisualizerView : NSView <NSWindowDelegate> {
@public
    jkk_vis::host::MacHost* _host;
    NSTrackingArea* _tracking;
}
- (instancetype)initWithHost:(jkk_vis::host::MacHost*)host frame:(NSRect)frame;
@end

namespace jkk_vis {
namespace host {
namespace {

constexpr const char* kDockIdent = "JKK_Visualizer_Native";

struct MacFontKey {
    std::string family;
    int px_tenths = 140;
    bool bold = false;
    bool operator==(const MacFontKey& o) const {
        return px_tenths == o.px_tenths && bold == o.bold && family == o.family;
    }
};

struct MacFontKeyHash {
    size_t operator()(const MacFontKey& k) const {
        size_t h = std::hash<std::string>{}(k.family);
        h ^= static_cast<size_t>(k.px_tenths) * 2654435761u;
        if (k.bold) h ^= 0x9E3779B9u;
        return h;
    }
};

struct MacTextMetricKey {
    std::string family;
    std::string text;
    int px_tenths = 140;
    bool bold = false;
    bool operator==(const MacTextMetricKey& o) const {
        return px_tenths == o.px_tenths && bold == o.bold && text == o.text && family == o.family;
    }
};

struct MacTextMetricKeyHash {
    size_t operator()(const MacTextMetricKey& k) const {
        size_t h = std::hash<std::string>{}(k.text);
        h ^= std::hash<std::string>{}(k.family) + 0x9E3779B9u + (h << 6) + (h >> 2);
        h ^= static_cast<size_t>(k.px_tenths) * 2654435761u;
        if (k.bold) h ^= 0x85EBCA6Bu;
        return h;
    }
};

struct MacTextMetricVal { float w = 0.0f; float h = 0.0f; };

// =====================================================================
// CoreGraphics IPainter implementation
// =====================================================================
class CGPainter : public IPainter {
public:
    CGPainter() {
        cs_ = CGColorSpaceCreateDeviceRGB();
    }

    ~CGPainter() override {
        ClearBitmaps();
        fonts_.clear();
        if (cs_) {
            CGColorSpaceRelease(cs_);
            cs_ = nullptr;
        }
    }

    void SetContext(CGContextRef ctx) {
        ctx_ = ctx;
        fill_valid_ = false;
        stroke_valid_ = false;
        last_line_w_ = -1.0f;
    }

    void ClearBitmaps() {
        for (auto& kv : bitmaps_) {
            if (kv.second.img) {
                CGImageRelease(kv.second.img);
                kv.second.img = nullptr;
            }
        }
        bitmaps_.clear();
    }

    CursorKind DesiredCursor() const { return desired_cursor_; }

    void FillRect(float x, float y, float w, float h, const Color& c) override {
        if (!ctx_ || w <= 0.0f || h <= 0.0f) return;
        SetFillColor(c);
        CGContextFillRect(ctx_, CGRectMake(x, y, w, h));
    }

    void StrokeRect(float x, float y, float w, float h, const Color& c, float width) override {
        if (!ctx_ || w <= 0.0f || h <= 0.0f) return;
        SetStrokeColor(c);
        SetLineWidth(width);
        CGContextStrokeRect(ctx_, CGRectMake(x + 0.5f, y + 0.5f, w - 1.0f, h - 1.0f));
    }

    void DrawLine(float x1, float y1, float x2, float y2, const Color& c, float width) override {
        if (!ctx_) return;
        SetStrokeColor(c);
        SetLineWidth(width);
        CGContextBeginPath(ctx_);
        CGContextMoveToPoint(ctx_, x1, y1);
        CGContextAddLineToPoint(ctx_, x2, y2);
        CGContextStrokePath(ctx_);
    }

    void DrawPolyline(const Vec2* pts, int count, const Color& c, float width) override {
        if (!ctx_ || !pts || count < 2) return;
        SetStrokeColor(c);
        SetLineWidth(width);
        CGContextSetLineJoin(ctx_, kCGLineJoinRound);
        CGContextBeginPath(ctx_);
        CGContextMoveToPoint(ctx_, pts[0].x, pts[0].y);
        for (int i = 1; i < count; ++i) {
            CGContextAddLineToPoint(ctx_, pts[i].x, pts[i].y);
        }
        CGContextStrokePath(ctx_);
    }

    void FillTriangle(float x1, float y1, float x2, float y2, float x3, float y3, const Color& c) override {
        if (!ctx_) return;
        SetFillColor(c);
        CGContextBeginPath(ctx_);
        CGContextMoveToPoint(ctx_, x1, y1);
        CGContextAddLineToPoint(ctx_, x2, y2);
        CGContextAddLineToPoint(ctx_, x3, y3);
        CGContextClosePath(ctx_);
        CGContextFillPath(ctx_);
    }

    void DrawDots(const PixelDot* dots, int count) override {
        if (!ctx_ || !dots || count <= 0) return;
        for (int i = 0; i < count; ++i) {
            const auto& d = dots[i];
            SetFillColor(d.col);
            CGContextFillRect(ctx_, CGRectMake(d.x, d.y, 1.5f, 1.5f));
        }
    }

    void MeasureText(const char* text, const char* family, float px, bool bold, float& out_w, float& out_h) override {
        out_w = 0.0f;
        out_h = px;
        if (!text || !*text) return;
        MacTextMetricKey mkey;
        mkey.family = (family && *family) ? family : "";
        mkey.text = text;
        mkey.px_tenths = std::max(60, static_cast<int>(std::lround(px * 10.0f)));
        mkey.bold = bold;
        auto mit = text_metrics_.find(mkey);
        if (mit != text_metrics_.end()) {
            out_w = mit->second.w;
            out_h = mit->second.h;
            return;
        }
        @autoreleasepool {
            NSString* ns = [NSString stringWithUTF8String:text];
            if (!ns) return;
            NSFont* font = GetFont(family, px, bold);
            NSDictionary* attrs = @{NSFontAttributeName: font};
            NSSize sz = [ns sizeWithAttributes:attrs];
            out_w = static_cast<float>(sz.width);
            out_h = static_cast<float>(sz.height);
        }
        if (text_metrics_.size() >= 256) text_metrics_.clear();
        text_metrics_[std::move(mkey)] = MacTextMetricVal{out_w, out_h};
    }

    void DrawText(const char* text, float x, float y, const char* family, float px, bool bold, const Color& c) override {
        if (!text || !*text) return;
        @autoreleasepool {
            NSString* ns = [NSString stringWithUTF8String:text];
            if (!ns) return;
            NSFont* font = GetFont(family, px, bold);
            NSColor* col = [NSColor colorWithDeviceRed:c.r green:c.g blue:c.b alpha:c.a];
            NSDictionary* attrs = @{
                NSFontAttributeName: font,
                NSForegroundColorAttributeName: col
            };
            [ns drawAtPoint:NSMakePoint(x, y) withAttributes:attrs];
        }
        fill_valid_ = false;
        stroke_valid_ = false;
    }

    void UploadBitmap(int id, int w, int h, const uint32_t* bgra_premul, int dirty_x0, int dirty_x1) override {
        if (!bgra_premul || w <= 0 || h <= 0 || w > 16384 || h > 16384 || !cs_) return;
        auto& slot = bitmaps_[id];
        size_t total = static_cast<size_t>(w) * static_cast<size_t>(h);
        bool full = (slot.w != w || slot.h != h || slot.pixels.size() != total || dirty_x0 < 0 || dirty_x1 < dirty_x0);
        if (full) {
            slot.w = w;
            slot.h = h;
            slot.pixels.assign(bgra_premul, bgra_premul + total);
        } else {
            int x0 = std::clamp(dirty_x0, 0, w - 1);
            int x1 = std::clamp(dirty_x1, x0, w - 1);
            size_t span = static_cast<size_t>(x1 - x0 + 1) * sizeof(uint32_t);
            for (int y = 0; y < h; ++y) {
                std::memcpy(&slot.pixels[static_cast<size_t>(y) * w + x0],
                            &bgra_premul[static_cast<size_t>(y) * w + x0],
                            span);
            }
        }

        if (slot.img) {
            CGImageRelease(slot.img);
            slot.img = nullptr;
        }
        CGDataProviderRef provider = CGDataProviderCreateWithData(
            nullptr, slot.pixels.data(), total * sizeof(uint32_t), nullptr);
        if (!provider) return;
        CGBitmapInfo info = static_cast<CGBitmapInfo>(kCGImageAlphaPremultipliedFirst) |
                            static_cast<CGBitmapInfo>(kCGBitmapByteOrder32Little);
        slot.img = CGImageCreate(static_cast<size_t>(w), static_cast<size_t>(h),
                                 8, 32, static_cast<size_t>(w) * 4, cs_, info,
                                 provider, nullptr, true, kCGRenderingIntentDefault);
        CGDataProviderRelease(provider);
    }

    void BlitBitmap(int id, float sx, float sy, float sw, float sh, float dx, float dy, float dw, float dh) override {
        if (!ctx_ || dw <= 0.0f || dh <= 0.0f || sw <= 0.0f || sh <= 0.0f) return;
        auto it = bitmaps_.find(id);
        if (it == bitmaps_.end() || !it->second.img) return;
        const auto& slot = it->second;

        CGImageRef to_draw = slot.img;
        bool release_sub = false;
        if (sx > 0.5f || sy > 0.5f || sw < static_cast<float>(slot.w) - 0.5f || sh < static_cast<float>(slot.h) - 0.5f) {
            CGRect crop = CGRectMake(sx, sy, sw, sh);
            to_draw = CGImageCreateWithImageInRect(slot.img, crop);
            if (!to_draw) return;
            release_sub = true;
        }

        CGContextSaveGState(ctx_);
        CGContextSetInterpolationQuality(ctx_, kCGInterpolationLow);
        // Flip locally because our NSView is flipped (top-left origin)
        CGContextTranslateCTM(ctx_, dx, dy + dh);
        CGContextScaleCTM(ctx_, 1.0, -1.0);
        CGContextDrawImage(ctx_, CGRectMake(0.0, 0.0, dw, dh), to_draw);
        CGContextRestoreGState(ctx_);

        if (release_sub) CGImageRelease(to_draw);
    }

    void SetCursor(CursorKind kind) override {
        if (cursor_applied_ && kind == desired_cursor_) return;
        desired_cursor_ = kind;
        cursor_applied_ = true;
        switch (kind) {
            case CursorKind::ResizeEW: [[NSCursor resizeLeftRightCursor] set]; break;
            case CursorKind::ResizeNS: [[NSCursor resizeUpDownCursor] set]; break;
            case CursorKind::MoveAll: [[NSCursor openHandCursor] set]; break;
            default: [[NSCursor arrowCursor] set]; break;
        }
    }

private:
    struct BitmapSlot {
        int w = 0;
        int h = 0;
        std::vector<uint32_t> pixels;
        CGImageRef img = nullptr;
    };

    NSFont* GetFont(const char* family, float px, bool bold) {
        MacFontKey key;
        key.family = (family && *family) ? family : "";
        key.px_tenths = std::max(60, static_cast<int>(std::lround(px * 10.0f)));
        key.bold = bold;
        auto it = fonts_.find(key);
        if (it != fonts_.end()) return it->second;
        if (fonts_.size() >= 64) fonts_.clear();

        CGFloat sz = static_cast<CGFloat>(key.px_tenths) * 0.1;
        NSFont* f = nil;
        if (!key.family.empty()) {
            NSString* fam = [NSString stringWithUTF8String:key.family.c_str()];
            if (fam) {
                NSFontTraitMask traits = bold ? NSBoldFontMask : 0;
                f = [[NSFontManager sharedFontManager] fontWithFamily:fam traits:traits weight:(bold ? 9 : 5) size:sz];
            }
        }
        if (!f) {
            f = bold ? [NSFont boldSystemFontOfSize:sz] : [NSFont systemFontOfSize:sz];
        }
        fonts_[key] = f;
        return f;
    }

    CGColorSpaceRef cs_ = nullptr;
    CGContextRef ctx_ = nullptr;
    inline void SetFillColor(const Color& c) {
        if (!fill_valid_ || c.r != last_fill_.r || c.g != last_fill_.g || c.b != last_fill_.b || c.a != last_fill_.a) {
            CGContextSetRGBFillColor(ctx_, c.r, c.g, c.b, c.a);
            last_fill_ = c;
            fill_valid_ = true;
        }
    }

    inline void SetStrokeColor(const Color& c) {
        if (!stroke_valid_ || c.r != last_stroke_.r || c.g != last_stroke_.g || c.b != last_stroke_.b || c.a != last_stroke_.a) {
            CGContextSetRGBStrokeColor(ctx_, c.r, c.g, c.b, c.a);
            last_stroke_ = c;
            stroke_valid_ = true;
        }
    }

    inline void SetLineWidth(float w) {
        if (w != last_line_w_) {
            CGContextSetLineWidth(ctx_, w);
            last_line_w_ = w;
        }
    }

    bool fill_valid_ = false;
    bool stroke_valid_ = false;
    bool cursor_applied_ = false;
    Color last_fill_{};
    Color last_stroke_{};
    float last_line_w_ = -1.0f;
    CursorKind desired_cursor_ = CursorKind::Arrow;
    std::unordered_map<MacFontKey, NSFont*, MacFontKeyHash> fonts_;
    std::unordered_map<MacTextMetricKey, MacTextMetricVal, MacTextMetricKeyHash> text_metrics_;
    std::unordered_map<int, BitmapSlot> bitmaps_;
};

} // namespace

// =====================================================================
// MacHost - manages NSWindow/JKKVisualizerView, CVDisplayLink, & engine
// =====================================================================
class MacHost : public IHost {
public:
    MacHost() : bus_(400000, 0.0) {
        bus_[1] = 48000.0;
        bus_[20] = -144.0;
        bus_[21] = -144.0;
        bus_[22] = -144.0;
        bus_[23] = -144.0;
    }

    void Init(const ReaperApi& api) {
        api_ = api;
    }

    void Shutdown() {
        Close();
        painter_.ClearBitmaps();
    }

    bool Open() {
        if (is_open_) {
            if (IsDocked() && api_.DockWindowActivate) {
                api_.DockWindowActivate((__bridge JKK_HWND)view_);
            } else if (window_) {
                NSRect f = [window_ frame];
                double rx = f.origin.x, ry = f.origin.y, rw = f.size.width, rh = f.size.height;
                double ox = rx, oy = ry, ow = rw, oh = rh;
                EnsureVisibleRect(rx, ry, rw, rh, true);
                if (rx != ox || ry != oy || rw != ow || rh != oh) {
                    [window_ setFrame:NSMakeRect(rx, ry, rw, rh) display:YES];
                }
                if ([window_ isMiniaturized]) [window_ deminiaturize:nil];
                [window_ makeKeyAndOrderFront:nil];
            }
            return true;
        }

        double rx = 0.0, ry = 0.0, rw = 1000.0, rh = 240.0;
        bool has_rect = ParseSavedRect(rx, ry, rw, rh);
        EnsureVisibleRect(rx, ry, rw, rh, has_rect);

        NSRect frame = NSMakeRect(rx, ry, rw, rh);
        view_ = [[JKKVisualizerView alloc] initWithHost:this frame:NSMakeRect(0, 0, rw, rh)];
        view_.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

        window_ = [[NSWindow alloc]
            initWithContentRect:frame
                      styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                 NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable)
                        backing:NSBackingStoreBuffered
                          defer:NO];
        [window_ setTitle:@"JKK Visualizer"];
        [window_ setReleasedWhenClosed:NO];
        [window_ setDelegate:view_];
        [window_ setContentView:view_];

        engine_ = std::make_unique<VisualizerEngine>(*this);
        engine_->Initialize();
        if (!base_font_.empty() || !lufs_font_.empty()) {
            engine_->SetFonts(base_font_, lufs_font_);
        }
        engine_->SetExternalLufsForceInf(lufs_force_inf_);
        target_fps_atomic_.store(engine_->TargetFps(), std::memory_order_relaxed);
        is_open_ = true;

        RegisterAudioHook();
        profiler_.Start(*this, TimePrecise());

        bool want_dock = (GetExtState(kSection, "NativeDock") == "1");
        if (want_dock && api_.DockWindowAddEx) {
            [window_ orderOut:nil];
            api_.DockWindowAddEx((__bridge JKK_HWND)view_, "JKK Visualizer", kDockIdent, true);
            if (api_.DockWindowRefreshForHWND) api_.DockWindowRefreshForHWND((__bridge JKK_HWND)view_);
            else if (api_.DockWindowRefresh) api_.DockWindowRefresh();
        } else {
            [window_ makeKeyAndOrderFront:nil];
        }

        StartDisplayLink();
        return true;
    }

    void Close() {
        if (!is_open_) return;
        is_open_ = false;
        StopDisplayLink();
        UnregisterAudioHook();
        ClearProfiler();
        SaveWindowPlacement();

        if (view_ && IsDocked() && api_.DockWindowRemove) {
            api_.DockWindowRemove((__bridge JKK_HWND)view_);
        }
        if (window_) {
            [window_ setDelegate:nil];
            [window_ orderOut:nil];
            window_ = nil;
        }
        if (view_) {
            view_->_host = nullptr;
            view_ = nil;
        }
        if (engine_) {
            engine_->Shutdown();
            engine_.reset();
        }
        painter_.ClearBitmaps();
    }

    bool IsOpen() const { return is_open_; }

    void ToggleDock() {
        if (!is_open_ || !view_ || !api_.DockWindowAddEx || !api_.DockWindowRemove) return;
        if (IsDocked()) {
            api_.DockWindowRemove((__bridge JKK_HWND)view_);
            SetExtState(kSection, "NativeDock", "0", true);
            [view_ removeFromSuperview];
            double rx = 0.0, ry = 0.0, rw = 1000.0, rh = 240.0;
            bool has_rect = ParseSavedRect(rx, ry, rw, rh);
            EnsureVisibleRect(rx, ry, rw, rh, has_rect);
            [window_ setFrame:NSMakeRect(rx, ry, rw, rh) display:YES];
            [window_ setContentView:view_];
            [window_ makeKeyAndOrderFront:nil];
            SaveFloatingRect();
        } else {
            SaveFloatingRect();
            SetExtState(kSection, "NativeDock", "1", true);
            [window_ orderOut:nil];
            api_.DockWindowAddEx((__bridge JKK_HWND)view_, "JKK Visualizer", kDockIdent, true);
            if (api_.DockWindowRefreshForHWND) api_.DockWindowRefreshForHWND((__bridge JKK_HWND)view_);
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
                          "fps=0.0;frame_ms=0.0;target_fps=60;backend=CoreGraphics;source=%s;hook=%d;blocks=%llu;out_nch=%d",
                          src, audio_hook_active_ ? 1 : 0, static_cast<unsigned long long>(blks), nch);
            return true;
        }
        std::snprintf(out_buf, static_cast<size_t>(out_sz),
                      "fps=%.1f;frame_ms=%.2f;target_fps=%d;backend=CoreGraphics;source=%s;hook=%d;blocks=%llu;out_nch=%d",
                      engine_->MeasuredFps(), engine_->LastFrameMs(), engine_->TargetFps(),
                      src, audio_hook_active_ ? 1 : 0, static_cast<unsigned long long>(blks), nch);
        return true;
    }

    // View event entrypoints
    void OnDraw(CGContextRef ctx, float width, float height) {
        double t0 = TimePrecise();
        if (!is_open_ || !engine_ || !ctx || width < 1.0f || height < 1.0f) {
            if (engine_) profiler_.Record(*this, 0.0, t0, false);
            return;
        }
        audio_.Pump(bus_, t0);
        InputState in = input_;
        input_.wheel_delta = 0.0f;
        input_.middle_clicked = false;
        painter_.SetContext(ctx);
        bool drawn = engine_->RenderFrame(painter_, width, height, in);
        painter_.SetContext(nullptr);
        double t1 = TimePrecise();
        profiler_.Record(*this, t1 - t0, t1, drawn);
        target_fps_atomic_.store(engine_->TargetFps(), std::memory_order_relaxed);
    }

    void OnMouseMove(float x, float y, bool hovered) {
        input_.mouse_x = x;
        input_.mouse_y = y;
        input_.hovered = hovered;
    }

    void OnLeftButton(bool down, float x, float y) {
        input_.mouse_x = x;
        input_.mouse_y = y;
        input_.left_down = down;
    }

    void OnMiddleClick() {
        input_.middle_clicked = true;
    }

    void OnScroll(float delta_y) {
        input_.wheel_delta += delta_y * 120.0f;
    }

    void OnKeyDown(unsigned short keyCode) {
        if (keyCode == 49) { // Space
            MainOnCommand(40044, 0);
        } else if (keyCode == 53 && !IsDocked()) { // Escape
            Close();
        }
    }

    NSMenu* BuildContextMenu(id target) {
        if (!engine_) return nil;
        NSMenu* menu = [[NSMenu alloc] initWithTitle:@"JKK Visualizer"];
        auto addItem = [&](NSMenu* m, NSString* title, NSInteger tag, bool checked) {
            NSMenuItem* it = [[NSMenuItem alloc] initWithTitle:title action:@selector(onMenuCommand:) keyEquivalent:@""];
            [it setTarget:target];
            [it setTag:tag];
            [it setState:(checked ? NSControlStateValueOn : NSControlStateValueOff)];
            [m addItem:it];
        };

        // Zone 2: View & Mode Options
        addItem(menu, @":: Vertical layout", 1001, engine_->VerticalLayout());

        // Modules
        NSMenuItem* modRoot = [[NSMenuItem alloc] initWithTitle:@":: Modules" action:nil keyEquivalent:@""];
        NSMenu* modSub = [[NSMenu alloc] initWithTitle:@":: Modules"];
        for (int id = 1; id <= 6; ++id) {
            NSString* nm = [NSString stringWithFormat:@":: %s", VisualizerEngine::ModuleName(id)];
            addItem(modSub, nm, 1200 + id, engine_->ModuleActive(id));
        }
        [modRoot setSubmenu:modSub];
        [menu addItem:modRoot];

        // Symbiote Style
        NSMenuItem* symRoot = [[NSMenuItem alloc] initWithTitle:@":: Symbiote Style" action:nil keyEquivalent:@""];
        NSMenu* symSub = [[NSMenu alloc] initWithTitle:@":: Symbiote Style"];
        addItem(symSub, @":: Living Fluid", 1006, engine_->SymbioteStyle() == "living_fluid");
        addItem(symSub, @":: Original", 1007, engine_->SymbioteStyle() == "original");
        [symRoot setSubmenu:symSub];
        [menu addItem:symRoot];

        // LUFS Reset
        NSMenuItem* lufsRoot = [[NSMenuItem alloc] initWithTitle:@":: LUFS Reset" action:nil keyEquivalent:@""];
        NSMenu* lufsSub = [[NSMenu alloc] initWithTitle:@":: LUFS Reset"];
        addItem(lufsSub, @":: Threshold Reset", 1008, engine_->LufsResetThresholdEnabled());
        static constexpr int kThreshOpts[] = {-70, -60, -50, -40};
        for (int i = 0; i < 4; ++i) {
            addItem(lufsSub, [NSString stringWithFormat:@"::   Threshold: %d dB", kThreshOpts[i]], 1300 + i,
                    std::lround(engine_->LufsResetThresholdValue()) == kThreshOpts[i]);
        }
        [lufsSub addItem:[NSMenuItem separatorItem]];
        addItem(lufsSub, @":: When not playing", 1009, engine_->LufsResetNotPlaying());
        addItem(lufsSub, @":: When cursor moves", 1010, engine_->LufsResetCursorMoved());
        addItem(lufsSub, @":: When no item at cursor", 1011, engine_->LufsResetNoItem());
        [lufsRoot setSubmenu:lufsSub];
        [menu addItem:lufsRoot];

        // Target FPS
        NSMenuItem* fpsRoot = [[NSMenuItem alloc] initWithTitle:@":: Target FPS" action:nil keyEquivalent:@""];
        NSMenu* fpsSub = [[NSMenu alloc] initWithTitle:@":: Target FPS"];
        static constexpr int kFpsOpts[] = {120, 60, 30, 15, 10, 6, 5};
        for (int i = 0; i < 7; ++i) {
            addItem(fpsSub, [NSString stringWithFormat:@":: %d FPS", kFpsOpts[i]], 1100 + i,
                    engine_->TargetFps() == kFpsOpts[i]);
        }
        [fpsRoot setSubmenu:fpsSub];
        [menu addItem:fpsRoot];

        // Zone 3: Tool Setup & Utilities
        [menu addItem:[NSMenuItem separatorItem]];
        addItem(menu, @":: Open Visualizer Editor", 1002, false);
        addItem(menu, @":: Add JKK Monitor...", 1004, false);

        // Zone 4: Window & App Management (always at bottom)
        [menu addItem:[NSMenuItem separatorItem]];
        addItem(menu, IsDocked() ? @":: Undock window" : @":: Dock window", 1003, false);
        addItem(menu, @":: Use Native Engine", 1012, true);
        return menu;
    }

    void OnMenuCommand(NSInteger tag) {
        if (!engine_) return;
        static constexpr int kFpsOpts[] = {120, 60, 30, 15, 10, 6, 5};
        static constexpr int kThreshOpts[] = {-70, -60, -50, -40};
        if (tag == 1001) engine_->ToggleVerticalLayout();
        else if (tag == 1002) QueueAction("open_editor");
        else if (tag == 1003) ToggleDock();
        else if (tag == 1004) QueueAction("add_monitor");
        else if (tag == 1012) {
            SetExtState("JKK_Visualizer", "UseNativeEngine", "0", true);
            QueueAction("switch_legacy");
        }
        else if (tag == 1006) engine_->SetSymbioteStyle("living_fluid");
        else if (tag == 1007) engine_->SetSymbioteStyle("original");
        else if (tag == 1008) engine_->ToggleLufsResetThreshold();
        else if (tag == 1009) engine_->ToggleLufsResetNotPlaying();
        else if (tag == 1010) engine_->ToggleLufsResetCursorMoved();
        else if (tag == 1011) engine_->ToggleLufsResetNoItem();
        else if (tag >= 1100 && tag < 1107) {
            engine_->SetTargetFps(kFpsOpts[tag - 1100]);
            target_fps_atomic_.store(engine_->TargetFps(), std::memory_order_relaxed);
        } else if (tag >= 1201 && tag <= 1206) {
            engine_->ToggleModule(static_cast<int>(tag - 1200));
        } else if (tag >= 1300 && tag < 1304) {
            engine_->SetLufsResetThresholdValue(static_cast<double>(kThreshOpts[tag - 1300]));
        }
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
        if (!view_ || !api_.DockIsChildOfDock) return false;
        return api_.DockIsChildOfDock((__bridge JKK_HWND)view_, nullptr) >= 0;
    }

    void RequestToggleDock() override {
        ToggleDock();
    }

    void QueueAction(const std::string& action) override {
        std::lock_guard<std::mutex> lk(action_mu_);
        actions_.push_back(action);
    }

private:
    bool IsRectVisibleOnScreen(double x, double y, double w, double h) const {
        return jkk_common::IsRectVisibleOnScreen(x, y, w, h);
    }

    void EnsureVisibleRect(double& x, double& y, double& w, double& h, bool has_saved_rect) const {
        jkk_common::EnsureVisibleRect(x, y, w, h, has_saved_rect);
    }

    bool ParseSavedRect(double& x, double& y, double& w, double& h) {
        return jkk_common::ParseRectString(GetExtState(kSection, "NativeRect"), x, y, w, h);
    }

    void SaveFloatingRect() {
        if (!window_ || IsDocked()) return;
        NSRect r = [window_ frame];
        if (jkk_common::IsRectVisibleOnScreen(r.origin.x, r.origin.y, r.size.width, r.size.height)) {
            SetExtState(kSection, "NativeRect",
                        jkk_common::FormatRectString(r.origin.x, r.origin.y, r.size.width, r.size.height).c_str(),
                        true);
        }
    }

    void SaveWindowPlacement() {
        bool docked = IsDocked();
        SetExtState(kSection, "NativeDock", docked ? "1" : "0", true);
        if (!docked) SaveFloatingRect();
    }

    static CVReturn DisplayLinkCallback(CVDisplayLinkRef, const CVTimeStamp*, const CVTimeStamp*,
                                        CVOptionFlags, CVOptionFlags*, void* ctx) {
        auto* self = static_cast<MacHost*>(ctx);
        if (self) self->OnDisplayLinkTick();
        return kCVReturnSuccess;
    }

    void OnDisplayLinkTick() {
        if (!link_running_.load(std::memory_order_relaxed)) return;
        double now = CACurrentMediaTime();
        int fps = std::clamp(target_fps_atomic_.load(std::memory_order_relaxed), 5, 240);
        double min_dt = (1.0 / static_cast<double>(fps)) - 0.0015;
        if (now - last_dispatch_ < min_dt) return;
        last_dispatch_ = now;

        if (!tick_pending_.exchange(true, std::memory_order_acq_rel)) {
            dispatch_async(dispatch_get_main_queue(), ^{
                this->tick_pending_.store(false, std::memory_order_release);
                if (this->is_open_ && this->view_) {
                    NSWindow* w = [this->view_ window];
                    if (w && ([w isMiniaturized] || ![w isVisible] || [this->view_ isHiddenOrHasHiddenAncestor])) {
                        this->profiler_.Record(*this, 0.0, this->TimePrecise(), false);
                    } else {
                        [this->view_ setNeedsDisplay:YES];
                    }
                }
            });
        }
    }

    void StartDisplayLink() {
        StopDisplayLink();
        link_running_.store(true);
        tick_pending_.store(false);
        last_dispatch_ = 0.0;
        if (CVDisplayLinkCreateWithActiveCGDisplays(&display_link_) == kCVReturnSuccess && display_link_) {
            CVDisplayLinkSetOutputCallback(display_link_, &MacHost::DisplayLinkCallback, this);
            CVDisplayLinkStart(display_link_);
        }
    }

    void StopDisplayLink() {
        link_running_.store(false);
        if (display_link_) {
            CVDisplayLinkStop(display_link_);
            CVDisplayLinkRelease(display_link_);
            display_link_ = nullptr;
        }
        tick_pending_.store(false);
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

    ReaperApi api_{};
    NSWindow* window_ = nil;
    JKKVisualizerView* view_ = nil;
    bool is_open_ = false;
    bool audio_hook_active_ = false;

    std::string base_font_;
    std::string lufs_font_;
    bool lufs_force_inf_ = false;

    std::vector<double> bus_;
    AudioEngine audio_;
    audio_hook_register_t audio_hook_{};
    std::atomic<uint64_t> audio_blocks_{0};
    std::atomic<int> last_out_nch_{0};
    std::atomic<int> active_out_pair_{0};

    CGPainter painter_;
    std::unique_ptr<VisualizerEngine> engine_;
    ProfilerReporter profiler_;
    InputState input_{};

    CVDisplayLinkRef display_link_ = nullptr;
    std::atomic<bool> link_running_{false};
    std::atomic<bool> tick_pending_{false};
    std::atomic<int> target_fps_atomic_{60};
    double last_dispatch_ = 0.0;

    std::mutex action_mu_;
    std::deque<std::string> actions_;
};

namespace {
MacHost g_host;

void OnReaperAudioBuffer(bool isPost, int len, double srate, audio_hook_register_t* reg) {
    if (!isPost || !reg || !reg->GetBuffer || len <= 0) return;
    g_host.OnAudioBlock(len, srate, reg);
}
} // namespace

void MacHost::RegisterAudioHook() {
    // INTENTIONAL ARCHITECTURE: JKK_Visualizer receives audio exclusively from
    // JS: JKK Monitor JSFX via JKK_Visualizer_PushMonitorAudio (never Audio_RegHardwareHook).
    audio_.ResetAnalysis(bus_);
    audio_blocks_.store(0, std::memory_order_relaxed);
}

void Init(const ReaperApi& api, JKK_HINSTANCE) {
    g_host.Init(api);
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

@implementation JKKVisualizerView

- (instancetype)initWithHost:(jkk_vis::host::MacHost*)host frame:(NSRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _host = host;
    }
    return self;
}

- (BOOL)isFlipped { return YES; }
- (BOOL)isOpaque { return YES; }
- (BOOL)acceptsFirstResponder { return YES; }

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_tracking) [self removeTrackingArea:_tracking];
    NSTrackingAreaOptions opts = NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited |
                                 NSTrackingActiveAlways | NSTrackingInVisibleRect;
    _tracking = [[NSTrackingArea alloc] initWithRect:self.bounds options:opts owner:self userInfo:nil];
    [self addTrackingArea:_tracking];
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    if (!_host) return;
    CGContextRef ctx = [[NSGraphicsContext currentContext] CGContext];
    NSRect b = self.bounds;
    _host->OnDraw(ctx, static_cast<float>(b.size.width), static_cast<float>(b.size.height));
}

- (void)mouseEntered:(NSEvent*)e {
    if (!_host) return;
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    _host->OnMouseMove(static_cast<float>(p.x), static_cast<float>(p.y), true);
}

- (void)mouseMoved:(NSEvent*)e {
    if (!_host) return;
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    _host->OnMouseMove(static_cast<float>(p.x), static_cast<float>(p.y), true);
}

- (void)mouseExited:(NSEvent*)e {
    (void)e;
    if (!_host) return;
    _host->OnMouseMove(-1e6f, -1e6f, false);
}

- (void)mouseDown:(NSEvent*)e {
    if (!_host) return;
    [[self window] makeFirstResponder:self];
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    _host->OnLeftButton(true, static_cast<float>(p.x), static_cast<float>(p.y));
}

- (void)mouseDragged:(NSEvent*)e {
    if (!_host) return;
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    _host->OnMouseMove(static_cast<float>(p.x), static_cast<float>(p.y), true);
}

- (void)mouseUp:(NSEvent*)e {
    if (!_host) return;
    NSPoint p = [self convertPoint:e.locationInWindow fromView:nil];
    _host->OnLeftButton(false, static_cast<float>(p.x), static_cast<float>(p.y));
}

- (void)otherMouseDown:(NSEvent*)e {
    if (!_host) return;
    if (e.buttonNumber == 2) _host->OnMiddleClick();
}

- (void)scrollWheel:(NSEvent*)e {
    if (!_host) return;
    double dy = e.hasPreciseScrollingDeltas ? (e.scrollingDeltaY * 0.1) : e.scrollingDeltaY;
    _host->OnScroll(static_cast<float>(dy));
}

- (void)rightMouseUp:(NSEvent*)e {
    if (!_host) return;
    NSMenu* m = _host->BuildContextMenu(self);
    if (m) [NSMenu popUpContextMenu:m withEvent:e forView:self];
}

- (void)onMenuCommand:(id)sender {
    if (!_host) return;
    if ([sender isKindOfClass:[NSMenuItem class]]) {
        _host->OnMenuCommand([(NSMenuItem*)sender tag]);
    }
}

- (void)keyDown:(NSEvent*)e {
    if (!_host) return;
    _host->OnKeyDown(e.keyCode);
}

- (BOOL)windowShouldClose:(NSWindow*)sender {
    (void)sender;
    if (_host) _host->Close();
    return NO;
}

@end
#endif
