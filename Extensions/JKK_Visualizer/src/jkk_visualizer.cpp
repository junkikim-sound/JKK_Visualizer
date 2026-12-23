// =====================================================================
// jkk_visualizer.cpp - REAPER Extension entry point for JKK_Visualizer
//
// Exports ReaScript APIs (JKK_Visualizer_*) and registers a toggleable
// REAPER action so users can run JKK Visualizer at true 60 / 120 FPS
// outside REAPER's ~30 Hz defer()/timer ceiling.
// =====================================================================

#include "jkk_vis_reaper.h"
#include "jkk_vis_host.h"
#ifdef _WIN32
#include "../../common/jkk_wasapi_loopback.h"
#endif

#include <cstdio>
#include <cstring>
#include <mutex>
#include <vector>

namespace {

ReaperApi g_api;
// Toggle action is intentionally hidden from REAPER Action List;
// users launch via JKK_Visualizer.lua and switch engines from the context menu.

// ---------------------------------------------------------------------
// Exported ReaScript C functions
// ---------------------------------------------------------------------
const char* API_JKK_Visualizer_Version() {
    return "1.0.11";
}

bool API_JKK_Visualizer_Open() {
    return jkk_vis::host::Open();
}

void API_JKK_Visualizer_Close() {
    jkk_vis::host::Close();
}

bool API_JKK_Visualizer_IsOpen() {
    return jkk_vis::host::IsOpen();
}

void API_JKK_Visualizer_ToggleDock() {
    jkk_vis::host::ToggleDock();
}

void API_JKK_Visualizer_SetFonts(const char* base_font, const char* lufs_font) {
    jkk_vis::host::SetFonts(base_font ? base_font : "", lufs_font ? lufs_font : "");
}

void API_JKK_Visualizer_SetLufsForceInf(bool force_inf) {
    jkk_vis::host::SetLufsForceInf(force_inf);
}

void API_JKK_Visualizer_SetParam(int slot, double value) {
    jkk_vis::host::SetParam(slot, value);
}

bool API_JKK_Visualizer_PollAction(char* bufOut, int bufOut_sz) {
    return jkk_vis::host::PollAction(bufOut, bufOut_sz);
}

void API_JKK_Visualizer_PushMonitorAudio(ReaperArray* interleaved_lr, int frames, double srate) {
    const double* data = nullptr;
    int safe_frames = 0;
    if (interleaved_lr && frames > 0) {
        int max_frames = static_cast<int>(interleaved_lr->size / 2u);
        safe_frames = (frames < max_frames) ? frames : max_frames;
        if (safe_frames > 0) data = interleaved_lr->data;
    }
    jkk_vis::host::PushMonitorAudio(data, safe_frames, srate);
}

bool API_JKK_Visualizer_GetStats(char* bufOut, int bufOut_sz) {
    return jkk_vis::host::GetStats(bufOut, bufOut_sz);
}

#ifdef _WIN32
jkk::standalone::WasapiLoopbackCapture g_loopback;
std::mutex g_lb_mutex;
std::vector<double> g_lb_buf;
double g_lb_srate = 48000.0;
constexpr size_t kMaxLbDoubles = 96000; // ~1s stereo @ 48kHz
#endif

bool API_JKK_Visualizer_SetLoopback(bool enable) {
#ifdef _WIN32
    if (!enable) {
        g_loopback.Stop();
        std::lock_guard<std::mutex> lk(g_lb_mutex);
        g_lb_buf.clear();
        return false;
    }
    if (g_loopback.IsRunning()) return true;
    return g_loopback.Start([](const double* lr, int frames, double srate) {
        if (!lr || frames <= 0) return;
        std::lock_guard<std::mutex> lk(g_lb_mutex);
        if (srate >= 8000.0 && srate <= 768000.0) g_lb_srate = srate;
        size_t n = static_cast<size_t>(frames) * 2u;
        if (g_lb_buf.size() + n > kMaxLbDoubles) {
            size_t drop = (g_lb_buf.size() + n) - kMaxLbDoubles;
            if (drop >= g_lb_buf.size()) g_lb_buf.clear();
            else g_lb_buf.erase(g_lb_buf.begin(), g_lb_buf.begin() + static_cast<ptrdiff_t>(drop));
        }
        g_lb_buf.insert(g_lb_buf.end(), lr, lr + n);
    }, false);
#else
    (void)enable;
    return false;
#endif
}

bool API_JKK_Visualizer_GetLoopback() {
#ifdef _WIN32
    return g_loopback.IsRunning();
#else
    return false;
#endif
}

int API_JKK_Visualizer_PumpLoopback() {
#ifdef _WIN32
    if (!g_loopback.IsRunning()) return 0;
    std::vector<double> tmp;
    double sr = 48000.0;
    {
        std::lock_guard<std::mutex> lk(g_lb_mutex);
        if (g_lb_buf.empty()) return 0;
        tmp.swap(g_lb_buf);
        sr = g_lb_srate;
    }
    int frames = static_cast<int>(tmp.size() / 2u);
    if (frames > 0) {
        jkk_vis::host::PushMonitorAudio(tmp.data(), frames, sr);
    }
    return frames;
#else
    return 0;
#endif
}

// ---------------------------------------------------------------------
// ReaScript APIvararg wrappers
// ---------------------------------------------------------------------
void* Vararg_Version(void**, int) {
    return const_cast<char*>(API_JKK_Visualizer_Version());
}

void* Vararg_Open(void**, int) {
    return reinterpret_cast<void*>(static_cast<intptr_t>(API_JKK_Visualizer_Open() ? 1 : 0));
}

void* Vararg_Close(void**, int) {
    API_JKK_Visualizer_Close();
    return nullptr;
}

void* Vararg_IsOpen(void**, int) {
    return reinterpret_cast<void*>(static_cast<intptr_t>(API_JKK_Visualizer_IsOpen() ? 1 : 0));
}

void* Vararg_ToggleDock(void**, int) {
    API_JKK_Visualizer_ToggleDock();
    return nullptr;
}

void* Vararg_SetFonts(void** arglist, int numparms) {
    const char* base = (numparms >= 1 && arglist[0]) ? reinterpret_cast<const char*>(arglist[0]) : "";
    const char* lufs = (numparms >= 2 && arglist[1]) ? reinterpret_cast<const char*>(arglist[1]) : "";
    API_JKK_Visualizer_SetFonts(base, lufs);
    return nullptr;
}

void* Vararg_SetLufsForceInf(void** arglist, int numparms) {
    bool v = (numparms >= 1) ? (reinterpret_cast<intptr_t>(arglist[0]) != 0) : false;
    API_JKK_Visualizer_SetLufsForceInf(v);
    return nullptr;
}

void* Vararg_SetParam(void** arglist, int numparms) {
    if (numparms < 2 || !arglist[1]) return nullptr;
    int slot = static_cast<int>(reinterpret_cast<intptr_t>(arglist[0]));
    // REAPER passes double arguments in APIvararg as pointer-to-double (double*)
    double val = *reinterpret_cast<const double*>(arglist[1]);
    API_JKK_Visualizer_SetParam(slot, val);
    return nullptr;
}

void* Vararg_PollAction(void** arglist, int numparms) {
    if (numparms < 2 || !arglist[0]) return nullptr;
    char* buf = reinterpret_cast<char*>(arglist[0]);
    int sz = static_cast<int>(reinterpret_cast<intptr_t>(arglist[1]));
    bool ok = API_JKK_Visualizer_PollAction(buf, sz);
    return reinterpret_cast<void*>(static_cast<intptr_t>(ok ? 1 : 0));
}

void* Vararg_PushMonitorAudio(void** arglist, int numparms) {
    if (numparms < 3 || !arglist[2]) return nullptr;
    auto* arr = reinterpret_cast<ReaperArray*>(arglist[0]);
    int frames = static_cast<int>(reinterpret_cast<intptr_t>(arglist[1]));
    double srate = *reinterpret_cast<const double*>(arglist[2]);
    API_JKK_Visualizer_PushMonitorAudio(arr, frames, srate);
    return nullptr;
}

void* Vararg_GetStats(void** arglist, int numparms) {
    if (numparms < 2 || !arglist[0]) return nullptr;
    char* buf = reinterpret_cast<char*>(arglist[0]);
    int sz = static_cast<int>(reinterpret_cast<intptr_t>(arglist[1]));
    bool ok = API_JKK_Visualizer_GetStats(buf, sz);
    return reinterpret_cast<void*>(static_cast<intptr_t>(ok ? 1 : 0));
}

void* Vararg_SetLoopback(void** arglist, int numparms) {
    bool en = (numparms >= 1) ? (reinterpret_cast<intptr_t>(arglist[0]) != 0) : false;
    bool ok = API_JKK_Visualizer_SetLoopback(en);
    return reinterpret_cast<void*>(static_cast<intptr_t>(ok ? 1 : 0));
}

void* Vararg_GetLoopback(void**, int) {
    return reinterpret_cast<void*>(static_cast<intptr_t>(API_JKK_Visualizer_GetLoopback() ? 1 : 0));
}

void* Vararg_PumpLoopback(void**, int) {
    return reinterpret_cast<void*>(static_cast<intptr_t>(API_JKK_Visualizer_PumpLoopback()));
}

struct ApiEntry {
    const char* name;
    void* func;
    void* vararg;
    const char* def;
};

const ApiEntry kApis[] = {
    {
        "JKK_Visualizer_Version",
        reinterpret_cast<void*>(&API_JKK_Visualizer_Version),
        reinterpret_cast<void*>(&Vararg_Version),
        "const char*\0\0\0Returns JKK Visualizer native extension version string.\0"
    },
    {
        "JKK_Visualizer_Open",
        reinterpret_cast<void*>(&API_JKK_Visualizer_Open),
        reinterpret_cast<void*>(&Vararg_Open),
        "bool\0\0\0Opens the native high-FPS JKK Visualizer window.\0"
    },
    {
        "JKK_Visualizer_Close",
        reinterpret_cast<void*>(&API_JKK_Visualizer_Close),
        reinterpret_cast<void*>(&Vararg_Close),
        "void\0\0\0Closes the native high-FPS JKK Visualizer window.\0"
    },
    {
        "JKK_Visualizer_IsOpen",
        reinterpret_cast<void*>(&API_JKK_Visualizer_IsOpen),
        reinterpret_cast<void*>(&Vararg_IsOpen),
        "bool\0\0\0Returns true while the native JKK Visualizer window is open.\0"
    },
    {
        "JKK_Visualizer_ToggleDock",
        reinterpret_cast<void*>(&API_JKK_Visualizer_ToggleDock),
        reinterpret_cast<void*>(&Vararg_ToggleDock),
        "void\0\0\0Toggles REAPER docker attachment for the native JKK Visualizer window.\0"
    },
    {
        "JKK_Visualizer_SetFonts",
        reinterpret_cast<void*>(&API_JKK_Visualizer_SetFonts),
        reinterpret_cast<void*>(&Vararg_SetFonts),
        "void\0const char*,const char*\0base_font,lufs_font\0Updates font families used by the native JKK Visualizer.\0"
    },
    {
        "JKK_Visualizer_SetLufsForceInf",
        reinterpret_cast<void*>(&API_JKK_Visualizer_SetLufsForceInf),
        reinterpret_cast<void*>(&Vararg_SetLufsForceInf),
        "void\0bool\0force_inf\0Forces LUFS display to -inf when no item exists under the playhead.\0"
    },
    {
        "JKK_Visualizer_SetParam",
        reinterpret_cast<void*>(&API_JKK_Visualizer_SetParam),
        reinterpret_cast<void*>(&Vararg_SetParam),
        "void\0int,double\0slot,value\0Updates a live theme/parameter slot in the native JKK Visualizer.\0"
    },
    {
        "JKK_Visualizer_PollAction",
        reinterpret_cast<void*>(&API_JKK_Visualizer_PollAction),
        reinterpret_cast<void*>(&Vararg_PollAction),
        "bool\0char*,int\0bufOut,bufOut_sz\0Pops the next pending UI action requested from the native context menu.\0"
    },
    {
        "JKK_Visualizer_PushMonitorAudio",
        reinterpret_cast<void*>(&API_JKK_Visualizer_PushMonitorAudio),
        reinterpret_cast<void*>(&Vararg_PushMonitorAudio),
        "void\0reaper_array*,int,double\0interleavedLR,frames,srate\0Feeds stereo samples from JKK Monitor gmem (prioritized over hardware hook).\0"
    },
    {
        "JKK_Visualizer_GetStats",
        reinterpret_cast<void*>(&API_JKK_Visualizer_GetStats),
        reinterpret_cast<void*>(&Vararg_GetStats),
        "bool\0char*,int\0bufOut,bufOut_sz\0Returns measured FPS, frame time, target FPS, and renderer backend.\0"
    },
    {
        "JKK_Visualizer_SetLoopback",
        reinterpret_cast<void*>(&API_JKK_Visualizer_SetLoopback),
        reinterpret_cast<void*>(&Vararg_SetLoopback),
        "bool\0bool\0enable\0Enables or disables optional Windows WASAPI Loopback input mode for external OS audio.\0"
    },
    {
        "JKK_Visualizer_GetLoopback",
        reinterpret_cast<void*>(&API_JKK_Visualizer_GetLoopback),
        reinterpret_cast<void*>(&Vararg_GetLoopback),
        "bool\0\0\0Returns true while optional Windows WASAPI Loopback input mode is running.\0"
    },
    {
        "JKK_Visualizer_PumpLoopback",
        reinterpret_cast<void*>(&API_JKK_Visualizer_PumpLoopback),
        reinterpret_cast<void*>(&Vararg_PumpLoopback),
        "int\0\0\0Drains queued WASAPI Loopback frames into the Visualizer engine on the UI thread.\0"
    },
};

void RegisterAllApis(reaper_plugin_info_t* rec, bool add) {
    char key[128];
    const char* prefix = add ? "" : "-";
    for (const auto& e : kApis) {
        std::snprintf(key, sizeof(key), "%sAPI_%s", prefix, e.name);
        rec->Register(key, add ? e.func : nullptr);
        std::snprintf(key, sizeof(key), "%sAPIvararg_%s", prefix, e.name);
        rec->Register(key, add ? e.vararg : nullptr);
        std::snprintf(key, sizeof(key), "%sAPIdef_%s", prefix, e.name);
        rec->Register(key, add ? const_cast<char*>(e.def) : nullptr);
    }
}

} // namespace

