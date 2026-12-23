# JKK_Visualizer
**A Professional Audio Analysis Toolkit for REAPER**

저는 게임 사운드 디자이너 김준기(Junki Kim)입니다. 
이 스크립트는 REAPER 전용 오디오 시각화 도구입니다. 저는 전문 프로그래머가 아니기 때문에 오류와 버그의 수정에 확신을 드릴 순 없습니다... 그래도 혹여 개선사항이 있다면 언제든지 저에게 메일을 보내주세요!

I am **Junki Kim**, a game sound designer. This script is a dedicated audio visualization tool for REAPER. As I am not a professional programmer, I may not be perfect at fixing every error or bug, but I am always open to feedback! If you have any suggestions or improvements, please feel free to email me.

- Contact: junkikim.sound@gmail.com
---

## ⚙️ 1. Installation
JKK_Visualizer 2.0 requires a current REAPER build and ReaImGui 0.10 or newer. It runs independently of JKK Shared and JKK ReaTools.
1. **Install [ReaPack](https://reapack.com/)**
   The easiest and safest way to install ReaImGui is through [**ReaPack**](https://reapack.com/). Please refer to [the ReaPack websit](https://reapack.com/) for the installation guide. Once installed, you will see an **Extensions → ReaPack** menu in REAPER's top menu bar.
2. **Install ReaImGui**
    1. Navigate to **Extensions → ReaPack → Browse Packages**.
    2. Search for `ReaImGui`. (If it doesn't appear, follow the guide at [**this site**](https://github.com/cfillion/reaimgui))
    3. Right-click the **ReaImGui / Extensions** package and select **Install**.
    4. Click **Apply** in the bottom right corner.
    5. Restart REAPER after the installation is complete.
3. Verify ReaImGui Installation
    1. Open REAPER’s Action List (Shortcut: `?`).
    2. Search for `ImGui`. If you see a script named **ReaImGui: Demo.lua**, the installation was successful.
4. Import JKK_Visualizer Repository

      <img width="383" height="140" alt="Screenshot 2025-12-30 at 23 00 01" src="https://github.com/user-attachments/assets/3a56e62d-a18f-4477-aaa5-163f6f32048d" />
      
    1. Go to Extensions → ReaPack → Manage repositories.       
    2. Select Import/export... → Import repositories.
    3. Enter the following URL and click OK: 
       > `https://raw.githubusercontent.com/junkikim-sound/JKK_Visualizer/master/index.xml`
        <img width="490" height="171" alt="Screenshot 2026-01-17 at 16 06 25" src="https://github.com/user-attachments/assets/a01b1d18-7e06-4635-8c12-df5c3fb95ee7" />
    4. Install the **JKK_Visualizer** package (and optionally **JKK Visualizer (Engine)** for 60/120 FPS native C++ rendering — restart REAPER after installing the engine). Upgrade **JKK_Visualizer Editor** too if you use its separate action or keyboard shortcut.
    5. Run **JKK_Visualizer** from the Actions list. Right-click the Visualizer and choose **Add JKK Visualizer...** to add its analysis effect to Monitoring FX.
    6. Play audio. To edit colors and presets, choose **Open Visualizer Editor** from the context menu or run the separate Editor action.

An existing JKK_Visualizer instance on the Master Track can stay in place. The Visualizer checks for it before adding a Monitoring FX instance. If you are upgrading from the earlier window, you may need to set its dock position again.

The header settings button or docked context menu opens **View Size**. When a newer release is available, a red dot appears by the floating title or an update notice appears in the dock. Hover to read the changelog or click to browse the package in ReaPack.

---
## 🚀 2. Introduction

Previous version preview

<img width="1280" height="720" alt="sdfsdfsdfsdf37_1_1" src="https://github.com/user-attachments/assets/df68aac2-985f-4de5-a8d3-5fa6b47da96d" />

### Key Features
- **Multi-Module Interface**: Monitor LUFS, Goniometer, Symbiote, Scope, Spectrum, and Spectrogram together. Click the LUFS module to reset its readings.
- **Dynamic Symbiote**: Choose Original or Living Fluid for the Symbiote visualization.
- **Customizable Order**: Drag modules to reorder or resize them. Use the mouse wheel for gain and the Editor for presets, colors, and response.
- **Global Speed Control**: Set Attack and Release in the built-in Editor.

### Technical Details
- Language: Lua 
- Library: REAPER / ReaImGui 0.10+
- Engine: JSFX-to-Lua Data Streaming via gmem 
- Optimization: Optimized for low CPU usage even at a smooth 30FPS

---
## 📑 3. Update Log
### v1.0.2 (Feb 22, 2026)
- Added **Mouse Click-to-Freeze** on Spectrum.
- Fixed sample rate indexing bug (Now shows full Nyquist range instead of 12kHz cap).
### v1.0.3 (Feb 23, 2026)
- Smoother curves in low-end & clearer rendering in high-end.
### v1.0.4 (Feb 27, 2026)
- Fixed an issue where the goniometer's L/R orientation was reversed.
### v1.0.5 (Mar 05, 2026)
- Added support for Spacebar (Play/Stop) transport control within the visualizer window.
### v1.2.0 (Apr 12, 2026, plz restart .jsfx)
- Added Smooth Spectrogram Module.
- Independent Module Gain Control: Sensitivity for Gonio, Symbiote, Scope, and Spectrum/Waterfall can now be adjusted individually within the editor.
### v1.2.6 (Apr 18, 2026)
- Added Spectrogram FREEZE feature.
- CPU optimization.
### v1.5.0 (Sep 26, 2026, contributed by [tobokegao](https://github.com/tobokegao))
- Performance
   - Editor save optimization, Target FPS setting, Low CPU Mode
- LUFS & Font
   - Two-column Momentary and Short-term LUFS separation, LUFS value size control, Goniometer improvements
- Layout & Dock
   - Vertical layout addition, drag-to-resize and drag-to-reorder modules, dock position memory

### v2.0.11 (Dec 23, 2026)
- Synced Standalone JKK_Visualizer with the latest JKK_ReaTools v2.0.11 codebase.
- Added optional **JKK Visualizer (Engine)** native C++ REAPER extension (Windows x64 Direct2D / macOS Universal CoreGraphics + CVDisplayLink) for true **60 / 120 FPS** rendering outside REAPER's 30 Hz ReaScript limit.
- Added **OS Loopback (External Audio)** support on Windows (via the Native Engine right-click menu) so you can visualize external system audio outside REAPER.
- Added live engine switching (**New Engine** in Visualizer Editor) with automatic fallback to the 30 FPS ReaImGui renderer when the extension is not installed.
- Updated canvas, Living Fluid Symbiote rendering, submenu context menus (Target FPS, LUFS Auto-Reset), and JSFX slider/gmem mapping.

### v2.0.0 (Dec 5, 2026)
- Rebuilt the standalone Visualizer with ReaImGui 0.10+, improved docking, and a View Size control. JKK Shared is no longer required.
- Added the built-in Visualizer Editor for colors, fonts, and presets. The separate Editor action still opens the editor.
- Brought over the latest ReaTools waveform, spectrum, and spectrogram rendering and added Living Fluid as a Symbiote mode.
- Updated the standalone monitoring JSFX and corrected the mapping between the Scope and Symbiote gain controls and their FX sliders.
- Added automatic checks for new releases, with a red dot, changelog preview, and a link to the package in ReaPack.
- Kept compatible v1.x settings. After upgrading, you may need to set the dock position again.

---
## 🌊 About the Author
Junki Kim Game Sound Designer Specializing in game audio implementation and REAPER workflow optimization.
