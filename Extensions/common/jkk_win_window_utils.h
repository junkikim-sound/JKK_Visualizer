#pragma once

// =====================================================================
// jkk_win_window_utils.h - Shared Win32 multi-monitor visibility,
// placement clamping, and off-screen undock recovery utilities for
// JKK native REAPER extensions (JKK_Capture, JKK_Visualizer, etc.).
// =====================================================================

#ifdef _WIN32

#include <windows.h>
#include <algorithm>
#include "jkk_rect_parse.h"

namespace jkk_common {

inline RECT GetFallbackWorkArea(HWND hwnd_main) {
    HMONITOR mon = nullptr;
    if (hwnd_main && IsWindow(hwnd_main)) {
        mon = MonitorFromWindow(hwnd_main, MONITOR_DEFAULTTONEAREST);
    }
    if (!mon) {
        POINT pt{0, 0};
        mon = MonitorFromPoint(pt, MONITOR_DEFAULTTOPRIMARY);
    }
    MONITORINFO mi{};
    mi.cbSize = sizeof(mi);
    if (mon && GetMonitorInfoW(mon, &mi)) {
        return mi.rcWork;
    }
    RECT fallback{0, 0, std::max(800, GetSystemMetrics(SM_CXSCREEN)),
                  std::max(600, GetSystemMetrics(SM_CYSCREEN))};
    return fallback;
}

inline bool IsRectVisibleOnScreen(int x, int y, int w, int h) {
    if (w < 160 || h < 80 || x <= -30000 || y <= -30000) return false;
    RECT title_rc{x, y, x + w, y + std::min(h, 48)};
    HMONITOR mon = MonitorFromRect(&title_rc, MONITOR_DEFAULTTONULL);
    if (!mon) return false;
    MONITORINFO mi{};
    mi.cbSize = sizeof(mi);
    if (!GetMonitorInfoW(mon, &mi)) return false;
    RECT inter{};
    if (!IntersectRect(&inter, &title_rc, &mi.rcWork)) return false;
    int vis_w = static_cast<int>(inter.right - inter.left);
    int vis_h = static_cast<int>(inter.bottom - inter.top);
    return vis_w >= std::min(w, 80) && vis_h >= std::min(std::min(h, 48), 24);
}

inline bool IsRectVisibleOnScreen(const RECT& r) {
    return IsRectVisibleOnScreen(
        static_cast<int>(r.left),
        static_cast<int>(r.top),
        static_cast<int>(r.right - r.left),
        static_cast<int>(r.bottom - r.top));
}

inline void EnsureVisibleRect(HWND hwnd_main,
                              int& x, int& y, int& w, int& h,
                              bool has_saved_rect) {
    RECT work = GetFallbackWorkArea(hwnd_main);
    int work_w = std::max(320, static_cast<int>(work.right - work.left));
    int work_h = std::max(200, static_cast<int>(work.bottom - work.top));
    w = std::clamp(w, 240, work_w);
    h = std::clamp(h, 120, work_h);
    if (has_saved_rect && IsRectVisibleOnScreen(x, y, w, h)) {
        return;
    }
    x = static_cast<int>(work.left) + (work_w - w) / 2;
    y = static_cast<int>(work.top) + (work_h - h) / 2;
}

// Checks whether a freshly undocked window landed off-screen; if so,
// repositions it to the center of the active monitor and returns true.
inline bool RecoverOffscreenUndock(HWND hwnd, HWND hwnd_main,
                                   int default_w, int default_h) {
    if (!hwnd || !IsWindow(hwnd)) return false;
    RECT wrc{};
    const bool have_rect = GetWindowRect(hwnd, &wrc) != 0;
    if (!have_rect || !IsRectVisibleOnScreen(wrc)) {
        int rx = 0, ry = 0, rw = default_w, rh = default_h;
        EnsureVisibleRect(hwnd_main, rx, ry, rw, rh, false);
        SetWindowPos(hwnd, HWND_TOP, rx, ry, rw, rh, SWP_FRAMECHANGED | SWP_SHOWWINDOW);
        ShowWindow(hwnd, SW_SHOWNORMAL);
        return true;
    }
    return false;
}

}  // namespace jkk_common

#endif  // _WIN32
