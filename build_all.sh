#!/usr/bin/env bash
set -euo pipefail

APP_NAME="beacon"
PKG_PREFIX="beacon_valley"
SRC="main.nim"
ASSETS=(tower.3dsvg glider.3dsvg castle.3dsvg sky_colosseum.3dsvg tree.3dsvg)

DIST_DIR="dist"
BUILD_DIR="build"
STUB_DIR="${BUILD_DIR}/macos_stubs"
NAYLIB_DIR="/home/zai1208/.nimble/pkgs2/naylib-26.08.0-19dd4e7e34c705c677e89b3a6516846c9f2e0125/raylib"

mkdir -p "${DIST_DIR}" "${BUILD_DIR}" "${STUB_DIR}"

# ---------------------------------------------------------
# 1. Create Zig cross-compiler wrappers for macOS (.o only)
# ---------------------------------------------------------
cat >"${BUILD_DIR}/zig-macos-arm64" <<'INNER'
#!/bin/sh
exec zig cc -target aarch64-macos "$@"
INNER

cat >"${BUILD_DIR}/zig-macos-x64" <<'INNER'
#!/bin/sh
exec zig cc -target x86_64-macos "$@"
INNER
chmod +x "${BUILD_DIR}/zig-macos-arm64" "${BUILD_DIR}/zig-macos-x64"

LIBSYS_DIR=$(find ~/.cache/zig /usr/lib/zig -name "libSystem.tbd" -printf '%h\n' 2>/dev/null | head -n1)
if [ -z "${LIBSYS_DIR}" ]; then
  echo 'int main(){}' | zig cc -target aarch64-macos -x c - -o "${BUILD_DIR}/zig_stub" && rm -f "${BUILD_DIR}/zig_stub"
  LIBSYS_DIR=$(find ~/.cache/zig /usr/lib/zig -name "libSystem.tbd" -printf '%h\n' 2>/dev/null | head -n1)
fi

