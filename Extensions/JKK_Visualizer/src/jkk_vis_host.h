#pragma once
// =====================================================================
// jkk_vis_host.h - Platform host interface implemented by
// jkk_vis_win.cpp (Windows Direct2D/DirectWrite) and
// jkk_vis_mac.mm (macOS Cocoa/CoreGraphics/CVDisplayLink).
// =====================================================================

#include "jkk_vis_reaper.h"

namespace jkk_vis {
namespace host {

void Init(const ReaperApi& api, JKK_HINSTANCE hinst);
void Shutdown();

bool Open();
void Close();
bool IsOpen();
void ToggleDock();

void SetFonts(const char* base_font, const char* lufs_font);
void SetLufsForceInf(bool force_inf);
void SetParam(int slot, double value);

bool PollAction(char* out_buf, int out_sz);
void PushMonitorAudio(const double* interleaved_lr, int frames, double srate);
bool GetStats(char* out_buf, int out_sz);

} // namespace host
} // namespace jkk_vis
