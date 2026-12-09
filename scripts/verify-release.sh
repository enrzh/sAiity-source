#!/bin/bash
# Verify a built app bundle before it is archived, notarised, or uploaded.
set -euo pipefail
cd "$(dirname "$0")/.."

APP="${1:-build/Syllivra.app}"
EXPECTED_VERSION="${2:-}"
[ -d "$APP" ] || { echo "FATAL: app bundle not found: $APP" >&2; exit 1; }

PLIST="$APP/Contents/Info.plist"
[ -f "$PLIST" ] || { echo "FATAL: Info.plist is missing." >&2; exit 1; }
plutil -lint "$PLIST" >/dev/null
executable=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$PLIST")
version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST")
build=$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$PLIST")
binary="$APP/Contents/MacOS/$executable"
[ -x "$binary" ] || { echo "FATAL: executable is missing: $binary" >&2; exit 1; }
[ -z "$EXPECTED_VERSION" ] || [ "$version" = "$EXPECTED_VERSION" ] || {
    echo "FATAL: version is $version, expected $EXPECTED_VERSION." >&2
    exit 1
}
[ "$build" != "1" ] || {
    echo "FATAL: bundle build number was not stamped." >&2
    exit 1
}

find "$APP/Contents" -type f -name '*.metallib' -size +0c -print -quit | grep -q . || {
    echo "FATAL: no non-empty MLX Metal library is bundled." >&2
    exit 1
}

# No test-only code may ship. The app target has none: test seams are injected
# through initialisers, and test helpers live in the test target. These markers
# are what such code would leave in the executable if it came back.
#
# `grep -c`, not `grep -q`: `grep -q` exits on the first match, `strings` then
# dies with SIGPIPE writing the rest of a 70 MB binary, and `set -o pipefail`
# turns that into a non-zero pipeline status — so the `if` took the else branch
# and printed "release verification passed" with the hook sitting right there.
# `grep -c` reads the whole stream and cannot be killed early.
if [ "$(strings "$binary" | grep -cE 'ForTests|SYLLIVRA_TEST_HOOKS|SYLLIVRA_AUTOSTART' || true)" != "0" ]; then
    echo "FATAL: test-only code is present in the release executable." >&2
    exit 1
fi
if [ -n "$(/usr/libexec/PlistBuddy -c "Print :SyllivraTestHooks" "$PLIST" 2>/dev/null || true)" ]; then
    echo "FATAL: this bundle is stamped as a test-hook build." >&2
    exit 1
fi

codesign --verify --deep --strict --verbose=2 "$APP" >/dev/null
"$binary" --version >/dev/null
echo "release verification passed: $APP ($version/$build)"