# ---------------------------------------------------------
# 2. Build/repack static raylib archives (once)
# ---------------------------------------------------------
WIN_LIB="${BUILD_DIR}/libraylib_win64.a"
if [ ! -f "${WIN_LIB}" ]; then
  echo "==> Building patched raylib for Windows (x86_64)..."
  mkdir -p "${BUILD_DIR}/obj_win64"
  for f in rcore rshapes rtextures rtext rmodels raudio rglfw; do
    x86_64-w64-mingw32-gcc -Os -ffunction-sections -fdata-sections -DPLATFORM_DESKTOP -D_GLFW_WIN32 \
      -I"${NAYLIB_DIR}" -I"${NAYLIB_DIR}/external/glfw/include" \
      -c "${NAYLIB_DIR}/${f}.c" -o "${BUILD_DIR}/obj_win64/${f}.o"
  done
  x86_64-w64-mingw32-ar rcs "${WIN_LIB}" "${BUILD_DIR}/obj_win64"/*.o
fi

if [ ! -f "${BUILD_DIR}/libraylib_macos_arm64_clean.a" ]; then
  llvm-lipo "${BUILD_DIR}/macos_raylib/libraylib.a" -thin arm64 -output "${BUILD_DIR}/libraylib_macos_arm64_raw.a"
  llvm-lipo "${BUILD_DIR}/macos_raylib/libraylib.a" -thin x86_64 -output "${BUILD_DIR}/libraylib_macos_amd64_raw.a"

  mkdir -p "${BUILD_DIR}/repack_arm64" "${BUILD_DIR}/repack_amd64"
  (cd "${BUILD_DIR}/repack_arm64" && llvm-ar x ../libraylib_macos_arm64_raw.a && llvm-ar rcs ../libraylib_macos_arm64_clean.a *.o)
  (cd "${BUILD_DIR}/repack_amd64" && llvm-ar x ../libraylib_macos_amd64_raw.a && llvm-ar rcs ../libraylib_macos_amd64_clean.a *.o)
fi

# Generate exact .tbd stubs from undefined symbols in libraylib_macos_arm64_clean.a
python3 - <<PY
import subprocess, os, re

stub_dir = "${STUB_DIR}"
lib_a = "${BUILD_DIR}/libraylib_macos_arm64_clean.a"
libsystem_tbd = "${LIBSYS_DIR}/libSystem.tbd"

# Read symbols already provided by Zig's libSystem.tbd
sys_text = open(libsystem_tbd).read()

raw = subprocess.check_output(["llvm-nm", "-u", "-j", "${BUILD_DIR}/libraylib_macos_arm64_clean.a", "${BUILD_DIR}/libraylib_macos_amd64_clean.a"], text=True).splitlines()
undef = sorted(set(s.strip() for s in raw if s.strip()))

objc_syms = []
objc_classes = []
objc_ivars = []
fw_syms = {
    "CoreFoundation": [],
    "CoreGraphics": [],
    "IOKit": [],
    "CoreVideo": [],
    "CoreAudio": [],
    "AudioToolbox": [],
    "OpenGL": [],
    "Cocoa": [],
    "AppKit": [],
    "Foundation": [],
}

for s in undef:
    # Skip symbols already in libSystem.tbd (without leading underscore)
    if s in set(re.findall(r"'([^']+)'", sys_text)):
        continue
    if s.startswith("_OBJC_CLASS_\$_"):
        objc_classes.append(s[len("_OBJC_CLASS_\$_"):])
    elif s.startswith("_OBJC_METACLASS_\$_"):
        pass
    elif s.startswith("_OBJC_IVAR_\$_"):
        objc_ivars.append(s[len("_OBJC_IVAR_\$_"):])
    elif s.startswith("_objc_") or s in ("__objc_empty_cache", "___CFConstantStringClassReference"):
        if "CFConstantString" in s:
            fw_syms["CoreFoundation"].append(s)
        else:
            objc_syms.append(s)
    elif s.startswith("_CF") or s.startswith("_kCF"):
        fw_syms["CoreFoundation"].append(s)
    elif s.startswith("_CG"):
        fw_syms["CoreGraphics"].append(s)
    elif s.startswith("_IO") or s.startswith("_kIO"):
        fw_syms["IOKit"].append(s)
    elif s.startswith("_CV"):
        fw_syms["CoreVideo"].append(s)
    elif s.startswith("_Audio"):
        if any(k in s for k in ("AudioObject", "AudioDevice", "AudioHardware", "AudioUnit")):
            fw_syms["CoreAudio"].append(s)
        else:
            fw_syms["AudioToolbox"].append(s)
    elif s.startswith("_CGL") or s.startswith("_gl"):
        fw_syms["OpenGL"].append(s)
    else:
        fw_syms["AppKit"].append(s)

# Write libobjc.tbd
with open(f"{stub_dir}/libobjc.tbd", "w") as f:
    f.write("--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-macos, x86_64-macos ]\ninstall-name: '/usr/lib/libobjc.A.dylib'\nexports:\n  - targets: [ arm64-macos, x86_64-macos ]\n")
    if objc_syms:
        f.write("    symbols: [ " + ", ".join(f"'{x}'" for x in objc_syms) + " ]\n")
    f.write("...\n")

# Write framework .tbd files
for fw, syms in fw_syms.items():
    os.makedirs(f"{stub_dir}/{fw}.framework", exist_ok=True)
    ver = "C" if fw in ("Foundation", "AppKit") else "A"
    with open(f"{stub_dir}/{fw}.framework/{fw}.tbd", "w") as f:
        f.write(f"--- !tapi-tbd\ntbd-version: 4\ntargets: [ arm64-macos, x86_64-macos ]\ninstall-name: '/System/Library/Frameworks/{fw}.framework/Versions/{ver}/{fw}'\nexports:\n  - targets: [ arm64-macos, x86_64-macos ]\n")
        if syms:
            f.write("    symbols: [ " + ", ".join(f"'{x}'" for x in syms) + " ]\n")
        if fw == "Foundation" and "NSNumber" in objc_classes:
            f.write("    objc-classes: [ 'NSNumber' ]\n")
        if fw == "AppKit" and objc_classes:
            f.write("    objc-classes: [ " + ", ".join(f"'{x}'" for x in objc_classes) + " ]\n")
        if fw == "AppKit" and objc_ivars:
            f.write("    objc-ivars: [ " + ", ".join(f"'{x}'" for x in objc_ivars) + " ]\n")
        f.write("...\n")
PY

# ---------------------------------------------------------
# 3. Build Linux (x86_64) + strip
# ---------------------------------------------------------
echo "==> Building Linux (x86_64)..."
nim c -d:release -d:danger --opt:size \
  --passC:"-ffunction-sections -fdata-sections" --passL:"-Wl,--gc-sections" \
  --nimcache:"${BUILD_DIR}/cache_linux" \
  -o:"${DIST_DIR}/${APP_NAME}_linux_x64" \
  "${SRC}"
strip -s "${DIST_DIR}/${APP_NAME}_linux_x64"

# ---------------------------------------------------------
# 4. Build Windows (x86_64 .exe) + strip
# ---------------------------------------------------------
echo "==> Building Windows (x86_64)..."
nim c -d:release -d:danger -d:useExternalRaylib --opt:size \
  --passC:"-ffunction-sections -fdata-sections" \
  --os:windows --cpu:amd64 \
  --gcc.exe:x86_64-w64-mingw32-gcc \
  --gcc.linkerexe:x86_64-w64-mingw32-gcc \
  --passL:"-Wl,--gc-sections ${WIN_LIB} -static -lopengl32 -lgdi32 -lwinmm" \
  --nimcache:"${BUILD_DIR}/cache_win64" \
  -o:"${DIST_DIR}/${APP_NAME}_win64.exe" \
  "${SRC}"
x86_64-w64-mingw32-strip -s "${DIST_DIR}/${APP_NAME}_win64.exe"

# ---------------------------------------------------------
# 5. Build separate macOS binaries (arm64 & x64) + dead_strip
# ---------------------------------------------------------
for ARCH in arm64 amd64; do
  WRAPPER="${BUILD_DIR}/zig-macos-arm64"
  LLD_ARCH="arm64"
  if [ "${ARCH}" = "amd64" ]; then
    WRAPPER="${BUILD_DIR}/zig-macos-x64"
    LLD_ARCH="x86_64"
  fi
  OUT_BIN="${DIST_DIR}/${APP_NAME}_macos_${ARCH}"
  MAC_LIB="${BUILD_DIR}/libraylib_macos_${ARCH}_clean.a"

  echo "==> Building macOS (${ARCH})..."
  nim c --noLinking -d:release -d:danger -d:useExternalRaylib --opt:size \
    --os:macosx --cpu:"${ARCH}" \
    --cc:clang --clang.exe:"${WRAPPER}" \
    --passC:-Wno-implicit-function-declaration \
    --nimcache:"${BUILD_DIR}/cache_macos_${ARCH}" \
    "${SRC}"

  ld64.lld -Z -arch "${LLD_ARCH}" -platform_version macos 12.0.0 15.0.0 \
    -dead_strip \
    -L"${STUB_DIR}" -F"${STUB_DIR}" \
    -o "${OUT_BIN}" \
    "${BUILD_DIR}/cache_macos_${ARCH}"/*.o \
    "${MAC_LIB}" \
    -L"${LIBSYS_DIR}" -lSystem -lobjc \
    -needed_framework CoreFoundation -framework CoreGraphics -framework Cocoa -needed_framework Foundation \
    -framework IOKit -framework CoreVideo -framework CoreAudio \
    -framework AudioToolbox -framework OpenGL \
    -needed_framework CoreFoundation \
    -needed_framework CoreGraphics \
    -needed_framework Cocoa -needed_framework AppKit \
    -needed_framework Foundation \
    -needed_framework IOKit \
    -needed_framework CoreVideo \
    -needed_framework CoreAudio \
    -needed_framework AudioToolbox \
    -needed_framework OpenGL

  llvm-strip -x "${OUT_BIN}"
  command -v ldid >/dev/null && ldid -S "${OUT_BIN}" || true
done

# ---------------------------------------------------------
# 6. Package individual & unified multi-OS release archives
# ---------------------------------------------------------
echo "==> Packaging release archives..."
rm -f "${DIST_DIR}/${PKG_PREFIX}"_*.tar.xz "${DIST_DIR}/${PKG_PREFIX}"_*.zip

XZ_OPT="-9e" tar -cJf "${DIST_DIR}/${PKG_PREFIX}_linux_x64.tar.xz" \
  -C "${DIST_DIR}" "${APP_NAME}_linux_x64" \
  -C "${PWD}" "${ASSETS[@]}"

zip -9 -q -j "${DIST_DIR}/${PKG_PREFIX}_win64.zip" \
  "${DIST_DIR}/${APP_NAME}_win64.exe" "${ASSETS[@]}"

for ARCH in arm64 amd64; do
  XZ_OPT="-9e" tar -cJf "${DIST_DIR}/${PKG_PREFIX}_macos_${ARCH}.tar.xz" \
    -C "${DIST_DIR}" "${APP_NAME}_macos_${ARCH}" \
    -C "${PWD}" "${ASSETS[@]}"
done

XZ_OPT="-9e" tar -cJf "${DIST_DIR}/${PKG_PREFIX}_all_os.tar.xz" \
  -C "${DIST_DIR}" \
  "${APP_NAME}_linux_x64" \
  "${APP_NAME}_win64.exe" \
  "${APP_NAME}_macos_arm64" \
  "${APP_NAME}_macos_amd64" \
  -C "${PWD}" "${ASSETS[@]}"

echo "==> Done! Packaged archives in ${DIST_DIR}/:"
ls -lh "${DIST_DIR}/${PKG_PREFIX}"_*
