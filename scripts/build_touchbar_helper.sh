#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
PACKAGE_DIR="${PLUGIN_DIR}/helper/CodexTouchBarHelper"
APP_DIR="${APP_DIR:-${HOME}/Applications/CodexTouchBarHelper.app}"
CONFIGURATION="${CONFIGURATION:-release}"
MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-12.0}"
CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-${TMPDIR:-/tmp}/codex-touchbar-clang-cache}"
export CLANG_MODULE_CACHE_PATH MACOSX_DEPLOYMENT_TARGET

if ! command -v swift >/dev/null 2>&1; then
  echo "Swift is required. Install Xcode Command Line Tools, then rerun this script." >&2
  exit 3
fi

if /usr/bin/xcrun --sdk macosx --show-sdk-platform-path >/dev/null 2>&1 \
  && swift build -c "${CONFIGURATION}" --package-path "${PACKAGE_DIR}"; then
  BIN_DIR="$(swift build -c "${CONFIGURATION}" --package-path "${PACKAGE_DIR}" --show-bin-path)"
  BINARY="${BIN_DIR}/CodexTouchBarHelper"
else
  echo "SwiftPM is unavailable in this toolchain; falling back to direct swiftc build." >&2
  DIRECT_BUILD_DIR="${PACKAGE_DIR}/.build/direct-${CONFIGURATION}"
  TARGET_TRIPLE="$(uname -m)-apple-macosx${MACOSX_DEPLOYMENT_TARGET}"
  rm -rf "${DIRECT_BUILD_DIR}"
  mkdir -p "${DIRECT_BUILD_DIR}"

  swiftc \
    -target "${TARGET_TRIPLE}" \
    -parse-as-library \
    -emit-library \
    -static \
    -emit-module \
    -module-name CodexTouchBarCore \
    "${PACKAGE_DIR}"/Sources/CodexTouchBarCore/*.swift \
    -emit-module-path "${DIRECT_BUILD_DIR}/CodexTouchBarCore.swiftmodule" \
    -o "${DIRECT_BUILD_DIR}/libCodexTouchBarCore.a"

  swiftc \
    -target "${TARGET_TRIPLE}" \
    -I "${DIRECT_BUILD_DIR}" \
    -L "${DIRECT_BUILD_DIR}" \
    -lCodexTouchBarCore \
    "${PACKAGE_DIR}"/Sources/CodexTouchBarHelper/*.swift \
    -o "${DIRECT_BUILD_DIR}/CodexTouchBarHelper"

  BINARY="${DIRECT_BUILD_DIR}/CodexTouchBarHelper"
fi

if [[ ! -x "${BINARY}" ]]; then
  echo "Missing built helper binary: ${BINARY}" >&2
  exit 1
fi

rm -rf "${APP_DIR}"
mkdir -p "${APP_DIR}/Contents/MacOS" "${APP_DIR}/Contents/Resources"
cp "${BINARY}" "${APP_DIR}/Contents/MacOS/CodexTouchBarHelper"
cp "${PACKAGE_DIR}/AppBundle/Info.plist" "${APP_DIR}/Contents/Info.plist"
PET_DESTINATION="${APP_DIR}/Contents/Resources/CodexPet.webp"
PET_SOURCE="${PACKAGE_DIR}/AppBundle/Resources/CodexPet.webp"
PET_SHA256="5cd7af9cfeae88fe9c6e47a72460e0dc4c6fb04baf7fdc6cca14a212f0bf44d1"

if [[ -f "${PET_SOURCE}" ]]; then
  cp "${PET_SOURCE}" "${PET_DESTINATION}"
else
  curl --silent --show-error --fail --proto '=https' --max-time 15 \
    'https://cdn.openai.com/c6d7b0d0-3abf-40b5-9d0c-ecd2b9364692/codex-spritesheet-v4.webp' \
    -o "${PET_DESTINATION}" || true
fi
if ! printf '%s  %s\n' "${PET_SHA256}" "${PET_DESTINATION}" | shasum -a 256 -c --status; then
  rm -f "${PET_DESTINATION}"
  echo "Codex pet art is unavailable. The Touch Bar will use a terminal icon." >&2
fi

chmod +x "${APP_DIR}/Contents/MacOS/CodexTouchBarHelper"

echo "Built ${APP_DIR}"
