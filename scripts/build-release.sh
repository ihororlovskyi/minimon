#!/usr/bin/env sh
set -e

USAGE="usage: build-release.sh <version> [--rc <number>]"
REQUESTED_VERSION="${1:?$USAGE}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# --rc builds a local release candidate into build/rc without packaging it.
PRERELEASE=""
if [ "$#" -gt 1 ]; then
  if [ "$#" -ne 3 ] || [ "$2" != --rc ] || ! printf '%s\n' "$3" | grep -Eq '^[1-9][0-9]*$'; then
    echo "$USAGE" >&2
    exit 1
  fi
  PRERELEASE="rc$3"
  # The stamped commit must describe what is built.
  if [ -n "$(git -C "$ROOT" status --porcelain)" ]; then
    echo "Commit or remove local changes before building a release candidate." >&2
    exit 1
  fi
fi
COMMIT=$(git -C "$ROOT" rev-parse --short=7 HEAD)
# CFBundleVersion only has to grow. The commit time does, also across a squash.
BUILD_NUMBER=$(git -C "$ROOT" log -1 --format=%ct)
# The generated project gets its version from project.yml. A release tag
# must match it rather than silently overriding both bundle versions.
SETTINGS=$(xcodebuild -project "$ROOT/minimon.xcodeproj" -target minimon -configuration Release -showBuildSettings)
VERSION=$(printf '%s\n' "$SETTINGS" | awk '$1 == "MARKETING_VERSION" {print $3; exit}')
if ! printf '%s\n' "$VERSION" | grep -Eq '^0[.]0[.][1-9][0-9]*$' || [ "$REQUESTED_VERSION" != "$VERSION" ]; then
  echo "Expected the project version $VERSION (0.0.N). Check project.yml and regenerate with xcodegen." >&2
  exit 1
fi
BUILD_DIR="$ROOT/build"
if [ -n "$PRERELEASE" ]; then
  BUILD_DIR="$ROOT/build/rc"
fi
ARCHIVE="$BUILD_DIR/minimon.xcarchive"
EXPORT_DIR="$BUILD_DIR/export"
ZIP="$BUILD_DIR/minimon-$VERSION.zip"

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR"

xcodebuild \
  -project "$ROOT/minimon.xcodeproj" \
  -scheme minimon \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath "$ARCHIVE" \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=NO \
  archive

xcodebuild \
  -exportArchive \
  -archivePath "$ARCHIVE" \
  -exportPath "$EXPORT_DIR" \
  -exportOptionsPlist "$ROOT/scripts/ExportOptions.plist"

APP="$EXPORT_DIR/MiniMon.app"

# Stamp the build metadata before signing — editing Info.plist afterwards breaks
# the signature.
PLIST="$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :AppBuildDate string $(date -u +%Y-%m-%d)" "$PLIST"
/usr/libexec/PlistBuddy -c "Add :AppCommit string $COMMIT" "$PLIST"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD_NUMBER" "$PLIST"
if [ -n "$PRERELEASE" ]; then
  /usr/libexec/PlistBuddy -c "Add :AppPrerelease string $PRERELEASE" "$PLIST"
fi

codesign --force --deep --sign - "$APP"

if [ -n "$PRERELEASE" ]; then
  mv "$APP" "$BUILD_DIR/MiniMon.app"
  rm -rf "$ARCHIVE" "$EXPORT_DIR"
  echo "VERSION=$VERSION-$PRERELEASE"
  echo "APP=$BUILD_DIR/MiniMon.app"
  exit 0
fi

ditto -c -k --keepParent "$APP" "$ZIP"
SHA=$(shasum -a 256 "$ZIP" | awk '{print $1}')

echo "VERSION=$VERSION"
echo "ZIP=$ZIP"
echo "SHA256=$SHA"