static int JkkVisualizerEntryImpl(JKK_HINSTANCE hInstance, reaper_plugin_info_t* rec) {
    if (!rec) {
#ifdef _WIN32
        g_loopback.Stop();
#endif
        jkk_vis::host::Shutdown();
        return 0;
    }
    if (rec->caller_version != REAPER_PLUGIN_VERSION) {
        return 0;
    }
    if (!g_api.Load(rec)) {
        return 0;
    }

    jkk_vis::host::Init(g_api, hInstance);
    RegisterAllApis(rec, true);

    // Hidden from REAPER Action List per design: users launch via JKK_Visualizer.lua
    // and switch engines via context menu (":: Use Native Engine").

    return 1;
}

#ifdef JKK_REATOOLS_UNIFIED
namespace jkk::modules {
bool InitVisualizer(JKK_HINSTANCE hInstance, reaper_plugin_info_t* rec) {
    return JkkVisualizerEntryImpl(hInstance, rec) != 0;
}
void ShutdownVisualizer() {
    jkk_vis::host::Shutdown();
}
} // namespace jkk::modules
#else
JKK_EXPORT int ReaperPluginEntry(JKK_HINSTANCE hInstance, reaper_plugin_info_t* rec) {
    return JkkVisualizerEntryImpl(hInstance, rec);
}
#endif
