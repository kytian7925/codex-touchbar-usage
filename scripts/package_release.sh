#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
VERSION="${VERSION:-$(/usr/bin/plutil -extract CFBundleShortVersionString raw "${PLUGIN_DIR}/helper/CodexTouchBarHelper/AppBundle/Info.plist")}"
ARCH="$(uname -m)"
DIST_DIR="${DIST_DIR:-${PLUGIN_DIR}/dist}"
mkdir -p "${DIST_DIR}"
DIST_DIR="$(cd "${DIST_DIR}" && pwd)"
PACKAGE_NAME="CodexTouchBarUsage-v${VERSION}-${ARCH}"
STAGE_DIR="${DIST_DIR}/stage/${PACKAGE_NAME}"
APP_DIR="${STAGE_DIR}/CodexTouchBarHelper.app"
ZIP_PATH="${DIST_DIR}/${PACKAGE_NAME}.zip"

rm -rf "${DIST_DIR}/stage"
mkdir -p "${STAGE_DIR}"

APP_DIR="${APP_DIR}" "${PLUGIN_DIR}/scripts/build_touchbar_helper.sh"
SIGNING_IDENTITY="${DEVELOPER_ID_APPLICATION:--}"
NOTARY_PROFILE="${APPLE_NOTARY_PROFILE:-}"
if [[ -n "${NOTARY_PROFILE}" && "${SIGNING_IDENTITY}" == "-" ]]; then
  echo "Notarization requires a Developer ID Application signing identity." >&2
  exit 2
fi

/usr/bin/xattr -cr "${APP_DIR}"
if [[ "${SIGNING_IDENTITY}" == "-" ]]; then
  /usr/bin/codesign --force --sign - "${APP_DIR}"
else
  /usr/bin/codesign --force --options runtime --timestamp --sign "${SIGNING_IDENTITY}" "${APP_DIR}"
fi
/usr/bin/codesign --verify --strict --verbose=1 "${APP_DIR}"

if [[ -n "${NOTARY_PROFILE}" ]]; then
  NOTARY_STAGE="$(mktemp -d "${TMPDIR:-/tmp}/touchbar-notary.XXXXXXXX")"
  trap 'rm -rf "${NOTARY_STAGE}"' EXIT
  /usr/bin/ditto -c -k --keepParent "${APP_DIR}" "${NOTARY_STAGE}/app.zip"
  /usr/bin/xcrun notarytool submit "${NOTARY_STAGE}/app.zip" --keychain-profile "${NOTARY_PROFILE}" --wait
  /usr/bin/xcrun stapler staple "${APP_DIR}"
  /usr/bin/xcrun stapler validate "${APP_DIR}"
fi

cp "${PLUGIN_DIR}/packaging/install_release.sh" "${STAGE_DIR}/install.sh"
cp "${PLUGIN_DIR}/scripts/uninstall_touchbar_helper.sh" "${STAGE_DIR}/uninstall.sh"
cp "${PLUGIN_DIR}/packaging/README.txt" "${STAGE_DIR}/README.txt"
chmod +x "${STAGE_DIR}/install.sh" "${STAGE_DIR}/uninstall.sh"

rm -f "${ZIP_PATH}" "${ZIP_PATH}.sha256"
(
  cd "${DIST_DIR}/stage"
  /usr/bin/ditto -c -k --sequesterRsrc --keepParent "${PACKAGE_NAME}" "${ZIP_PATH}"
)
(
  cd "${DIST_DIR}"
  /usr/bin/shasum -a 256 "$(basename "${ZIP_PATH}")" > "$(basename "${ZIP_PATH}").sha256"
)

echo "Created ${ZIP_PATH}"
echo "Created ${ZIP_PATH}.sha256"
