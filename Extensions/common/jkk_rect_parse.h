#pragma once

// =====================================================================
// jkk_rect_parse.h - Portable C++17 rect string parsing & formatting
// shared across JKK native REAPER extensions (Windows & macOS).
// =====================================================================

#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <string>

namespace jkk_common {

inline bool ParseRectString(const std::string& s,
                            int& x, int& y, int& w, int& h,
                            int min_w = 160, int min_h = 80) {
    if (s.empty()) return false;
    const char* p = s.c_str();
    char* end = nullptr;
    long vals[4] = {0, 0, 0, 0};
    for (int i = 0; i < 4; ++i) {
        while (*p == ' ' || *p == '\t') ++p;
        vals[i] = std::strtol(p, &end, 10);
        if (end == p) return false;
        p = end;
        if (i < 3) {
            while (*p == ' ' || *p == '\t') ++p;
            if (*p != ',') return false;
            ++p;
        }
    }
    if (vals[2] < min_w || vals[3] < min_h) return false;
    x = static_cast<int>(vals[0]);
    y = static_cast<int>(vals[1]);
    w = static_cast<int>(vals[2]);
    h = static_cast<int>(vals[3]);
    return true;
}

inline bool ParseRectString(const std::string& s,
                            double& x, double& y, double& w, double& h,
                            double min_w = 160.0, double min_h = 80.0) {
    if (s.empty()) return false;
    const char* p = s.c_str();
    char* end = nullptr;
    double vals[4] = {0.0, 0.0, 0.0, 0.0};
    for (int i = 0; i < 4; ++i) {
        while (*p == ' ' || *p == '\t') ++p;
        vals[i] = std::strtod(p, &end);
        if (end == p || !std::isfinite(vals[i])) return false;
        p = end;
        if (i < 3) {
            while (*p == ' ' || *p == '\t') ++p;
            if (*p != ',') return false;
            ++p;
        }
    }
    if (vals[2] < min_w || vals[3] < min_h) return false;
    x = vals[0];
    y = vals[1];
    w = vals[2];
    h = vals[3];
    return true;
}

inline std::string FormatRectString(int x, int y, int w, int h) {
    char buf[96];
    std::snprintf(buf, sizeof(buf), "%d,%d,%d,%d", x, y, w, h);
    return std::string(buf);
}

inline std::string FormatRectString(double x, double y, double w, double h) {
    char buf[96];
    std::snprintf(buf, sizeof(buf), "%.0f,%.0f,%.0f,%.0f", x, y, w, h);
    return std::string(buf);
}

}  // namespace jkk_common
