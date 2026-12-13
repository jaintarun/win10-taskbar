#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="Win10Taskbar"
VERSION="${WIN10_TASKBAR_VERSION:-0.2.0}"
BUILD_NUMBER="${WIN10_TASKBAR_BUILD:-2}"
CONFIG="${1:-release}"
ARCH="$(uname -m)"
APP_BUNDLE="${ROOT_DIR}/dist/${APP_NAME}.app"
CONTENTS_DIR="${APP_BUNDLE}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
ICON_FILE="${ROOT_DIR}/Resources/AppIcon.icns"

cd "${ROOT_DIR}"

if [[ ! -f "${ICON_FILE}" ]]; then
    echo "Generating AppIcon.icns..."
    swift "${ROOT_DIR}/scripts/generate-icon.swift" "${ICON_FILE}"
fi

echo "Building ${APP_NAME} v${VERSION} (${CONFIG}, ${ARCH})..."
if [[ "${CONFIG}" == "release" ]]; then
    swift build -c release
    BIN_PATH="${ROOT_DIR}/.build/release/${APP_NAME}"
else
    swift build
    BIN_PATH="${ROOT_DIR}/.build/debug/${APP_NAME}"
fi

rm -rf "${APP_BUNDLE}"
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${BIN_PATH}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"
cp "${ICON_FILE}" "${RESOURCES_DIR}/AppIcon.icns"

cat > "${CONTENTS_DIR}/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>Win10Taskbar</string>
    <key>CFBundleExecutable</key>
    <string>Win10Taskbar</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.win10taskbar</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Win10Taskbar</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSAccessibilityUsageDescription</key>
    <string>Win10Taskbar uses Accessibility to list open windows, read live window titles, switch between windows, and reserve space above the taskbar.</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 Win10Taskbar contributors. MIT License.</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSScreenCaptureUsageDescription</key>
    <string>Win10Taskbar optionally uses Screen Recording to render live window thumbnail previews when hovering taskbar tiles.</string>
</dict>
</plist>
EOF

plutil -lint "${CONTENTS_DIR}/Info.plist" >/dev/null

SIGN_IDENTITY="${WIN10_TASKBAR_SIGN_IDENTITY:-}"
if [[ -z "${SIGN_IDENTITY}" ]]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application:/ {print $2; exit}')"
fi
if [[ -z "${SIGN_IDENTITY}" ]]; then
    SIGN_IDENTITY="-"
fi

echo "Code signing ${APP_BUNDLE} with identity: ${SIGN_IDENTITY}"
if [[ "${SIGN_IDENTITY}" == "-" ]]; then
    codesign --force --sign - "${APP_BUNDLE}"
else
    codesign --force --options runtime --timestamp --sign "${SIGN_IDENTITY}" "${APP_BUNDLE}"
fi

codesign --verify --deep --strict --verbose=2 "${APP_BUNDLE}"

if [[ "${2:-}" == "--package" ]]; then
    ZIP_PATH="${ROOT_DIR}/dist/${APP_NAME}-${VERSION}-${ARCH}.zip"
    DMG_PATH="${ROOT_DIR}/dist/${APP_NAME}-${VERSION}-${ARCH}.dmg"
    SUMS_PATH="${ROOT_DIR}/dist/SHA256SUMS.txt"

    rm -f "${ZIP_PATH}" "${DMG_PATH}" "${SUMS_PATH}"

    echo "Creating release ZIP: ${ZIP_PATH}"
    ditto -c -k --sequesterRsrc --keepParent "${APP_BUNDLE}" "${ZIP_PATH}"

    echo "Creating release DMG: ${DMG_PATH}"
    DMG_STAGE="$(mktemp -d)"
    trap 'rm -rf "${DMG_STAGE}"' EXIT
    cp -R "${APP_BUNDLE}" "${DMG_STAGE}/"
    ln -s /Applications "${DMG_STAGE}/Applications"
    hdiutil create -volname "${APP_NAME} ${VERSION}" -srcfolder "${DMG_STAGE}" -ov -format UDZO "${DMG_PATH}" >/dev/null

    (cd "${ROOT_DIR}/dist" && shasum -a 256 "$(basename "${ZIP_PATH}")" "$(basename "${DMG_PATH}")" > "${SUMS_PATH}")
    echo "Release artifacts ready:"
    ls -lh "${ZIP_PATH}" "${DMG_PATH}" "${SUMS_PATH}"
fi

echo "Built: ${APP_BUNDLE}"
