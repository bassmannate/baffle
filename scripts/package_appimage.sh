#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

BUNDLE_DIR="${REPO_ROOT}/build/linux/x64/release/bundle"
ICON_SRC="${REPO_ROOT}/linux/packaging/baffle.png"
OUT_DIR="${2:-${REPO_ROOT}/dist}"

# Resolve version from optional 1st argument or pubspec.yaml (semver without +build).
if [[ -n "${1:-}" ]]; then
  VERSION="${1#v}"
else
  VERSION="$(sed -nE 's/^version:[[:space:]]*([^+[:space:]]+).*/\1/p' "${REPO_ROOT}/pubspec.yaml" | head -n 1)"
fi

if [[ -z "${VERSION}" ]]; then
  echo "Error: Could not determine application version." >&2
  exit 1
fi

if [[ ! -x "${BUNDLE_DIR}/baffle" ]]; then
  echo "Error: Release bundle not found at ${BUNDLE_DIR}." >&2
  echo "Run 'flutter build linux --release' first." >&2
  exit 1
fi

if [[ ! -s "${ICON_SRC}" ]]; then
  echo "Error: 256x256 PNG icon not found at ${ICON_SRC}." >&2
  exit 1
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/baffle-appimage.XXXXXX")"
cleanup() {
  rm -rf "${WORK_DIR}"
}
trap cleanup EXIT

APPDIR="${WORK_DIR}/AppDir"
TOOLS_DIR="${APPIMAGE_TOOLS_CACHE:-${WORK_DIR}/tools}"
VERIFY_DIR="${WORK_DIR}/verify"

mkdir -p \
  "${APPDIR}/usr/bin" \
  "${APPDIR}/usr/share/applications" \
  "${APPDIR}/usr/share/icons/hicolor/256x256/apps" \
  "${TOOLS_DIR}" \
  "${VERIFY_DIR}" \
  "${OUT_DIR}"

# Copy Flutter Linux release bundle contents (baffle, data/, lib/) into AppDir/usr/bin/.
# Note: libasound.so.2 is intentionally NOT bundled so the AppImage resolves
# against the host system's ALSA/PipeWire audio stack (standard AppImage practice).
cp -a "${BUNDLE_DIR}/." "${APPDIR}/usr/bin/"

# Write AppRun without modifying PATH so host zenity/kdialog remain discoverable.
cat > "${APPDIR}/AppRun" <<'EOF'
#!/bin/sh
HERE="$(dirname "$(readlink -f "$0")")"
export LD_LIBRARY_PATH="$HERE/usr/bin/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
exec "$HERE/usr/bin/baffle" "$@"
EOF
chmod 0755 "${APPDIR}/AppRun"

# Write desktop entry at AppDir root and standard hicolor/applications location.
cat > "${APPDIR}/baffle.desktop" <<'EOF'
[Desktop Entry]
Type=Application
Name=Baffle
Comment=Impulse Response Converter & Manager
Exec=baffle
Icon=baffle
Terminal=false
Categories=AudioVideo;Audio;
EOF
cp "${APPDIR}/baffle.desktop" "${APPDIR}/usr/share/applications/baffle.desktop"

# Install 256x256 PNG icon and .DirIcon symlink.
cp "${ICON_SRC}" "${APPDIR}/baffle.png"
cp "${ICON_SRC}" "${APPDIR}/usr/share/icons/hicolor/256x256/apps/baffle.png"
ln -sf baffle.png "${APPDIR}/.DirIcon"

# Download appimagetool and static type2 runtime outside AppDir (reusing cached files if present).
APPIMAGETOOL_URL="https://github.com/AppImage/appimagetool/releases/download/continuous/appimagetool-x86_64.AppImage"
RUNTIME_URL="https://github.com/AppImage/type2-runtime/releases/download/continuous/runtime-x86_64"

APPIMAGETOOL_BIN="${TOOLS_DIR}/appimagetool-x86_64.AppImage"
RUNTIME_BIN="${TOOLS_DIR}/runtime-x86_64"

if [[ ! -x "${APPIMAGETOOL_BIN}" ]]; then
  echo "Downloading appimagetool-x86_64.AppImage..."
  curl -fsSL -o "${APPIMAGETOOL_BIN}" "${APPIMAGETOOL_URL}"
  chmod +x "${APPIMAGETOOL_BIN}"
fi

if [[ ! -s "${RUNTIME_BIN}" ]]; then
  echo "Downloading static runtime-x86_64..."
  curl -fsSL -o "${RUNTIME_BIN}" "${RUNTIME_URL}"
fi

OUT_DIR_ABS="$(cd "${OUT_DIR}" && pwd)"
OUT_APPIMAGE="${OUT_DIR_ABS}/Baffle-${VERSION}-x86_64.AppImage"
rm -f "${OUT_APPIMAGE}"

echo "Building ${OUT_APPIMAGE}..."
(
  cd "${TOOLS_DIR}"
  ARCH=x86_64 VERSION="${VERSION}" APPIMAGE_EXTRACT_AND_RUN=1 \
    ./appimagetool-x86_64.AppImage --runtime-file ./runtime-x86_64 \
    "${APPDIR}" "${OUT_APPIMAGE}"
)

chmod +x "${OUT_APPIMAGE}"

# Basic packaging sanity check: extract AppImage without FUSE and verify key files.
echo "Running AppImage extraction sanity check..."
(
  cd "${VERIFY_DIR}"
  "${OUT_APPIMAGE}" --appimage-extract >/dev/null
)

for required_file in \
  "${VERIFY_DIR}/squashfs-root/AppRun" \
  "${VERIFY_DIR}/squashfs-root/baffle.desktop" \
  "${VERIFY_DIR}/squashfs-root/baffle.png" \
  "${VERIFY_DIR}/squashfs-root/usr/bin/baffle"; do
  if [[ ! -s "${required_file}" ]]; then
    echo "Error: Sanity check failed — missing or empty ${required_file}" >&2
    exit 1
  fi
done

if [[ ! -x "${VERIFY_DIR}/squashfs-root/AppRun" || ! -x "${VERIFY_DIR}/squashfs-root/usr/bin/baffle" ]]; then
  echo "Error: Sanity check failed — AppRun or usr/bin/baffle is not executable" >&2
  exit 1
fi

if find "${VERIFY_DIR}/squashfs-root/usr/bin/lib" -maxdepth 1 -name 'libasound.so*' 2>/dev/null | grep -q .; then
  echo "Error: Sanity check failed — libasound.so must stay excluded so host ALSA/PipeWire is used." >&2
  exit 1
fi

ls -lh "${OUT_APPIMAGE}"
echo "AppImage packaging and sanity check succeeded."

