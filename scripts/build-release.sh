#!/usr/bin/env sh
set -e

USAGE="usage: build-release.sh <version> [--rc <number>]"
REQUESTED_VERSION="${1:?$USAGE}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

# --rc builds a local release candidate into build/rc without packaging it. Candidates are
# signed with one certificate. MINIMON_SIGN_IDENTITY takes another one, or - for ad-hoc.
PRERELEASE=""
IDENTITY=-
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
  # Ihor Orlovskyi Apps, self-signed: only its owner has the key.
  IDENTITY=${MINIMON_SIGN_IDENTITY:-6F1E8FF369386FA1119416700E2D41F0DDA487DF}
  if [ "$IDENTITY" != - ]; then
    case "$(security find-identity -p codesigning)" in
      *"$IDENTITY"*) ;;
      *)
        echo "No certificate $IDENTITY in the keychain. Set MINIMON_SIGN_IDENTITY to yours, or to - for an ad-hoc signature." >&2
        exit 1
        ;;
    esac
  fi
fi
COMMIT=$(git -C "$ROOT" rev-parse --short=7 HEAD)
# CFBundleVersion only has to grow, also between two candidates of one commit.
BUILD_NUMBER=$(date -u +%s)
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
  # A fresh folder per candidate, so a failed build leaves the previous one in place.
  mkdir -p "$ROOT/build/rc"
  BUILD_DIR=$(mktemp -d "$ROOT/build/rc-stage.XXXXXX")
fi
ARCHIVE="$BUILD_DIR/minimon.xcarchive"
EXPORT_DIR="$BUILD_DIR/export"
ZIP="$BUILD_DIR/minimon-$VERSION.zip"

if [ -z "$PRERELEASE" ]; then
  # Move the previous outputs aside. Release candidates in build/ stay.
  mkdir -p "$BUILD_DIR"
  OLD=$(mktemp -d "$BUILD_DIR/previous-release.XXXXXX")
  for output in "$ARCHIVE" "$EXPORT_DIR" "$ZIP"; do
    if [ -e "$output" ]; then
      mv "$output" "$OLD/"
    fi
  done
fi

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

codesign --force --deep --sign "$IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"

if [ -n "$PRERELEASE" ]; then
  RC_APP="$ROOT/build/rc/MiniMon.app"
  if [ -e "$RC_APP" ]; then
    mv "$RC_APP" "$BUILD_DIR/previous-MiniMon.app"
  fi
  mv "$APP" "$RC_APP"
  echo "VERSION=$VERSION-$PRERELEASE"
  echo "APP=$RC_APP"
  exit 0
fi

ditto -c -k --keepParent "$APP" "$ZIP"
SHA=$(shasum -a 256 "$ZIP" | awk '{print $1}')

echo "VERSION=$VERSION"
echo "ZIP=$ZIP"
echo "SHA256=$SHA"
