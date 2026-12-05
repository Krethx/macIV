#!/bin/bash
# macIV quick builder for macOS (Apple Silicon).
#
# Transforms your existing copy of Grand Theft Auto IV (PC v1.0.8.0 files)
# into a native Apple Silicon macOS app ("Grand Theft Auto IV.app").
# Renders natively through Metal, supports high refresh rates (120Hz ProMotion),
# ultrawide screens, modern game controllers, and activates macOS Game Mode automatically.
#
# Usage: quick-install.sh [--dmg | --ipa [--with-data]] [game_files_dir]
#   --dmg            also wrap the app in a drag-to-Applications
#                    "Grand Theft Auto IV.dmg"
#   --ipa            export an iPhone/iPad "Grand Theft Auto IV.ipa" to ~/Downloads
#   --with-data      (with --ipa) bake game assets inside the .ipa bundle
#   game_files_dir   optional folder that contains the game files (GTAIV.exe, pc/, common/)
#                    or a .app that contains them (Steam, Wine, CrossOver wrapper).
#                    If omitted, the script auto-detects Steam, existing installs,
#                    or copies in ~/Downloads.
set -euo pipefail

RELEASE_URL="https://raw.githubusercontent.com/tanmayisdumb/macIV/main/macIV-macos-arm64.tar.gz"
SIGNTOOL_URL="https://raw.githubusercontent.com/tanmayisdumb/macIV/main/signtool-arm64.tar.gz"
BUILDER_URL="https://github.com/Awis13/liberty-pro-max/releases/download/v0.6.0-beta/Liberty.Pro.Max.Builder.zip"
BUILDER_SHA256="f13fec714dd4c8f9a60174543e5c894f94b12dbdc9516b60ac1816b44169de2c"
EXPECTED_EXE_SHA256="3d90e7c516fa450ca002e5031e62c0f66b404590f33e6cc9793b0da4fffbfd0f"
STEAM_CE_SHA256="08759a5516f9837920ea504436236bbab89d0826a8e4d04ff106345177b5345d"
LEGACY_1070_SHA256="ab21c0d90d2ca1c697785aca9dcf44635e1f8d48aa0df1d737e9190bddf0cb4c"

DL="$HOME/Downloads"
APP_NAME="Grand Theft Auto IV"
VOLNAME="$APP_NAME"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || echo "")"

STEAM_SRCS=(
	"$HOME/Library/Application Support/Steam/steamapps/common/Grand Theft Auto IV/GTAIV"
	"$HOME/Library/Application Support/Steam/steamapps/common/Grand Theft Auto IV"
	"$HOME/Library/Application Support/Steam/steamapps/common/grand theft auto iv/GTAIV"
	"$HOME/Library/Application Support/Steam/steamapps/common/grand theft auto iv"
	"$HOME/Library/Application Support/Steam/steamapps/content/app_12210/depot_12211/GTAIV"
	"$HOME/Library/Application Support/Steam/steamapps/content/app_12210/depot_12211"
)

# ---------------------------------------------------------------------------
# Presentation & Styling
# ---------------------------------------------------------------------------
FANCY=no
[ -t 1 ] && [ "${TERM:-dumb}" != "dumb" ] && FANCY=yes || true

if [ "$FANCY" = yes ] && [ "$(tput colors 2>/dev/null || echo 0)" -ge 256 ]; then
	# Liberty City Amber & Industrial Steel gradient
	G1=$'\033[38;5;208m'  G2=$'\033[38;5;214m'  G3=$'\033[38;5;220m'
	G4=$'\033[38;5;221m'  G5=$'\033[38;5;222m'  G6=$'\033[38;5;223m'
	G7=$'\033[38;5;224m'
	ACCENT=$'\033[38;5;208m' GOLD=$'\033[38;5;220m'
	GREEN=$'\033[38;5;84m'   RED=$'\033[38;5;203m'
	CYAN=$'\033[38;5;51m'
	BOLD=$'\033[1m' DIM=$'\033[2m' RESET=$'\033[0m'
elif [ "$FANCY" = yes ]; then
	G1=$'\033[91m' G2=$'\033[93m' G3=$'\033[93m'
	G4=$'\033[33m' G5=$'\033[37m' G6=$'\033[37m' G7=$'\033[97m'
	ACCENT=$'\033[93m' GOLD=$'\033[93m'
	GREEN=$'\033[92m'  RED=$'\033[91m'
	CYAN=$'\033[96m'
	BOLD=$'\033[1m' DIM=$'\033[2m' RESET=$'\033[0m'
else
	G1= G2= G3= G4= G5= G6= G7= ACCENT= GOLD= GREEN= RED= CYAN= BOLD= DIM= RESET=
fi

SPIN=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
BAR_WIDTH=24

banner() {
	printf '\n'
	printf '  %s███╗   ███╗  █████╗   ██████╗  ██╗██╗   ██╗%s\n' "$G1" "$RESET"
	printf '  %s████╗ ████║ ██╔══██╗ ██╔════╝  ██║██║   ██║%s\n' "$G2" "$RESET"
	printf '  %s██╔████╔██║ ███████║ ██║       ██║██║   ██║%s\n' "$G3" "$RESET"
	printf '  %s██║╚██╔╝██║ ██╔══██║ ██║       ██║╚██╗ ██╔╝%s\n' "$G4" "$RESET"
	printf '  %s██║ ╚═╝ ██║ ██║  ██║ ╚██████╗  ██║ ╚████╔╝ %s\n' "$G5" "$RESET"
	printf '  %s╚═╝     ╚═╝ ╚═╝  ╚═╝  ╚═════╝  ╚═╝  ╚═══╝  %s\n' "$G6" "$RESET"
	printf '\n'
	printf '  %sGrand Theft Auto IV · Metal · Apple Silicon%s\n' "$DIM" "$RESET"
	printf '\n'
}

STEPS_TOTAL=6
STEP=0
step() {
	STEP=$((STEP + 1))
	printf '\n%s◆%s %s[%d/%d]%s %s\n' "$GOLD" "$RESET" "$BOLD" "$STEP" "$STEPS_TOTAL" "$RESET" "$1"
}
ok()   { printf '  %s✔%s %s\n' "$GREEN" "$RESET" "$1"; }
die() {
	printf '  %s✘ error:%s %s\n' "$RED" "$RESET" "$1" >&2
	shift
	local line
	for line in "$@"; do printf '    %s\n' "$line" >&2; done
	exit 1
}

hsize() {
	awk -v b="${1:-0}" 'BEGIN {
		u[1]="B"; u[2]="KB"; u[3]="MB"; u[4]="GB"; i=1
		while (b >= 1024 && i < 4) { b /= 1024; i++ }
		if (i == 1) printf "%d %s", b, u[i]; else printf "%.1f %s", b, u[i]
	}'
}

file_bytes() { stat -f%z "$1" 2>/dev/null || echo 0; }
du_bytes() {
	local kb
	kb=$(du -sk "$1" 2>/dev/null | awk 'NR==1 {print $1}')
	echo $(( ${kb:-0} * 1024 ))
}

