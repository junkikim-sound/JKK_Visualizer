#pragma once
// =====================================================================
// Minimal REAPER plugin API declarations for reaper_jkk_visualizer.
// Zero dependency on the full WDL/REAPER SDK so MSVC & Clang build
// standalone on Windows x64 and macOS Universal (x86_64 + arm64).
// =====================================================================

#include <cstdint>
#include <type_traits>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#define JKK_EXPORT extern "C" __declspec(dllexport)
typedef HINSTANCE JKK_HINSTANCE;
typedef HWND JKK_HWND;
#else
#define JKK_EXPORT extern "C" __attribute__((visibility("default")))
typedef void* JKK_HINSTANCE;
typedef void* JKK_HWND;
#endif

#define REAPER_PLUGIN_VERSION 0x20E

typedef double ReaSample;

struct ReaperArray {
    unsigned int size;
    unsigned int alloc;
    double data[1];
};

struct reaper_plugin_info_t {
    int caller_version;
    JKK_HWND hwnd_main;
    int (*Register)(const char* name, void* infostruct);
    void* (*GetFunc)(const char* name);
};

struct gaccel_register_t {
#ifdef _WIN32
    ACCEL accel;
#else
    struct {
        uint8_t fVirt;
        uint16_t key;
        uint16_t cmd;
    } accel;
#endif
    const char* desc;
};

struct audio_hook_register_t {
    void (*OnAudioBuffer)(bool isPost, int len, double srate, audio_hook_register_t* reg);
    void* userdata1;
    void* userdata2;
    int input_nch;
    int output_nch;
    ReaSample* (*GetBuffer)(bool isOutput, int idx);
};

struct ReaperApi {
    JKK_HWND hwnd_main = nullptr;
    int (*Register)(const char* name, void* infostruct) = nullptr;
    void* (*GetFunc)(const char* name) = nullptr;

    const char* (*GetExtState)(const char* section, const char* key) = nullptr;
    void (*SetExtState)(const char* section, const char* key, const char* value, bool persist) = nullptr;
    void (*DeleteExtState)(const char* section, const char* key, bool persist) = nullptr;
    bool (*HasExtState)(const char* section, const char* key) = nullptr;

    double (*time_precise)() = nullptr;
    void (*Main_OnCommand)(int command, int flag) = nullptr;
    int (*GetPlayState)() = nullptr;
    double (*GetCursorPosition)() = nullptr;

    int (*Audio_RegHardwareHook)(bool isAdd, audio_hook_register_t* reg) = nullptr;

    void (*DockWindowAddEx)(JKK_HWND hwnd, const char* name, const char* identstr, bool allowShow) = nullptr;
    void (*DockWindowRemove)(JKK_HWND hwnd) = nullptr;
    void (*DockWindowRefresh)() = nullptr;
    void (*DockWindowRefreshForHWND)(JKK_HWND hwnd) = nullptr;
    void (*DockWindowActivate)(JKK_HWND hwnd) = nullptr;
    int (*DockIsChildOfDock)(JKK_HWND hwnd, bool* isFloatingDockerOut) = nullptr;

    bool Load(reaper_plugin_info_t* rec) {
        if (!rec || !rec->GetFunc || !rec->Register) return false;
        hwnd_main = rec->hwnd_main;
        Register = rec->Register;
        GetFunc = rec->GetFunc;

        auto load = [&](auto& fn, const char* name) {
            fn = reinterpret_cast<std::remove_reference_t<decltype(fn)>>(rec->GetFunc(name));
        };

        load(GetExtState, "GetExtState");
        load(SetExtState, "SetExtState");
        load(DeleteExtState, "DeleteExtState");
        load(HasExtState, "HasExtState");
        load(time_precise, "time_precise");
        load(Main_OnCommand, "Main_OnCommand");
        load(GetPlayState, "GetPlayState");
        load(GetCursorPosition, "GetCursorPosition");
        load(Audio_RegHardwareHook, "Audio_RegHardwareHook");
        load(DockWindowAddEx, "DockWindowAddEx");
        load(DockWindowRemove, "DockWindowRemove");
        load(DockWindowRefresh, "DockWindowRefresh");
        load(DockWindowRefreshForHWND, "DockWindowRefreshForHWND");
        load(DockWindowActivate, "DockWindowActivate");
        load(DockIsChildOfDock, "DockIsChildOfDock");

        return GetExtState && SetExtState && time_precise;
    }
};
