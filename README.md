# macIV: Grand Theft Auto IV for macOS (Apple Silicon Native Port)

**GTA IV, native on Apple Silicon.** A build that translates the game's original x86 code
statically to ARM64 and renders directly through **Apple Metal**. Runs fluidly at **100+ FPS** with
native **Retina** and ultrawide resolutions, supports modern game controllers, activates macOS
**Game Mode** automatically, and integrates over 100 physics, timing, and visual fixes from
FusionFix and ZolikaPatch. One command turns your own copy of the game (PC v1.0.8.0) into a
ready-to-play `Grand Theft Auto IV.app`. No Wine, CrossOver, or virtual machines needed.

This repository hosts the **launcher, installer, and build tools only** — there are no proprietary game assets distributed here.

> 💡 **Works directly with Steam Complete Edition or classic v1.0.8.0!**
> You do **not** need to manually downgrade your game. If you point the installer to your modern Steam Complete Edition folder (`v1.2.0.x`), it automatically applies a clean v1.0.8.0 compatibility patch during the build process while preserving all your Complete Edition assets, radio stations, and *Episodes from Liberty City* (*The Lost and Damned* & *The Ballad of Gay Tony*) DLCs.

---

## Quick Install

**You need:** an Apple Silicon Mac (M1, M2, M3, M4 or newer) running macOS 14 (Sonoma) or later with the free Apple Command Line Tools (`xcode-select --install`), and your own copy of **Grand Theft Auto IV for PC (Steam Complete Edition or v1.0.8.0)** — the folder containing `GTAIV.exe`, `pc/`, and `common/`.

### 1. Run the one-liner in Terminal

Open **Terminal** (`Cmd+Space`, type `Terminal`, press Enter), paste this line and press Enter:

```sh
curl -fsSL https://raw.githubusercontent.com/tanmayisdumb/macIV/main/quick-install.sh | bash
```

It automatically finds your game files (Steam install, existing app, or any GTA IV folder in `~/Downloads`), compiles the native Metal engine for your Apple Silicon Mac, configures display preferences, and bakes **Grand Theft Auto IV.app** directly into your Downloads folder.

### 2. Play

When Finder opens, **drag Grand Theft Auto IV into Applications** — or just double-click it to play right away!

---

## 📱 Exporting `.ipa` for iPhone & iPad

You can also export a sideloadable **`Grand Theft Auto IV.ipa`** for iPhone and iPad (iOS/iPadOS 17+) from your Mac by adding `--ipa` to the end of the one-line command:

```sh
curl -fsSL https://raw.githubusercontent.com/tanmayisdumb/macIV/main/quick-install.sh | bash -s -- --ipa
```

> 🎮 **Controller or Keyboard/Mouse Required — No On-Screen Touch HUD:**
> There is **no on-screen touch HUD** in the exported iPhone/iPad build. You **must** connect a game controller (DualSense, Xbox, MFi, etc.) or a keyboard and mouse setup to play on iPhones and iPads.

**Requirements & How It Works:**
- **Mac Requirements:** Requires full **Xcode** (with the iOS SDK) installed on your Mac, plus `cmake`, `ninja`, `pkg-config`, `glslang`, and `spirv-cross` (the installer automatically installs missing CLI tools via Homebrew if available).
- **Why the `.ipa` is only ~48 MB:** By default, `--ipa` exports **only the compiled iOS app & Metal runtime** (`~/Downloads/Grand Theft Auto IV.ipa`), **without** the 15–21 GB of GTA IV game assets. Sideloading tools like AltStore, SideStore, and Sideloadly extract, re-sign, and stream the `.ipa` over USB/Wi-Fi and typically fail or time out on 15–21 GB `.ipa` files.
- **Adding Your Game Files (Default ~48 MB `.ipa`):**
  1. Install `Grand Theft Auto IV.ipa` onto your iPhone/iPad (note: GTA IV requires the `extended-virtual-addressing` and `increased-memory-limit` entitlements — install with **TrollStore** or a **paid Apple Developer account/profile**; free 7-day Apple ID sideloading cannot grant the 4 GB virtual address space entitlement).
  2. Copy your GTA IV game folder (containing `v1.0.8.0` `GTAIV.exe`, `pc/`, `common/`, and `TLAD`/`TBoGT` if present) into your device's **Files** app → **On My iPhone / On My iPad → Grand Theft Auto IV → `game/`** (or plug into your Mac and drag the `game` folder into **Finder → your device → Files → Grand Theft Auto IV**).
  3. If your Mac source is Steam Complete Edition (`v1.2.0.x`), the exporter automatically saves the patched `v1.0.8.0` executable at `~/Downloads/GTAIV_1.0.8.0_for_iOS/GTAIV.exe` — replace `game/GTAIV.exe` with that file.