draw_bar() {
	local glyph=$1 label=$2 cur=$3 total=$4
	local pct=0 filled=0 bar='' j=0 tdisp='?'
	if [ "$total" -gt 0 ]; then
		pct=$((cur * 100 / total))
		[ "$pct" -gt 100 ] && pct=100
		tdisp=$(hsize "$total")
	fi
	filled=$((pct * BAR_WIDTH / 100))
	while [ "$j" -lt "$BAR_WIDTH" ]; do
		if [ "$j" -lt "$filled" ]; then bar="${bar}█"; else bar="${bar}░"; fi
		j=$((j + 1))
	done
	printf '\r  %s %s %s%s%s %3d%%  %s%s / %s%s\033[K' \
		"$glyph" "$label" "$GOLD" "$bar" "$RESET" "$pct" \
		"$DIM" "$(hsize "$cur")" "$tdisp" "$RESET"
}

watch_bytes() {
	local pid=$1 label=$2 total=$3
	shift 3
	local i=0 rc=0 cur=0
	printf '\033[?25l'
	while kill -0 "$pid" 2>/dev/null; do
		cur=$("$@" 2>/dev/null || echo 0)
		draw_bar "${CYAN}${SPIN[$((i % 10))]}${RESET}" "$label" "$cur" "$total"
		i=$((i + 1))
		sleep 0.2
	done
	wait "$pid" || rc=$?
	printf '\033[?25h'
	if [ "$rc" -eq 0 ]; then
		if [ "$total" -le 0 ]; then
			total=$("$@" 2>/dev/null || echo 0)
		fi
		draw_bar "${GREEN}✔${RESET}" "$label" "$total" "$total"
		printf '\n'
	else
		printf '\r  %s✘%s %s failed\033[K\n' "$RED" "$RESET" "$label"
	fi
	return "$rc"
}

run_task() {
	local label=$1
	shift
	if [ "$FANCY" = no ]; then
		echo "==> $label"
		"$@"
		return
	fi
	local i=0 rc=0 pid
	"$@" &
	pid=$!
	printf '\033[?25l'
	while kill -0 "$pid" 2>/dev/null; do
		printf '\r  %s%s%s %s\033[K' "$CYAN" "${SPIN[$((i % 10))]}" "$RESET" "$label"
		i=$((i + 1))
		sleep 0.1
	done
	wait "$pid" || rc=$?
	printf '\033[?25h'
	if [ "$rc" -eq 0 ]; then
		printf '\r  %s✔%s %s\033[K\n' "$GREEN" "$RESET" "$label"
	else
		printf '\r  %s✘%s %s failed\033[K\n' "$RED" "$RESET" "$label"
	fi
	return "$rc"
}

# ---------------------------------------------------------------------------
# Options & Compatibility
# ---------------------------------------------------------------------------
WANT_DMG=no
WANT_IPA=no
IPA_WITH_DATA=no
GAME_ARG=""
for arg in "$@"; do
	case "$arg" in
		--dmg) WANT_DMG=yes ;;
		--ipa) WANT_IPA=yes ;;
		--with-data) IPA_WITH_DATA=yes ;;
		*) GAME_ARG="$arg" ;;
	esac
done

banner

if [ "$(uname -sm)" != "Darwin arm64" ]; then
	die "this installer is for Apple Silicon Macs (arm64) only"
fi

OS_VER="$(sw_vers -productVersion)"
OS_MAJOR="$(echo "$OS_VER" | cut -d. -f1)"
if [ "$OS_MAJOR" -lt 14 ]; then
	die "macIV requires macOS 14 (Sonoma) or newer (you have $OS_VER)"
fi

