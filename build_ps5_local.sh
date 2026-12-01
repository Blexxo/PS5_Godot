#!/usr/bin/env bash
# Builds signed PPSA99847.zip (Godot 4.7.2 PS5 with 4-controller support)
# Run on Ubuntu 24.04 (native Linux or WSL2 Ubuntu 24.04):
#   bash build_ps5_local.sh
set -euo pipefail

REPO_ROOT="$(cd -- "$(dirname -- "$0")" && pwd)"
WORK_DIR="${WORK_DIR:-/tmp/ps5-godot-build}"
JOBS="${BUILD_JOBS:-$(nproc)}"

mkdir -p "$WORK_DIR"

echo "==> [1/6] Checking prerequisites (clang-18, lld-18, scons, g++, python3, curl, unzip)..."
for tool in clang-18 llvm-nm-18 lld-18 scons make python3 curl unzip wget g++; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "Missing required tool: $tool" >&2
    echo "Install on Ubuntu 24.04 with:" >&2
    echo "  sudo apt-get update && sudo apt-get install -y clang-18 llvm-18 lld-18 g++ scons git make pkg-config python3 unzip wget curl ca-certificates" >&2
    exit 1
  fi
done

echo "==> [2/6] Running host ABI & overlay tests..."
g++ -std=c++17 -Wall -Wextra "$REPO_ROOT/godot-ps5/tests/pad_mapping_test.cpp" -o "$WORK_DIR/pad_mapping_test"
"$WORK_DIR/pad_mapping_test"
python3 "$REPO_ROOT/godot-ps5/scripts/check_overlay.py"
python3 "$REPO_ROOT/godot-ps5/tests/test_native_gles3_hooks.py"
python3 "$REPO_ROOT/godot-ps5/tests/test_m26_buffered_log_ab.py"

echo "==> [3/6] Fetching Godot 4.7.2-stable, Linux binary for sample PCKs, and PS5-DevBridge..."
if [[ ! -x "$WORK_DIR/Godot_v4.7.2-stable_linux.x86_64" ]]; then
  wget -q https://github.com/godotengine/godot/releases/download/4.7.2-stable/Godot_v4.7.2-stable_linux.x86_64.zip -O "$WORK_DIR/godot-linux.zip"
  unzip -qo "$WORK_DIR/godot-linux.zip" -d "$WORK_DIR/"
  chmod +x "$WORK_DIR/Godot_v4.7.2-stable_linux.x86_64"
fi
GODOT_BIN="$WORK_DIR/Godot_v4.7.2-stable_linux.x86_64"

if [[ ! -d "$WORK_DIR/godot/.git" ]]; then
  git clone --depth=1 --branch 4.7.2-stable https://github.com/godotengine/godot.git "$WORK_DIR/godot"
fi
if [[ ! -d "$WORK_DIR/devbridge/.git" ]]; then
  git clone https://github.com/Yahballon/PS5-DevBridge.git "$WORK_DIR/devbridge"
fi
git -C "$WORK_DIR/devbridge" checkout -q ce6178ed7b7668a4686e5368971ca567b33d394b

echo "==> [4/6] Preparing PS5 OpenGL + Payload SDK toolchain..."
sed -i 's|https://zlib.net/fossils/|https://github.com/madler/zlib/releases/download/v1.3.2/|g' \
  "$WORK_DIR/devbridge/templates/simple-calc/tools/setup-native-dependencies.sh"
OPENGL_PREFIX="$(bash "$REPO_ROOT/godot-ps5/gpu-probe/fetch-mirrored-opengl-sdk.sh" "$WORK_DIR/ps5-gpu-opengl")"
env PS5_OPENGL_PREFIX="$OPENGL_PREFIX" \
  bash "$WORK_DIR/devbridge/templates/simple-calc/tools/prepare-opengl.sh"