- **Want an All-in-One `.ipa` With Game Files Baked Inside? (`--with-data`)**
  If you prefer a single ~15–21 GB self-contained `.ipa` (for example with TrollStore or direct wired installs so you don't have to copy `game/` separately), add `--with-data`:
  ```sh
  curl -fsSL https://raw.githubusercontent.com/tanmayisdumb/macIV/main/quick-install.sh | bash -s -- --ipa --with-data
  ```
  The app automatically loads the bundled `GameData/` folder when `Documents/game/` isn't present.

---

## 📥 Downloading from Steam on macOS

Because Steam for Mac does not let you install Windows games directly through the Steam GUI, here are the two easiest ways to download your legitimate PC files directly on macOS:

### Option A: Automatic Download via SteamCMD (Recommended)
SteamCMD downloads all base game files and DLC episodes pre-merged with zero manual effort:
```sh
# 1. Install SteamCMD (via Homebrew)
brew install steamcmd

# 2. Download GTA IV Complete Edition Windows files directly to your Mac
steamcmd +@sSteamCmdForcePlatformType windows +login <YOUR_STEAM_USERNAME> +app_update 12210 validate +quit
```
Once finished, run the one-line `quick-install.sh`—it automatically detects the files in `~/Library/Application Support/Steam/steamapps/common/Grand Theft Auto IV`.

### Option B: Manual Steam Console (`download_depot`)
If you download depots manually through the Steam client console (`steam://open/console`):
* Base game: `download_depot 12210 12211`
* Episodes: `download_depot 12210 12212`

> ⚠️ **macOS Finder Merging Warning:** When merging folders with the same name, Finder asks *"Do you want to Replace or Merge?"*. Never click "Replace" or you will accidentally delete essential game files!
>
> `quick-install.sh` automatically detects separate depots sitting in `~/Library/Application Support/Steam/steamapps/content/app_12210/` and merges them during the build process with zero manual moving required.
>
> If you prefer to manually merge them into a single folder, do it safely via Terminal:
> ```sh
> mkdir -p ~/Downloads/GTAIV
> cp -R ~/Library/Application\ Support/Steam/steamapps/content/app_12210/depot_12211/. ~/Downloads/GTAIV/
> cp -R ~/Library/Application\ Support/Steam/steamapps/content/app_12210/depot_12212/. ~/Downloads/GTAIV/
> ```
>
> Your merged folder structure will look like:
> ```text
> GTAIV/
> ├── GTAIV/ (or root)
> │   ├── GTAIV.exe
> │   ├── pc/
> │   └── common/
> ├── TLAD/          (The Lost and Damned)
> └── TBoGT/         (The Ballad of Gay Tony)
> ```

---

## Custom Game Paths & Options

### Using a non-Steam copy or custom folder?
Add the path to your GTA IV folder (the folder containing `GTAIV.exe` and `pc/`) or any `.app` containing the files:

```sh
curl -fsSL https://raw.githubusercontent.com/tanmayisdumb/macIV/main/quick-install.sh | bash -s -- ~/Downloads/"Grand Theft Auto IV"
```

### Prefer a classic disk image?
Add `--dmg` to produce a drag-to-Applications `Grand Theft Auto IV.dmg`:

```sh
curl -fsSL https://raw.githubusercontent.com/tanmayisdumb/macIV/main/quick-install.sh | bash -s -- --dmg
```

### Upgrading?
Run the same one-liner again at any time — it automatically reuses the game files already baked into your installed app without re-downloading or re-extracting assets.

---

## ASI / DLL Mods (ScriptHook & Trainers)

macIV can load Windows `.asi`/`.dll` mods such as **Aru's C++ ScriptHook** and the **Native Trainer**. Because macIV runs the game as ARM64 code translated ahead of time, with no x86 emulator at run time, mods are **translated together with `GTAIV.exe` when you install**, then loaded when the game starts the same way an ASI loader would.

1. Put the mods in the game folder the installer uses:
   - every `*.asi` in the game folder, `scripts/` or `plugins/` is loaded;
   - other DLLs (in any subfolder) are loaded when they are listed in a `macIV-dlls.txt` file in the game folder, one path per line;
   - DLLs that a mod imports and that sit next to it or in the game folder (for example `ScriptHook.dll`) come along automatically.

   For ScriptHook on v1.0.8.0, use the 1.0.8.0 ScriptHook (`ScriptHook.dll` + `ScriptHookHook.dll`) with your `.asi` scripts or trainer.
2. Run the one-liner again. If macIV is already installed, it reads the game files from the installed app, so either put the mods in `Grand Theft Auto IV.app/Contents/Resources/GameData` or pass your game folder:

   ```sh
   curl -fsSL https://raw.githubusercontent.com/tanmayisdumb/macIV/main/quick-install.sh | bash -s -- ~/path/to/GTAIV
   ```

   The installer lists the mods it picked up (or skipped, and why). The full report is in `/tmp/maciv_builder/asi/report.txt`. Adding, removing or updating a mod means one full re-translation, as on the first install.

**Options:**
- `MACIV_ASI=0` (installer) builds without mods.
- `MACIV_ASI_SKIP="name.asi,other*.asi"` (installer) leaves the matching mods out.
- `GTAIV_ASI=0` (when launching the game) keeps the translated mods from loading.

**How it works:** `tools/asi/asi_prepare.py` rebases each mod to a free part of the game's address space and moves static TLS into the runtime. It also applies known cross-module patches (such as the 1.0.8.0 ScriptHook shim) and recovers switch jump tables. `recomp_lift_wrapper.sh` adds the modules to the kit's translator, and `tools/asi/asi_runtime.cpp` loads them at startup. That loader also supplies thread-local storage, fibers (used for ScriptHook scripts) and a few Windows APIs the runtime lacks, such as the `GetPrivateProfile*`/`WritePrivateProfileString` functions mods use for their `.ini` settings (for example `trainer.ini`, which is read from the game folder and saved to your user data folder, never into the app). The prepared copies replace the mods in the app's `GameData`; the originals are kept in `GameData/.macIV/asi-originals`. When the game starts, `gtaiv: ASI: … loaded at …` lines on stderr confirm which mods loaded.

**Limitations:**
- Mods that patch the game's x86 code at run time can't work, because the game runs translated code. That covers FusionFix, ZolikaPatch and most hook-based fixes; macIV already includes over 100 of their fixes.
- **KoreanPatch (`KoreanPatch.asi` / `Vanilla.zip`) is handled natively** — drop the patch files (`KoreanPatch.ini`, `KoreanPatch_web.dat`, `common/text/american.gxt`, `common/data/fonts_j.dat`, `pc/textures/fonts_j.wtd`) into your game folder or into `~/Library/Application Support/gtaiv/drive_c/mods/`. The installer automatically skips `dinput8.dll` and `KoreanPatch.asi`, and macIV renders Hangul typography, compact atlases, web pages, saves, and script menus natively.
- ScriptHook .NET and other .NET mods aren't supported.
- Mods whose code is generated or unpacked at run time aren't supported either.

---

## Direct Downloads

| File | Description |
|---|---|
| [`macIV-macos-arm64.tar.gz`](https://raw.githubusercontent.com/tanmayisdumb/macIV/main/macIV-macos-arm64.tar.gz) | Standalone app bundle and runtime kit without game assets |
| [`macIV-macos-arm64.zip`](https://raw.githubusercontent.com/tanmayisdumb/macIV/main/macIV-macos-arm64.zip) | Same standalone app bundle in `.zip` format |
| [`quick-install.sh`](https://raw.githubusercontent.com/tanmayisdumb/macIV/main/quick-install.sh) | The interactive installer script run by the one-liner |
| [`signtool-arm64.tar.gz`](https://raw.githubusercontent.com/tanmayisdumb/macIV/main/signtool-arm64.tar.gz) | Bundled ad-hoc code signer (`ldid`), ensuring zero Xcode dependency |
| [`version.sha`](https://raw.githubusercontent.com/tanmayisdumb/macIV/main/version.sha) | SHA256 checksum of the native launcher binary |

---

## Legal

`macIV` requires the files from your own legally purchased copy of Grand Theft Auto IV. No game assets, textures, or audio files are distributed here.

`macIV` is an independent open-source project and is not affiliated with, sponsored by, or endorsed by Rockstar Games or Take-Two Interactive. Grand Theft Auto and Grand Theft Auto IV are trademarks of Take-Two Interactive Software, Inc.

---

## What's Changed in this Port

The goal of `macIV` is a faithful, high-performance native Mac experience: authentic gameplay, look, and audio, powered by modern Apple Silicon hardware underneath.

### 🗽 Authentic Name and Retina Icon
- **Installed as `Grand Theft Auto IV.app` with an authentic 1024x1024 Retina icon** — created directly from high-resolution vector artwork. The app name on disk, in the menu bar, in Activity Monitor, and in the macOS Dock all match the official title.

### ⚡ Rendering: Direct3D 9 → Apple Metal
- Runs natively on Apple Silicon (`arm64`) through a specialized Metal renderer written specifically for GTA IV.
- Multi-threaded command buffer encoding, geometry read in place from game memory, and multiple frames in flight.
- Zero Rosetta 2 translation overhead, zero Wine translation layers.

### 🏎️ High Frame Rate & ProMotion Support
- **Uncapped Fluid Frame Rates**: Removes the legacy 30/60 FPS limits. Reaches 120+ FPS indoors and 60–100 FPS outdoors on M-series chips.
- **ProMotion Synchronization**: Smooth frame pacing on MacBook Pro 120Hz Liquid Retina XDR displays without tearing or micro-stutters.
- **TAA & MetalFX Upscaling**: Built-in support for Temporal Anti-Aliasing (TAA), SMAA, and Apple MetalFX spatial and temporal upscaling.

### 🛠️ Over 100 Fixes from FusionFix & ZolikaPatch
- **High FPS Physics Fixed**: Fixes motorcycle wheelies, boat buoyancy, vehicle suspension stiffness, and vehicle deformation bugs at frame rates above 30 FPS.
- **Fixed Out-of-the-Box**: Fixes the infamous final mission helicopter climb QTE bug that plagued the PC port on modern multi-core processors.
- **Visual Improvements**: Working searchlights on police helicopters, distant lights in Episodes from Liberty City, corrected vehicle headlights and coronas, fixed mirrors, and realistic water shaders.

### 🎮 Steam Complete Edition & Episodes from Liberty City
- **Zero Manual Downgrading Required**: The installer automatically detects modern Steam Complete Edition (`v1.2.0.x`) and applies a clean v1.0.8.0 compatibility patch on the fly.
- **Includes All DLCs**: Automatically detects and bakes *The Lost and Damned* (`TLAD`) and *The Ballad of Gay Tony* (`TBoGT`) into the standalone app bundle.
- **Complete Edition Script Crash Fixed (`SCRT70`)**: Neutralizes the fatal phone crash (`747217401`) caused by Complete Edition script files calling unregistered multiplayer natives.

### 🎮 Modern Input & Controllers
- **Native Game Controllers**: Out-of-the-box support for PlayStation DualSense / DualShock 4, Xbox Wireless, and Nintendo Switch Pro Controllers via Apple's `GameController.framework`.
- **Full Keyboard & Mouse**: Smooth raw mouse camera tracking without acceleration jumps or cursor drift.

### 📻 Independence FM (Custom User Music)
- **Play Your Own MP3s**: Drop `.mp3` tracks (between 20 seconds and 2 hours long) into:
  `~/Library/Application Support/gtaiv/drive_c/Documents and Settings/Player/My Documents/Rockstar Games/GTA IV/User Music`
- Go to **Pause Menu → Audio → Complete Scan** in-game, and your custom tracks will play on **Independence FM** with authentic DJ banter, radio commentary, and commercial breaks.

### 💾 Savegame Compatibility & Auto-Repair
- **Seamless Save Transfers**: Easily transfer existing PC saves, converted saves (e.g. from GTASnP), or downgraded saves to `macIV`.
- **Automatic CRC & Size Repair on Launch**: Fixes the infamous *"Load failed, check your hard drive and try again"* error. `macIV` automatically validates, recalculates CRC32 checksums, updates header sizes, and appends missing XLive container footers for any save placed in your save directory:
  `~/Library/Application Support/gtaiv/drive_c/Documents and Settings/Player/Local Settings/Application Data/Rockstar Games/GTA IV/savegames/user_ee000000deadc0de`
- **Engine-Level Check Bypass (ZolikaPatch Parity)**: Native engine hooks bypass strict CRC32 and file-size equality gates, allowing modified or transferred save files to load effortlessly.
- **Steam Complete Edition Saves (`convert_ce_save.py`)**: The v1.0.8.0 engine checks every save block against its own layout, and Complete Edition (`v1.2.0.x`) saves differ in three blocks — Radar (blip names stored as 60-byte UTF-16 instead of 30-byte ASCII), Stats (26 radio-station listening timers instead of 20) and Radio (playback state). `tools/convert_ce_save.py` rewrites them into the v1.0.8.0 layout (originals kept in `savegames/ce_saves_backup`); story progress, stats and everything else carry over byte for byte, and radio stations simply start fresh. The installer converts saves already in the save folder automatically; to bring over saves later (e.g. from Steam/CrossOver's `Documents/Rockstar Games/GTA IV/Profiles/<id>/SGTA4xx`), copy them into the save folder and run:
  ```sh
  python3 tools/convert_ce_save.py
  ```
- **Standalone Save Tool (`fix_save.py`)**: Includes `tools/fix_save.py` (and bundled in the `.app`) to inspect, verify, back up (`.bak`), and batch-repair save files directly from Terminal:
  ```sh
  python3 tools/fix_save.py [path/to/SGTA4xx]
  ```

### 🍎 macOS Integration
- **Game Mode Automatic Activation**: Tagged with official game metadata (`LSApplicationCategoryType: public.app-category.games`). macOS automatically enables **Game Mode** in fullscreen, prioritizing CPU and GPU cores and doubling Bluetooth sampling rates for wireless controllers.
- **Self-contained bundle**: All game files are baked into `Contents/Resources/GameData/`. Moving the `.app` moves the entire game without leaving scattered dependencies.
- **Spaces & Mission Control Friendly**: Transitions smoothly into native macOS fullscreen spaces with seamless `Cmd+Tab` app switching.

---

## Building from Source

To build `macIV.app` from scratch on macOS:

```sh
# Clone this repository
git clone https://github.com/tanmayisdumb/macIV.git
cd macIV

# Build launcher, download runtime, and package archives
./src/build.sh
```

The build script compiles the native C launcher (`src/macIV.c`), sets up the bundle skeleton, embeds the icon and runtime kit, cleans AppleDouble metadata, ad-hoc codesigns the bundle, and outputs `macIV-macos-arm64.tar.gz` and `macIV-macos-arm64.zip`.

---

## Credits

- **[liberty-pro-max](https://github.com/Awis13/liberty-pro-max)** by [Awis13](https://github.com/Awis13) — Apple Silicon GTA IV static recompilation & Metal engine
- **[x86recomp](https://github.com/JTM-rootstorm/x86recomp)** by [JTM-rootstorm](https://github.com/JTM-rootstorm) — Foundational x86 static binary recompiler
- **[FusionFix](https://github.com/ThirteenAG/GTAIV.EFLC.FusionFix)** by ThirteenAG & contributors — Community physics, timing, and graphics fixes
- **[ZolikaPatch](https://github.com/Zolika1351)** by Zolika1351 — Comprehensive GTA IV engine patches & gameplay fixes
- **[macVC](https://github.com/gtamac/macVC)** by [gtamac](https://github.com/gtamac) — Project inspiration & architecture
- **[Rockstar Games](https://www.rockstargames.com/)** — Original creators of Grand Theft Auto IV