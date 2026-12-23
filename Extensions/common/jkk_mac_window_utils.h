#pragma once

// =====================================================================
// jkk_mac_window_utils.h - Shared macOS Cocoa multi-monitor visibility
// and placement clamping utilities for JKK native REAPER extensions
// (JKK_Capture, JKK_Visualizer, etc.).
// =====================================================================

#ifdef __APPLE__

#import <Cocoa/Cocoa.h>
#include <algorithm>
#include "jkk_rect_parse.h"

namespace jkk_common {

inline bool IsRectVisibleOnScreen(double x, double y, double w, double h) {
    if (w < 160.0 || h < 80.0) return false;
    double title_h = std::min(h, 48.0);
    NSRect title_rc = NSMakeRect(x, y + h - title_h, w, title_h);
    for (NSScreen* scr in [NSScreen screens]) {
        NSRect vf = [scr visibleFrame];
        NSRect inter = NSIntersectionRect(title_rc, vf);
        if (!NSIsEmptyRect(inter) &&
            inter.size.width >= std::min(w, 80.0) &&
            inter.size.height >= std::min(title_h, 24.0)) {
            return true;
        }
    }
    return false;
}

inline void EnsureVisibleRect(double& x, double& y, double& w, double& h,
                              bool has_saved_rect) {
    NSScreen* scr = [NSScreen mainScreen];
    if (!scr) {
        NSArray<NSScreen*>* all = [NSScreen screens];
        if (all.count > 0) scr = all[0];
    }
    NSRect vf = scr ? [scr visibleFrame] : NSMakeRect(0, 0, 1440, 900);
    double max_w = std::max(320.0, static_cast<double>(vf.size.width));
    double max_h = std::max(200.0, static_cast<double>(vf.size.height));
    w = std::clamp(w, 240.0, max_w);
    h = std::clamp(h, 120.0, max_h);
    if (has_saved_rect && IsRectVisibleOnScreen(x, y, w, h)) {
        return;
    }
    x = static_cast<double>(vf.origin.x) + (max_w - w) * 0.5;
    y = static_cast<double>(vf.origin.y) + (max_h - h) * 0.5;
}

}  // namespace jkk_common

#endif  // __APPLE__