echo "==> [5/6] Building Godot 4.7.2 PS5 engine archives (4-player pad_ps5)..."
export GODOT_SOURCE="$WORK_DIR/godot"
export PS5_PAYLOAD_SDK="$WORK_DIR/devbridge/templates/simple-calc/.deps/native/ps5-payload-sdk"
export PS5_CLANG=clang-18
export BUILD_JOBS="$JOBS"
export GODOT_MODULE_SET=smoke
export GODOT_PS5_GLES3_ARCHIVES=1
export GODOT_PS5_DISPLAY_EXPERIMENT=1
export GODOT_PS5_NATIVE_GLES3=1
export GODOT_PS5_M17_PHASE_PROFILE=1
export GODOT_PS5_M24_RENDER_STAGES=1
export GODOT_PS5_M25_VIEWPORT_STAGES=1
export GODOT_PS5_PHYSICS2D=1
export GODOT_PS5_FREETYPE=1
export GODOT_PS5_AUDIOOUT=1

bash "$REPO_ROOT/godot-ps5/scripts/build-engine.sh"
llvm-nm-18 "$WORK_DIR/godot/bin/libgodot_ps5.ps5.template_debug.x86_64.a" | grep -F 'sceUserServiceGetLoginUserIdList'
python3 "$REPO_ROOT/godot-ps5/scripts/package_static_engine.py" \
  "$WORK_DIR/godot" "$WORK_DIR/godot-engine-archives.zip" --min-archives 8

echo "==> [6/6] Packaging sample PCKs & linking signed PPSA99847.zip..."
"$GODOT_BIN" --headless --path "$REPO_ROOT/godot-ps5/samples/pong-smoke" --script res://make_pack.gd
"$GODOT_BIN" --headless --path "$REPO_ROOT/godot-ps5/samples/physics-smoke" --script res://make_pack.gd
FONT_DIR="$REPO_ROOT/godot-ps5/samples/m10b-font-ui"
REV=92345ac0dbb28d27dbd32f3a782e84c55eaac214
for name in PressStart2P-Regular.ttf OFL.txt FONTLOG.txt; do
  if [[ ! -s "$FONT_DIR/$name" ]]; then
    curl -fLsS --retry 3 "https://raw.githubusercontent.com/google/fonts/${REV}/ofl/pressstart2p/${name}" -o "$FONT_DIR/$name"
  fi
done
"$GODOT_BIN" --headless --path "$FONT_DIR" --script res://make_pack.gd
"$GODOT_BIN" --headless --path "$REPO_ROOT/godot-ps5/samples/m11-audio" --script res://make_pack.gd

APP_DIR="$WORK_DIR/godot-scene-app"
rm -rf "$APP_DIR"
cp -a "$WORK_DIR/devbridge/templates/simple-calc" "$APP_DIR"
mkdir -p "$APP_DIR/assets/godot"
cp "$REPO_ROOT/godot-ps5/samples/pong-smoke/pong.pck" "$APP_DIR/assets/godot/visual-smoke.pck"
cp "$REPO_ROOT/godot-ps5/samples/physics-smoke/physics-smoke.pck" "$APP_DIR/assets/godot/physics-smoke.pck"
cp "$FONT_DIR/m10b-font-ui.pck" "$APP_DIR/assets/godot/m10b-font-ui.pck"
cp "$REPO_ROOT/godot-ps5/samples/m11-audio/m11-audio.pck" "$APP_DIR/assets/godot/m11-audio.pck"

python3 "$REPO_ROOT/godot-ps5/scripts/stage_native_link.py" \
  --godot "$WORK_DIR/godot" --app "$APP_DIR" \
  --entry "$REPO_ROOT/godot-ps5/native/gles3_canvas_main.cpp"

APP_SRC="$APP_DIR/src/godot-smoke"
mkdir -p "$APP_SRC/platform/ps5" "$APP_SRC/runtime"
cp "$WORK_DIR/devbridge/templates/simple-calc/src/platform/ps5/display_egl.cpp" \
   "$WORK_DIR/devbridge/templates/simple-calc/src/platform/ps5/system.cpp" \
   "$APP_SRC/platform/ps5/"