TMP=""
DEV=""
cleanup() {
	kill $(jobs -p) 2>/dev/null || true
	[ -n "$DEV" ] && hdiutil detach "$DEV" >/dev/null 2>&1 || true
	[ -n "$TMP" ] && rm -rf "$TMP"
	[ "$FANCY" = yes ] && printf '\033[?25h' || true
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
# Step 1: Locating game files
# ---------------------------------------------------------------------------
step "Locating original GTA IV (v1.0.8.0) game files"

resolve_game_dir() {
	local base="${1%/}" root dir
	for root in "$base" "$base.app"; do
		for dir in \
			"$root" \
			"$root/GTAIV" \
			"$root/depot_12211/GTAIV" \
			"$root/depot_12211" \
			"$root/Contents/Resources/GameData" \
			"$root/Contents/SharedSupport/prefix/drive_c/Program Files (x86)/Steam/steamapps/common/Grand Theft Auto IV/GTAIV" \
			"$root/Contents/SharedSupport/prefix/drive_c/Program Files/Rockstar Games/Grand Theft Auto IV"; do
			if [ -f "$dir/GTAIV.exe" ] && [ -d "$dir/pc" ]; then
				echo "$dir"
				return 0
			fi
		done
	done
	return 1
}

EXISTING_SRC=""
EXISTING_APP=""
for app in "/Applications/$APP_NAME.app" "$HOME/Applications/$APP_NAME.app" \
           "/Applications/Liberty Pro Max.app" "$HOME/Applications/Liberty Pro Max.app"; do
	if [ -d "$app/Contents/Resources/GameData" ] && [ -f "$app/Contents/Resources/GameData/GTAIV.exe" ]; then
		EXISTING_SRC="$app/Contents/Resources/GameData"
		EXISTING_APP="$app"
		break
	fi
done

if [ -n "$GAME_ARG" ]; then
	if ! ASSET_SRC="$(resolve_game_dir "$GAME_ARG")"; then
		die "no valid GTA IV game files (GTAIV.exe and pc/ folder) found in $GAME_ARG" \
			"Pass the folder containing GTAIV.exe and pc/ (or a GTA IV .app wrapper)."
	fi
	ok "Using game files from $ASSET_SRC"
elif [ -n "$EXISTING_SRC" ]; then
	ASSET_SRC="$EXISTING_SRC"
	ok "Using game files from existing install: $EXISTING_APP"
else
	ASSET_SRC=""
	for steam_cand in "${STEAM_SRCS[@]}"; do
		if [ -f "$steam_cand/GTAIV.exe" ] && [ -d "$steam_cand/pc" ]; then
			ASSET_SRC="$steam_cand"
			ok "Using game files from Steam ($steam_cand)"
			break
		fi
	done

	if [ -z "$ASSET_SRC" ]; then
		for cand in "$DL"/*; do
			[ -e "$cand" ] || continue
			[ "$(basename "$cand")" = "$APP_NAME.app" ] && continue
			c_lower="$(basename "$cand" | tr '[:upper:]' '[:lower:]')"
			case "$c_lower" in
				*gta*iv*|*gtaiv*|*gta4*|*gta*4*|*liberty*|*games*|*game*)
					if ASSET_SRC="$(resolve_game_dir "$cand")"; then
						ok "Using game files found in $ASSET_SRC"
						break
					fi
					;;
			esac
		done
	fi

	# Generic fallback: check any folder in ~/Downloads for GTAIV.exe
	if [ -z "$ASSET_SRC" ]; then
		for cand in "$DL"/*; do
			[ -d "$cand" ] || continue
			[ "$(basename "$cand")" = "$APP_NAME.app" ] && continue
			if ASSET_SRC="$(resolve_game_dir "$cand")"; then
				ok "Using game files found in $ASSET_SRC"
				break
			fi
		done
	fi

	if [ -z "$ASSET_SRC" ]; then
		die "GTA IV game files not found" \
			"macIV requires your original GTA IV PC game files (v1.0.8.0)." \
			"Point the installer to your game folder:" \
			"  $0 /path/to/Grand Theft Auto IV" \
			"or place a copy in ~/Downloads with 'GTA IV' in the folder name."
	fi
fi

# ---------------------------------------------------------------------------
# Step 2: Apple Developer Tools check
# ---------------------------------------------------------------------------
step "Checking Apple developer tools"
if ! xcode-select -p >/dev/null 2>&1; then
	printf '  %sXcode Command Line Tools are required for the static recompilation.%s\n' "$GOLD" "$RESET"
	printf '  Triggering installation prompt now...\n'
	xcode-select --install || true
	die "please complete the Apple Command Line Tools installation dialog, then run this installer again"
fi
if [ "$WANT_IPA" = yes ] && ! xcrun --sdk iphoneos --show-sdk-path >/dev/null 2>&1; then
	die "Xcode.app (with the iOS SDK) is required for --ipa export" \
		"Install Xcode from the App Store and select it:" \
		"  sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
fi
ok "Apple Command Line Tools ready"

TMP="$(mktemp -d)"
APP="$TMP/$APP_NAME.app"
GDATA="$APP/Contents/Resources/GameData"

# Verify GTAIV.exe checksum and auto-apply clean 1.0.8.0 patch if needed
PATCHED_EXE=""
EXE_SHA="$(shasum -a 256 "$ASSET_SRC/GTAIV.exe" | awk '{print $1}')"
if [ "$EXE_SHA" = "$EXPECTED_EXE_SHA256" ]; then
	ok "Detected clean Rockstar v1.0.8.0 executable (SHA-256: $EXPECTED_EXE_SHA256)"
elif [ "$EXE_SHA" = "$STEAM_CE_SHA256" ]; then
	printf '\n%s⚠ Notice:%s Steam Complete Edition (v1.2.0.x) detected\n' "$GOLD" "$RESET"
	printf '  %sAuto-converting Complete Edition to clean Rockstar v1.0.8.0 via binary delta patch...%s\n' "$CYAN" "$RESET"
	PATCHED_EXE="$TMP/GTAIV_1080.exe"
	PATCH_FILE=""
	for p in "$SCRIPT_DIR/src/ce_to_1080.patch" "$SCRIPT_DIR/ce_to_1080.patch"; do
		if [ -f "$p" ]; then PATCH_FILE="$p"; break; fi
	done
	if [ -z "$PATCH_FILE" ]; then
		PATCH_FILE="$TMP/ce_to_1080.patch"
		curl -fsSL "https://raw.githubusercontent.com/tanmayisdumb/macIV/main/src/ce_to_1080.patch" -o "$PATCH_FILE"
	fi
	/usr/bin/bspatch "$ASSET_SRC/GTAIV.exe" "$PATCHED_EXE" "$PATCH_FILE" || die "Failed to apply Complete Edition compatibility patch"
	chmod +x "$PATCHED_EXE"
	PATCHED_SHA="$(shasum -a 256 "$PATCHED_EXE" | awk '{print $1}')"
	[ "$PATCHED_SHA" = "$EXPECTED_EXE_SHA256" ] || die "Compatibility patch verification failed (got $PATCHED_SHA, expected $EXPECTED_EXE_SHA256)"
	ok "Prepared clean v1.0.8.0 executable (SHA-256: $EXPECTED_EXE_SHA256)"
elif [ "$EXE_SHA" = "$LEGACY_1070_SHA256" ]; then
	die "detected GTA IV v1.0.7.0 (SHA-256: $EXE_SHA)" \
		"macIV requires official Rockstar version 1.0.8.0." \
		"The automatic delta patch converts modern Steam Complete Edition (v1.2.0.x)." \
		"To fix this:" \
		"  • If you own GTA IV on Steam: Right-click GTA IV in Steam -> Properties -> Installed Files -> Verify integrity of game files." \
		"  • If you have a retail/standalone copy: Update to v1.0.8.0 using Rockstar's official Title Update 8 (GTAIV_Patch_8.exe)."
else
	die "unrecognized GTAIV.exe version (SHA-256: $EXE_SHA)" \
		"macIV requires clean Rockstar v1.0.8.0 or vanilla Steam Complete Edition (v1.2.0.x)." \
		"If your copy was modified by third-party downgraders or cracks, please restore vanilla files."
fi

# ---------------------------------------------------------------------------
# Step 3: Preparing macIV bundle & runtime kit
# ---------------------------------------------------------------------------
step "Preparing macIV bundle & runtime kit"

BUILDER_DIR="/tmp/maciv_builder"
mkdir -p "$BUILDER_DIR"
BUILDER_ZIP="$BUILDER_DIR/Liberty.Pro.Max.Builder.zip"

if [ -f "$SCRIPT_DIR/Liberty.Pro.Max.Builder.zip" ]; then
	cp "$SCRIPT_DIR/Liberty.Pro.Max.Builder.zip" "$BUILDER_ZIP"
fi

if [ ! -f "$BUILDER_ZIP" ]; then
	if [ "$FANCY" = yes ]; then
		DL_TOTAL="$(curl -sIL "$BUILDER_URL" 2>/dev/null \
			| awk 'tolower($1)=="content-length:" {cl=$2} END {printf "%d", cl}' || echo 0)"
		case "$DL_TOTAL" in ''|*[!0-9]*) DL_TOTAL=0 ;; esac
		curl -fsSL -o "$BUILDER_ZIP" "$BUILDER_URL" &
		watch_bytes $! "Liberty.Pro.Max.Builder.zip" "$DL_TOTAL" file_bytes "$BUILDER_ZIP" \
			|| die "download failed — check your connection"
	else
		echo "==> Downloading Liberty Pro Max Builder..."
		curl -fL --progress-bar -o "$BUILDER_ZIP" "$BUILDER_URL"
	fi
fi

ACTUAL_ZIP_SHA="$(shasum -a 256 "$BUILDER_ZIP" | awk '{print $1}')"
if [ "$ACTUAL_ZIP_SHA" != "$BUILDER_SHA256" ]; then
	printf '  %sWarning:%s Checksum mismatch, re-fetching...\n' "$GOLD" "$RESET"
	rm -f "$BUILDER_ZIP"
	rm -rf "$BUILDER_DIR/extracted" "$BUILDER_DIR/work"
	curl -fsSL -o "$BUILDER_ZIP" "$BUILDER_URL"
fi

BUILDER_APP="$BUILDER_DIR/extracted/Liberty Pro Max Builder.app"
if [ ! -d "$BUILDER_APP" ]; then
	run_task "Extracting builder kit" unzip -q "$BUILDER_ZIP" -d "$BUILDER_DIR/extracted"
fi

# Clean up all AppleDouble resource fork metadata from the builder kit (fixes "unsealed contents present in bundle root" during codesigning)
find "$BUILDER_DIR/extracted" -name "._*" -delete 2>/dev/null || true
xattr -cr "$BUILDER_DIR/extracted" 2>/dev/null || true

# Ensure Contents/MacOS exists in the template bundle so Builder's post-link packaging does not fail
mkdir -p "$BUILDER_APP/Contents/Resources/kit/app/Liberty Pro Max.app/Contents/MacOS"

# Apply Complete Edition script compatibility patch (prevents SCRT70 / 747217401 when pulling out phone)
MANIFEST="$BUILDER_APP/Contents/Resources/kit/manifest/gtaiv.manifest"
EPISODES_CPP="$BUILDER_APP/Contents/Resources/kit/src/episodes.cpp"

# Restore pristine episodes.cpp from zip if needed to clean up any previously corrupt patch
if [ -f "$BUILDER_ZIP" ] && [ -f "$EPISODES_CPP" ]; then
	unzip -p "$BUILDER_ZIP" "Liberty Pro Max Builder.app/Contents/Resources/kit/src/episodes.cpp" > "$EPISODES_CPP" 2>/dev/null || true
fi

if [ -f "$MANIFEST" ] && ! grep -q "008AE060" "$MANIFEST"; then
	echo "replace 008AE060 RegisterNatives   # the Complete Edition scripts' multiplayer native, answered 0 (SCRT70 without it)" >> "$MANIFEST"
fi

if [ -f "$EPISODES_CPP" ]; then
	python3 - "$EPISODES_CPP" << 'EOF'
import sys
path = sys.argv[1]
with open(path, 'r') as f:
    c = f.read()
if "f_008AE060" not in c:
    c = c.replace('void f_0085A5F0_lifted(Ctx& c);', 'void f_0085A5F0_lifted(Ctx& c);\nvoid f_008AE060_lifted(Ctx& c);')
    hook = '''
void f_008AE060(Ctx& c) {
  constexpr uint32_t kMultiplayerNative = 0x2C89A1F9;
  constexpr gaddr kIsXbox360Version = 0x00B0EA50;
  constexpr gaddr kRegisterNative = 0x00626B40;
  f_008AE060_lifted(c);
  if (!(CallGuest(c, kRegisterNative, {kMultiplayerNative, kIsXbox360Version}) & 0xFF))
    WarnF("gtaiv: natives: %08X not added\\n", kMultiplayerNative);
}

}  // namespace recomp::gen'''
    c = c.replace('}  // namespace recomp::gen', hook)
    with open(path, 'w') as f:
        f.write(c)
EOF
fi

# Apply savegame compatibility patch (CRC32 and file size check bypass for converted/transferred saves)
COMMUNITY_CPP="$BUILDER_APP/Contents/Resources/kit/src/community_fixes.cpp"

if [ -f "$BUILDER_ZIP" ] && [ -f "$COMMUNITY_CPP" ]; then
	unzip -p "$BUILDER_ZIP" "Liberty Pro Max Builder.app/Contents/Resources/kit/src/community_fixes.cpp" > "$COMMUNITY_CPP" 2>/dev/null || true
fi

if [ -f "$MANIFEST" ] && ! grep -q "0061EDB3" "$MANIFEST"; then
	cat << 'EOF' >> "$MANIFEST"
hook 0061EDB3 0061EDB5   # savegame: bypass CRC32 check
hook 0085B189 0085B18B   # savegame: bypass file size check against header
hook 0085B450 0085B453   # savegame: bypass total bytes read check
EOF
fi

if [ -f "$COMMUNITY_CPP" ]; then
	python3 - "$COMMUNITY_CPP" << 'EOF'
import sys
path = sys.argv[1]
with open(path, 'r') as f:
    c = f.read()
if "hook_0061EDB3" not in c:
    hooks = '''
// Savegame compatibility hooks: allow converted (GTASnP), downgraded, or transferred save files
void hook_0061EDB3(Ctx& c) {
  static const bool on = OptionOn("GTAIV_ALLOW_CONVERTED_SAVES", true);
  if (on) {
    CmpFlags<1>(c, 0, 0);
  } else {
    CmpFlags<1>(c, c.ebx & 0xFF, Rd8(c.eax));
  }
}

void hook_0085B189(Ctx& c) {
  static const bool on = OptionOn("GTAIV_ALLOW_CONVERTED_SAVES", true);
  if (on) {
    CmpFlags<1>(c, 1, 0);
  } else {
    CmpFlags<1>(c, c.eax & 0xFF, c.ebx & 0xFF);
  }
}

void hook_0085B450(Ctx& c) {
  static const bool on = OptionOn("GTAIV_ALLOW_CONVERTED_SAVES", true);
  if (on) {
    CmpFlags<4>(c, 0, 0);
  } else {
    CmpFlags<4>(c, c.edx, Rd32(c.eax + 4));
  }
}

}  // namespace recomp::gen'''
    idx = c.rfind('}  // namespace recomp::gen')
    if idx != -1:
        c = c[:idx] + hooks + c[idx+len('}  // namespace recomp::gen'):]
        with open(path, 'w') as f:
            f.write(c)
EOF
fi

# Steam Complete Edition save support: the v1.0.8.0 code rejects a save when any
# block's size differs from its own layout. tools/convert_ce_save.py rewrites
# Complete Edition saves into that layout (Radar blip names, Stats radio timers,
# Radio state); the radio state layout differs, so the engine skips the saved
# radio state (the same path v1.0.8.0 takes with the radio flag clear).
if [ -f "$MANIFEST" ] && ! grep -q "007D8C44" "$MANIFEST"; then
	echo "hook 007D8C44 007D8C4B   # savegame: skip the saved radio state (converted Complete Edition saves)" >> "$MANIFEST"
fi

if [ -f "$COMMUNITY_CPP" ]; then
	python3 - "$COMMUNITY_CPP" << 'EOF'
import sys
path = sys.argv[1]
with open(path, 'r') as f:
    c = f.read()
if "hook_007D8C44" not in c:
    hooks = '''
// Savegame: the radio block is read and discarded (as with the radio flag clear)
// so converted Complete Edition saves, whose radio state layout differs, load.
void hook_007D8C44(Ctx& c) { CmpFlags<1>(c, 0, 0); }

}  // namespace recomp::gen'''
    idx = c.rfind('}  // namespace recomp::gen')
    if idx != -1:
        c = c[:idx] + hooks + c[idx+len('}  // namespace recomp::gen'):]
        with open(path, 'w') as f:
            f.write(c)
EOF
fi

# Enable Complete Edition episodes (TLAD / TBoGT) by default when their folders exist
LAUNCHER_OPTS_H="$BUILDER_APP/Contents/Resources/kit/src/launcher_options.h"
if [ -f "$BUILDER_ZIP" ] && [ -f "$LAUNCHER_OPTS_H" ]; then
	unzip -p "$BUILDER_ZIP" "Liberty Pro Max Builder.app/Contents/Resources/kit/src/launcher_options.h" > "$LAUNCHER_OPTS_H" 2>/dev/null || true
fi
if [ -f "$LAUNCHER_OPTS_H" ]; then
	python3 - "$LAUNCHER_OPTS_H" << 'EOF'
import sys
path = sys.argv[1]
with open(path, 'r') as f:
    c = f.read()
c = c.replace(
    '{@"Episodes", "GTAIV_EPISODES", @"The episodes, when their folders are in the game\'s", false, true}',
    '{@"Episodes", "GTAIV_EPISODES", @"The episodes, when their folders are in the game\'s", true, true}'
)
c = c.replace('@"PlayerFullDamage", @"Episodes", @"PhoneCheats"', '@"PlayerFullDamage", @"PhoneCheats"')
with open(path, 'w') as f:
    f.write(c)
EOF
fi

# Native KoreanPatch support (tools/lang/korean_patch.inc)
LANG_TOOLS="$TMP/lang_tools"
mkdir -p "$LANG_TOOLS"
for f in korean_patch.inc apply_korean_patch.py; do
	if [ -f "$SCRIPT_DIR/tools/lang/$f" ]; then
		cp "$SCRIPT_DIR/tools/lang/$f" "$LANG_TOOLS/$f"
	else
		curl -fsSL "https://raw.githubusercontent.com/tanmayisdumb/macIV/main/tools/lang/$f" -o "$LANG_TOOLS/$f" 2>/dev/null || true
	fi
done
if [ -f "$LANG_TOOLS/korean_patch.inc" ] && [ -f "$LANG_TOOLS/apply_korean_patch.py" ]; then
	if [ -f "$BUILDER_ZIP" ] && [ -f "$BUILDER_APP/Contents/Resources/kit/src/language.cpp" ]; then
		unzip -p "$BUILDER_ZIP" "Liberty Pro Max Builder.app/Contents/Resources/kit/src/language.cpp" > "$BUILDER_APP/Contents/Resources/kit/src/language.cpp" 2>/dev/null || true
	fi
	python3 "$LANG_TOOLS/apply_korean_patch.py" --kit "$BUILDER_APP/Contents/Resources/kit" \
		|| die "failed to configure KoreanPatch runtime hooks"
fi

# ASI / DLL mods (tools/asi, README "ASI / DLL Mods"). There is no x86
# emulator at run time, so the mods in the game folder (*.asi there, in
# scripts/ or plugins/, and the DLLs listed in macIV-dlls.txt) are translated
# along with GTAIV.exe and loaded when the game starts. MACIV_ASI=0 skips them.
KIT_DIR="$BUILDER_APP/Contents/Resources/kit"
ASI_OUT="$BUILDER_DIR/asi"
ASI_TOOLS="$TMP/asi_tools"
ASI_STAMP="none"

# The kit as it comes: its own main.cpp, recipe.json and recomp_lift
asi_reset() {
	local f
	if [ -f "$BUILDER_ZIP" ]; then
		for f in src/main.cpp recipe.json; do
			if unzip -p "$BUILDER_ZIP" "Liberty Pro Max Builder.app/Contents/Resources/kit/$f" > "$KIT_DIR/$f.tmp" 2>/dev/null \
				&& [ -s "$KIT_DIR/$f.tmp" ]; then
				mv "$KIT_DIR/$f.tmp" "$KIT_DIR/$f"
			else
				rm -f "$KIT_DIR/$f.tmp"
			fi
		done
	fi
	if [ -f "$KIT_DIR/bin/recomp_lift.real" ]; then
		mv -f "$KIT_DIR/bin/recomp_lift.real" "$KIT_DIR/bin/recomp_lift"
	fi
	rm -rf "$KIT_DIR/asi"
	rm -f "$KIT_DIR/src/asi_runtime.cpp" "$KIT_DIR/src/asi_config.inc"
	ASI_STAMP="none"
}

asi_get_tools() {
	local f
	mkdir -p "$ASI_TOOLS"
	for f in asi_prepare.py asi_recipe.py asi_runtime.cpp recomp_lift_wrapper.sh; do
		if [ -f "$SCRIPT_DIR/tools/asi/$f" ]; then
			cp "$SCRIPT_DIR/tools/asi/$f" "$ASI_TOOLS/$f"
		else
			curl -fsSL "https://raw.githubusercontent.com/tanmayisdumb/macIV/main/tools/asi/$f" -o "$ASI_TOOLS/$f" 2>/dev/null || return 1
		fi
	done
}

# Hooks src/asi_runtime.cpp into the kit's main.cpp: it sets up the mods
# before the game starts.
asi_patch_main() {
	python3 - "$KIT_DIR/src/main.cpp" << 'EOF'
import sys
path = sys.argv[1]
with open(path) as f:
    c = f.read()
decl_at = 'bool GtaivThreadQos(recomp::gaddr entry, uint64_t param, recomp::platform::ThreadQos* out);\n'
call_at = '  game.read_redirect = ReadRedirect;\n'
if 'GtaivAsiConfigure' not in c:
    if c.count(decl_at) != 1 or c.count(call_at) != 1:
        sys.exit('main.cpp: not the version macIV knows')
    c = c.replace(decl_at, decl_at + '\n// asi_runtime.cpp (macIV): ASI/DLL mods translated with the game.\n'
                  'void GtaivAsiConfigure(recomp::GameConfig& game, const std::string& game_dir);\n')
    c = c.replace(call_at, call_at + '  GtaivAsiConfigure(game, game_dir);\n')
with open(path, 'w') as f:
    f.write(c)
EOF
}

asi_install() {
	mkdir -p "$KIT_DIR/asi"
	cp "$ASI_OUT/lift.args" "$ASI_TOOLS/asi_recipe.py" "$KIT_DIR/asi/" || return 1
	cp "$ASI_TOOLS/asi_runtime.cpp" "$ASI_OUT/asi_config.inc" "$KIT_DIR/src/" || return 1
	mv "$KIT_DIR/bin/recomp_lift" "$KIT_DIR/bin/recomp_lift.real" || return 1
	cp "$ASI_TOOLS/recomp_lift_wrapper.sh" "$KIT_DIR/bin/recomp_lift" || return 1
	chmod +x "$KIT_DIR/bin/recomp_lift"
	asi_patch_main || return 1
	python3 "$KIT_DIR/asi/asi_recipe.py" --kit "$KIT_DIR" > /dev/null || return 1
	ASI_STAMP="$(cat "$KIT_DIR/asi/lift.args" "$KIT_DIR/asi/asi_recipe.py" "$KIT_DIR/src/asi_runtime.cpp" \
		"$KIT_DIR/src/asi_config.inc" "$KIT_DIR/bin/recomp_lift" | shasum -a 256 | awk '{print $1}')"
}

asi_reset
rm -rf "$ASI_OUT"
if [ "${MACIV_ASI:-1}" = 0 ]; then
	ok "ASI/DLL mods skipped (MACIV_ASI=0)"
elif ! asi_get_tools; then
	printf '  %sWarning:%s could not get the ASI tools: building without ASI/DLL mods\n' "$GOLD" "$RESET"
else
	asi_rc=0
	python3 "$ASI_TOOLS/asi_prepare.py" --game "$ASSET_SRC" --exe "${PATCHED_EXE:-$ASSET_SRC/GTAIV.exe}" \
		--out "$ASI_OUT" > "$TMP/asi_prepare.log" 2>&1 || asi_rc=$?
	if [ "$asi_rc" = 0 ]; then
		if asi_install; then
			ok "ASI/DLL mods: $(grep -c '^{' "$ASI_OUT/asi_config.inc") module(s) to translate with the game"
			sed 's/^/      /' "$ASI_OUT/report.txt"
		else
			asi_reset
			printf '  %sWarning:%s could not add the ASI/DLL mods to the build kit: building without them\n' "$GOLD" "$RESET"
		fi
	elif [ "$asi_rc" = 3 ]; then
		ok "No ASI/DLL mods in the game folder"
		if [ -s "$ASI_OUT/report.txt" ]; then sed 's/^/      /' "$ASI_OUT/report.txt"; fi
	else
		printf '  %sWarning:%s preparing the ASI/DLL mods failed: building without them\n' "$GOLD" "$RESET"
		tail -n 5 "$TMP/asi_prepare.log" | sed 's/^/      /'
	fi
fi

PATCH_STAMP="$(cat "$KIT_DIR/manifest/gtaiv.manifest" "$KIT_DIR/src/language.cpp" "$KIT_DIR/src/community_fixes.cpp" "$KIT_DIR/src/korean_patch.inc" 2>/dev/null | shasum -a 256 | awk '{print $1}')"

# ---------------------------------------------------------------------------
# Step 4: Translating & compiling native game engine
# ---------------------------------------------------------------------------
if [ "$WANT_IPA" = yes ]; then
	step "Building & exporting $APP_NAME.ipa for iPhone & iPad"
	IPA_SCRIPT="$TMP/build_ipa.sh"
	if [ -f "$SCRIPT_DIR/tools/ipa/build_ipa.sh" ]; then
		cp "$SCRIPT_DIR/tools/ipa/build_ipa.sh" "$IPA_SCRIPT"
	else
		curl -fsSL "https://raw.githubusercontent.com/tanmayisdumb/macIV/main/tools/ipa/build_ipa.sh" -o "$IPA_SCRIPT" \
			|| die "failed to download iOS IPA builder script"
	fi
	chmod +x "$IPA_SCRIPT"
	ASSET_SRC="$ASSET_SRC" \
	PATCHED_EXE="$PATCHED_EXE" \
	BUILDER_APP="$BUILDER_APP" \
	BUILDER_SHA256="$BUILDER_SHA256" \
	ASI_STAMP="$ASI_STAMP" \
	ASI_OUT="$ASI_OUT" \
	SCRIPT_DIR="$SCRIPT_DIR" \
	IPA_WITH_DATA="$IPA_WITH_DATA" \
	DL="$DL" \
	APP_NAME="$APP_NAME" \
		bash "$IPA_SCRIPT" || die "IPA export failed"

	printf '\n%s✔ Done!%s %s\n' "$GREEN$BOLD" "$RESET" "$DL/$APP_NAME.ipa is ready."
	printf '  %sNote:%s There is %sno on-screen touch HUD%s — connect a game controller or keyboard/mouse setup on your iPhone/iPad.\n' \
		"$GOLD$BOLD" "$RESET" "$BOLD" "$RESET"
	if [ "$IPA_WITH_DATA" = no ]; then
		printf '  Copy your GTA IV game files into Files app -> On My iPhone/iPad -> %s -> game/\n' "$APP_NAME"
		if [ -n "$PATCHED_EXE" ]; then
			printf '  Replace game/GTAIV.exe with the patched v1.0.8.0 exe saved at: %s/GTAIV_1.0.8.0_for_iOS/GTAIV.exe\n' "$DL"
		fi
	fi
	printf '\n'
	open -R "$DL/$APP_NAME.ipa" 2>/dev/null || true
	exit 0
fi

step "Translating & compiling native game engine"

# Check available disk space (recompilation, LTO bitcode, and assets require ~25-30 GB free)
FREE_DISK_GB="$(df -g "$TMP" 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)"
if [ "$FREE_DISK_GB" -gt 0 ] && [ "$FREE_DISK_GB" -lt 25 ]; then
	die "insufficient free disk space ($FREE_DISK_GB GB available, ~25-30 GB required)" \
		"The static recompilation, intermediate object files, and asset baking require at least 25 GB free." \
		"Please free up disk space and run the installer again."
fi

BUILD_WORK="$BUILDER_DIR/work"
# If a previous build was interrupted or failed, clear stale LTO cache and corrupt binary
if [ -d "$BUILD_WORK" ] && [ ! -f "$BUILD_WORK/gtaiv" ]; then
	rm -rf "$BUILD_WORK/lto-cache" "$BUILD_WORK/gtaiv" 2>/dev/null || true
fi
# The translated code has to match the builder kit, macIV patches, and ASI/DLL mods: start over when any changed
if [ -d "$BUILD_WORK" ] && { [ "$(cat "$BUILD_WORK/.macIV-kit" 2>/dev/null || echo none)" != "$BUILDER_SHA256" ] || [ "$(cat "$BUILD_WORK/.macIV-asi" 2>/dev/null || echo none)" != "$ASI_STAMP" ] || [ "$(cat "$BUILD_WORK/.macIV-patch" 2>/dev/null || echo none)" != "$PATCH_STAMP" ]; }; then
	rm -rf "$BUILD_WORK"
fi
mkdir -p "$BUILD_WORK"
echo "$BUILDER_SHA256" > "$BUILD_WORK/.macIV-kit"
echo "$ASI_STAMP" > "$BUILD_WORK/.macIV-asi"
echo "$PATCH_STAMP" > "$BUILD_WORK/.macIV-patch"

BUILD_SRC="$ASSET_SRC"
if [ -n "$PATCHED_EXE" ]; then
	BUILD_SRC="$TMP/stage_build"
	mkdir -p "$BUILD_SRC"
	cp "$PATCHED_EXE" "$BUILD_SRC/GTAIV.exe"
	ln -s "$ASSET_SRC/pc" "$BUILD_SRC/pc"
	ln -s "$ASSET_SRC/common" "$BUILD_SRC/common"
	for ep in TLAD TBoGT update; do
		if [ -d "$ASSET_SRC/$ep" ]; then
			ln -s "$ASSET_SRC/$ep" "$BUILD_SRC/$ep"
		elif [ -d "$ASSET_SRC/../$ep" ]; then
			ln -s "$ASSET_SRC/../$ep" "$BUILD_SRC/$ep"
		elif [ -d "$ASSET_SRC/../../depot_12212/$ep" ]; then
			ln -s "$ASSET_SRC/../../depot_12212/$ep" "$BUILD_SRC/$ep"
		elif [ -d "$ASSET_SRC/../depot_12212/$ep" ]; then
			ln -s "$ASSET_SRC/../depot_12212/$ep" "$BUILD_SRC/$ep"
		fi
	done
fi

BUILD_OUTPUT="$TMP/builder.log"
printf '  %sCompiling game code via Apple Clang (this takes ~5-15 min)...%s\n' "$DIM" "$RESET"

compile_engine() {
	mkdir -p "$BUILDER_APP/Contents/Resources/kit/app/Liberty Pro Max.app/Contents/MacOS"
	mkdir -p "$TMP/Liberty Pro Max.app/Contents/MacOS"
	BUILDER_WORK="$BUILD_WORK" BUILDER_DEST="$TMP" \
		"$BUILDER_APP/Contents/MacOS/Builder" --build "$BUILD_SRC" > "$BUILD_OUTPUT" 2>&1
}

recover_built_engine() {
	if [ -f "$BUILD_WORK/gtaiv" ]; then
		local tmpl="$BUILDER_APP/Contents/Resources/kit/app/Liberty Pro Max.app"
		local dest="$TMP/Liberty Pro Max.app"
		[ ! -d "$dest" ] && [ -d "$tmpl" ] && cp -R "$tmpl" "$dest" 2>/dev/null || true
		if [ -d "$dest" ]; then
			mkdir -p "$dest/Contents/MacOS"
			cp "$BUILD_WORK/gtaiv" "$dest/Contents/MacOS/gtaiv"
			chmod +x "$dest/Contents/MacOS/gtaiv"
			return 0
		fi
	fi
	return 1
}

if [ "$FANCY" = yes ]; then
	compile_engine &
	b_pid=$!
	(
		while kill -0 "$b_pid" 2>/dev/null; do
			find "$BUILD_WORK" -name "._*" -delete 2>/dev/null || true
			sleep 0.5
		done
	) &
	cleaner_pid=$!
	disown "$cleaner_pid" 2>/dev/null || true
	printf '\033[?25l'
	spin_idx=0
	last_line="Initializing translator..."
	while kill -0 "$b_pid" 2>/dev/null; do
		if [ -f "$BUILD_OUTPUT" ]; then
			curr_step="$(grep -E '^step: ' "$BUILD_OUTPUT" | tail -n 1 | sed 's/^step: //' || true)"
			[ -n "$curr_step" ] && last_line="$curr_step"
		fi
		printf '\r  %s%s%s %s\033[K' "$CYAN" "${SPIN[$((spin_idx % 10))]}" "$RESET" "$last_line"
		spin_idx=$((spin_idx + 1))
		sleep 0.2
	done
	wait "$b_pid" || rc=$?
	kill "$cleaner_pid" 2>/dev/null || true
	wait "$cleaner_pid" 2>/dev/null || true
	printf '\033[?25h'
	if [ "${rc:-0}" -ne 0 ]; then
		if recover_built_engine; then
			printf '\r  %s✔%s Recovered gtaiv binary into app bundle successfully\033[K\n' "$GREEN" "$RESET"
			rc=0
		else
			printf '\r  %s✘%s Build failed\033[K\n' "$RED" "$RESET"
			tail -n 25 "$BUILD_OUTPUT" >&2
			if grep -qi "The file .*gtaiv.* doesn.t exist" "$BUILD_OUTPUT" 2>/dev/null; then
				printf '\n  %sTip:%s Linking failed. This usually indicates Apple Clang ran out of memory or disk space during Link-Time Optimization (ThinLTO), or intermediate files from an interrupted run were corrupted.\n' "$GOLD" "$RESET" >&2
				printf '  Try closing heavy background apps, running %srm -rf /tmp/maciv_builder%s, and rebuilding.\n\n' "$BOLD" "$RESET" >&2
			fi
			die "engine compilation failed"
		fi
	else
		printf '\r  %s✔%s Native Metal engine compiled successfully\033[K\n' "$GREEN" "$RESET"
	fi
else
	echo "==> Compiling native engine..."
	(
		while true; do
			find "$BUILD_WORK" -name "._*" -delete 2>/dev/null || true
			sleep 0.5
		done
	) &
	cleaner_pid=$!
	disown "$cleaner_pid" 2>/dev/null || true
	if ! compile_engine; then
		kill "$cleaner_pid" 2>/dev/null || true
		wait "$cleaner_pid" 2>/dev/null || true
		if recover_built_engine; then
			ok "Recovered gtaiv binary into app bundle successfully"
		else
			tail -n 25 "$BUILD_OUTPUT"
			die "engine compilation failed"
		fi
	fi
	kill "$cleaner_pid" 2>/dev/null || true
	wait "$cleaner_pid" 2>/dev/null || true
fi

BUILT_APP="$TMP/Liberty Pro Max.app"
if [ ! -d "$BUILT_APP" ]; then
	BUILT_APP="/Applications/Liberty Pro Max.app"
fi
[ -d "$BUILT_APP" ] || die "expected built app not found in $TMP or /Applications"

mv "$BUILT_APP" "$APP"
mkdir -p "$APP/Contents/MacOS"
mkdir -p "$APP/Contents/Resources"

# Inject our native launcher & metadata
RAW_BASE="https://raw.githubusercontent.com/tanmayisdumb/macIV/main"
if [ -f "$SCRIPT_DIR/bin/macIV" ]; then
	cp "$SCRIPT_DIR/bin/macIV" "$APP/Contents/MacOS/macIV"
elif [ -f "$SCRIPT_DIR/src/macIV" ]; then
	cp "$SCRIPT_DIR/src/macIV" "$APP/Contents/MacOS/macIV"
else
	MACIV_C="$TMP/macIV.c"
	if [ -f "$SCRIPT_DIR/src/macIV.c" ]; then
		cp "$SCRIPT_DIR/src/macIV.c" "$MACIV_C"
	else
		curl -fsSL "$RAW_BASE/src/macIV.c" -o "$MACIV_C" 2>/dev/null || true
	fi
	if which clang >/dev/null 2>&1 && [ -f "$MACIV_C" ]; then
		clang -O3 -arch arm64 -mmacosx-version-min=14.0 -framework CoreFoundation -lz "$MACIV_C" -o "$APP/Contents/MacOS/macIV"
	else
		curl -fsSL "$RAW_BASE/bin/macIV" -o "$APP/Contents/MacOS/macIV"
	fi
fi

# Bundle savegame repair tool
if [ -f "$SCRIPT_DIR/tools/fix_save.py" ]; then
	cp "$SCRIPT_DIR/tools/fix_save.py" "$APP/Contents/Resources/fix_save.py"
elif [ -f "$SCRIPT_DIR/src/fix_save.py" ]; then
	cp "$SCRIPT_DIR/src/fix_save.py" "$APP/Contents/Resources/fix_save.py"
else
	curl -fsSL "$RAW_BASE/tools/fix_save.py" -o "$APP/Contents/Resources/fix_save.py" 2>/dev/null || true
fi
chmod +x "$APP/Contents/Resources/fix_save.py" 2>/dev/null || true

# Bundle the Complete Edition save converter
if [ -f "$SCRIPT_DIR/tools/convert_ce_save.py" ]; then
	cp "$SCRIPT_DIR/tools/convert_ce_save.py" "$APP/Contents/Resources/convert_ce_save.py"
else
	curl -fsSL "$RAW_BASE/tools/convert_ce_save.py" -o "$APP/Contents/Resources/convert_ce_save.py" 2>/dev/null || true
fi
chmod +x "$APP/Contents/Resources/convert_ce_save.py" 2>/dev/null || true

if [ -f "$SCRIPT_DIR/src/macIV.icns" ]; then
	cp "$SCRIPT_DIR/src/macIV.icns" "$APP/Contents/Resources/macIV.icns"
	cp "$SCRIPT_DIR/src/macIV.icns" "$APP/Contents/Resources/AppIcon.icns"
else
	curl -fsSL "$RAW_BASE/src/macIV.icns" -o "$APP/Contents/Resources/macIV.icns" 2>/dev/null || true
	cp "$APP/Contents/Resources/macIV.icns" "$APP/Contents/Resources/AppIcon.icns" 2>/dev/null || true
fi

/usr/libexec/PlistBuddy -c "Set :CFBundleName $APP_NAME" "$APP/Contents/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Set :CFBundleDisplayName $APP_NAME" "$APP/Contents/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Set :CFBundleExecutable macIV" "$APP/Contents/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Set :CFBundleIconFile macIV" "$APP/Contents/Info.plist" 2>/dev/null || /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string macIV" "$APP/Contents/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Set :CFBundleIconName macIV" "$APP/Contents/Info.plist" 2>/dev/null || /usr/libexec/PlistBuddy -c "Add :CFBundleIconName string macIV" "$APP/Contents/Info.plist" 2>/dev/null || true
/usr/libexec/PlistBuddy -c "Add :LSApplicationCategoryType string public.app-category.games" "$APP/Contents/Info.plist" 2>/dev/null || true

# ---------------------------------------------------------------------------
# Step 5: Baking game assets into app bundle
# ---------------------------------------------------------------------------
step "Baking game assets into app bundle"

mkdir -p "$GDATA"
bake_files() {
	cp -R "$ASSET_SRC/." "$GDATA/"
	# If Complete Edition DLC folders (TLAD, TBoGT, update) exist in parent directory or sibling depot, include them
	for ep in TLAD TBoGT update; do
		if [ ! -d "$GDATA/$ep" ]; then
			if [ -d "$ASSET_SRC/../$ep" ]; then
				cp -R "$ASSET_SRC/../$ep" "$GDATA/$ep"
			elif [ -d "$ASSET_SRC/../../depot_12212/$ep" ]; then
				cp -R "$ASSET_SRC/../../depot_12212/$ep" "$GDATA/$ep"
			elif [ -d "$ASSET_SRC/../depot_12212/$ep" ]; then
				cp -R "$ASSET_SRC/../depot_12212/$ep" "$GDATA/$ep"
			fi
		fi
	done
	if [ -n "$PATCHED_EXE" ]; then
		[ -f "$GDATA/GTAIV.exe" ] && mv "$GDATA/GTAIV.exe" "$GDATA/GTAIV.exe.original"
		cp "$PATCHED_EXE" "$GDATA/GTAIV.exe"
	fi
}

if [ "$FANCY" = yes ]; then
	BAKE_TOTAL=$(du_bytes "$ASSET_SRC")
	for ep in TLAD TBoGT update; do
		if [ -d "$ASSET_SRC/../$ep" ]; then
			BAKE_TOTAL=$(( BAKE_TOTAL + $(du_bytes "$ASSET_SRC/../$ep") ))
		elif [ -d "$ASSET_SRC/../../depot_12212/$ep" ]; then
			BAKE_TOTAL=$(( BAKE_TOTAL + $(du_bytes "$ASSET_SRC/../../depot_12212/$ep") ))
		elif [ -d "$ASSET_SRC/../depot_12212/$ep" ]; then
			BAKE_TOTAL=$(( BAKE_TOTAL + $(du_bytes "$ASSET_SRC/../depot_12212/$ep") ))
		fi
	done
	bake_files &
	watch_bytes $! "Copying game assets" "$BAKE_TOTAL" du_bytes "$GDATA" \
		|| die "copying the game files failed"
else
	echo "==> Baking game files into the app..."
	bake_files
fi

# The prepared ASI/DLL mods over the copies of the originals (the translated
# code is theirs; the originals are kept in GameData/.macIV/asi-originals)
if [ "$ASI_STAMP" != none ] && [ -d "$ASI_OUT/gamedata" ]; then
	cp -R "$ASI_OUT/gamedata/." "$GDATA/"
	ok "ASI/DLL mods installed in the app's game folder"
fi

# Detect Complete Edition episodes
EPISODES_FOUND=()
[ -f "$GDATA/TLAD/setup2.xml" ] && EPISODES_FOUND+=("The Lost and Damned")
[ -f "$GDATA/TBoGT/setup2.xml" ] && EPISODES_FOUND+=("The Ballad of Gay Tony")
if [ ${#EPISODES_FOUND[@]} -gt 0 ]; then
	ok "Complete Edition Episodes detected: ${EPISODES_FOUND[*]}"
fi

# Ensure commandline.txt exists to lift 32-bit texture and memory restrictions
if [ ! -f "$GDATA/commandline.txt" ]; then
	cat << 'EOF' > "$GDATA/commandline.txt"
-norestrictions
-nomemrestrict
-availablevidmem 2047
EOF
fi

# Pre-configure GameFolder and performance defaults
defaults write io.github.awis13.liberty-pro-max GameFolder "$GDATA" 2>/dev/null || true
defaults write io.github.awis13.liberty-pro-max AntiAliasing -int 4 2>/dev/null || true
defaults write io.github.awis13.liberty-pro-max VerticalSync -int 1 2>/dev/null || true
if [ ${#EPISODES_FOUND[@]} -gt 0 ]; then
	defaults write io.github.awis13.liberty-pro-max Episodes -bool true 2>/dev/null || true
	defaults write io.github.awis13.liberty-pro-max StoredChangesOnly -bool true 2>/dev/null || true
fi
mkdir -p "$HOME/Library/Application Support/gtaiv"

# Convert any Steam Complete Edition saves already in the save folder to the
# v1.0.8.0 layout (already converted or native saves are left untouched; the
# originals are kept in savegames/ce_saves_backup).
SAVE_DIR="$HOME/Library/Application Support/gtaiv/drive_c/Documents and Settings/Player/Local Settings/Application Data/Rockstar Games/GTA IV/savegames/user_ee000000deadc0de"
if [ -d "$SAVE_DIR" ] && [ -f "$APP/Contents/Resources/convert_ce_save.py" ]; then
	python3 "$APP/Contents/Resources/convert_ce_save.py" "$SAVE_DIR" || true
fi

# ---------------------------------------------------------------------------
# Step 6: Signing the app & finalizing
# ---------------------------------------------------------------------------
step "Ad-hoc signing the app bundle"

sign_bundle() {
	find "$APP" -name "._*" -delete 2>/dev/null || true
	xattr -cr "$APP" 2>/dev/null || true

	for fw in "$APP"/Contents/Frameworks/*.dylib; do
		[ -f "$fw" ] && codesign --force --sign - "$fw" 2>/dev/null || true
	done
	codesign --force --sign - "$APP/Contents/MacOS/gtaiv" 2>/dev/null || true
	codesign --force --sign - "$APP/Contents/MacOS/macIV" 2>/dev/null || true
	codesign --force --sign - "$APP" 2>/dev/null || true
	return 0
}

run_task "Ad-hoc signing app bundle" sign_bundle || die "code signing failed"

outro() {
	printf '\n'
	printf '%s✔ Done!%s %s\n' "$GREEN$BOLD" "$RESET" "$1"
	printf '  %s\n' "$2"
	printf '  macOS enables %sGame Mode%s automatically.\n' "$BOLD" "$RESET"
	printf '\n'
	printf '       %s🗽  Welcome to Liberty City  🗽%s\n' "$GOLD" "$RESET"
	printf '       %sfinished in %dm %02ds%s\n' "$DIM" $((SECONDS / 60)) $((SECONDS % 60)) "$RESET"
	printf '\n'
}

mkdir -p "$DL"

if [ "$WANT_DMG" = no ]; then
	rm -rf "$DL/$APP_NAME.app"
	mv "$APP" "$DL/$APP_NAME.app"
	touch "$DL/$APP_NAME.app"
	/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DL/$APP_NAME.app" 2>/dev/null || true
	ok "Placed $APP_NAME.app in $DL"
	outro "$DL/$APP_NAME.app is ready." \
		"Drag it into Applications (or double-click it) to play."
	open -R "$DL/$APP_NAME.app"
	exit 0
fi

# Build DMG
STAGE="$TMP/stage"
mkdir -p "$STAGE"
mv "$APP" "$STAGE/$APP_NAME.app"
ln -s /Applications "$STAGE/Applications"
TMPDMG="$TMP/rw.dmg"

dmg_create() { hdiutil create -srcfolder "$STAGE" -volname "$VOLNAME" -fs HFS+ -format UDRW "$TMPDMG" >/dev/null; }
run_task "Creating disk image" dmg_create || die "disk image creation failed"

DEV=$(hdiutil attach -readwrite -noverify -noautoopen "$TMPDMG" | grep -E '^/dev/' | awk 'NR==1{print $1}')

osascript >/dev/null 2>&1 <<APPLESCRIPT || true
tell application "Finder"
  tell disk "$VOLNAME"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set the bounds of container window to {400, 100, 900, 430}
    set theViewOptions to the icon view options of container window
    set arrangement of theViewOptions to not arranged
    set icon size of theViewOptions to 128
    set position of item "$APP_NAME.app" of container window to {130, 165}
    set position of item "Applications" of container window to {370, 165}
    update without registering applications
    delay 1
    close
  end tell
end tell
APPLESCRIPT

sync
hdiutil detach "$DEV" >/dev/null 2>&1; DEV=""
rm -f "$DL/$APP_NAME.dmg"
dmg_convert() { hdiutil convert "$TMPDMG" -format UDZO -imagekey zlib-level=9 -o "$DL/$APP_NAME.dmg" >/dev/null; }
run_task "Compressing disk image" dmg_convert || die "compressing disk image failed"

ok "Created $DL/$APP_NAME.dmg"
outro "$DL/$APP_NAME.dmg is ready." \
	"Opening it now — drag Grand Theft Auto IV into Applications."
open "$DL/$APP_NAME.dmg"
