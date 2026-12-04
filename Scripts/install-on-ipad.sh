#!/bin/sh
set -eu

[ "${ACTION:-}" = build ] && [ "${PLATFORM_NAME:-}" = iphoneos ] || exit 0
[ -n "${OPENPAD_INSTALL_DEVICE:-}" ] && [ "${CODE_SIGNING_ALLOWED:-}" = YES ] || exit 0

# A concrete Xcode destination takes precedence over the local default iPad.
if [ -n "${TARGET_DEVICE_IDENTIFIER:-}" ] && [ "$TARGET_DEVICE_IDENTIFIER" != "$OPENPAD_INSTALL_DEVICE" ]; then
    exit 0
fi

app="$TARGET_BUILD_DIR/$FULL_PRODUCT_NAME"
/usr/bin/codesign --verify --strict "$app"
exec /usr/bin/xcrun devicectl device install app --timeout 60 --device "$OPENPAD_INSTALL_DEVICE" "$app"