cp "$WORK_DIR/devbridge/templates/simple-calc/src/runtime/app_heap.c" \
   "$WORK_DIR/devbridge/templates/simple-calc/src/runtime/native_mmap.c" \
   "$WORK_DIR/devbridge/templates/simple-calc/src/runtime/runtime_shims.c" \
   "$APP_SRC/runtime/"
cp "$REPO_ROOT/godot-ps5/engine/platform/ps5/graphics_hooks_ps5.h" "$APP_SRC/"

APP_DIR_ENV="$APP_DIR" DEVBRIDGE_ENV="$WORK_DIR/devbridge" python3 - <<'PY'
import os, re, json
from pathlib import Path

root = Path(os.environ['APP_DIR_ENV'])
devbridge = Path(os.environ['DEVBRIDGE_ENV'])

shim = root / 'src/godot-smoke/runtime/runtime_shims.c'
code = shim.read_text()
pattern = r'\nvoid openlog\(const char \*identifier, int option, int facility\)\s*\{\s*\(void\)identifier;\s*\(void\)option;\s*\(void\)facility;\s*\}\s*'
code, count = re.subn(pattern, '\n', code)
assert count == 1, f'Expected 1 openlog shim, got {count}'
shim.write_text(code)

data = json.loads((root / 'sce_sys/param.json').read_text())
data.update(
    titleId='PPSA99847',
    conceptId='99847',
    contentId='UP9000-PPSA99847_00-GODOTGLES3CANVAS',
    contentVersion='01.000.022',
)
data['localizedParameters']['en-US']['titleName'] = 'Godot PS5 4P Multi-Controller v0.2.11'
(root / 'sce_sys/param.json').write_text(json.dumps(data, indent=2) + '\n')

base = (devbridge / 'templates/simple-calc/GNUmakefile').read_text().splitlines()
original = (root / 'GNUmakefile').read_text()
flags = [line for line in base if line.startswith(
    ('APP_DEFINITIONS :=', 'APP_INCLUDE_PATHS :=',
     'APP_IMPORT_STUBS :=', 'APP_WRAP_SYMBOLS :='))]
assert len(flags) == 4
audio_import = root / '.deps/native/ps5-payload-sdk/target/lib/libSceAudioOut.so'
assert audio_import.is_file() and audio_import.stat().st_size > 0
flags = [line + ' .deps/native/ps5-payload-sdk/target/lib/libSceAudioOut.so'
         if line.startswith('APP_IMPORT_STUBS :=') else line for line in flags]
original = original.replace('APP_STATIC_ARCHIVES := ',
                            'APP_STATIC_ARCHIVES := .deps/ps5-opengl/libps5opengl-group.a ', 1)
(root / 'GNUmakefile').write_text('\n'.join(flags) + '\n' + original)
PY

(
  cd "$APP_DIR"
  env PS5_CLANG=clang-18 USE_CCACHE=0 BUILD_JOBS="$JOBS" \
    make USE_CCACHE=0 BUILD_JOBS="$JOBS" app
) || {
  test -s "$APP_DIR/build/llvm-pie.elf"
  python3 "$REPO_ROOT/godot-ps5/scripts/resolve_weak_tls.py" \
    --elf "$APP_DIR/build/llvm-pie.elf" \
    --build-sh "$APP_DIR/tools/build.sh"
  (
    cd "$APP_DIR"
    env PS5_CLANG=clang-18 USE_CCACHE=0 BUILD_JOBS="$JOBS" \
      make USE_CCACHE=0 BUILD_JOBS="$JOBS" app
  )
}

cp "$APP_DIR/dist/PPSA99847.zip" "$REPO_ROOT/PPSA99847-MultiController-4P.zip"
echo "DONE! Output: $REPO_ROOT/PPSA99847-MultiController-4P.zip"
