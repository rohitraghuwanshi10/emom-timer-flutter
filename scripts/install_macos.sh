#!/usr/bin/env bash
set -euo pipefail

export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="ChronoPulse Active.app"
APP_SRC="$REPO_ROOT/build/macos/Build/Products/Release/$APP_NAME"
APP_DST="/Applications/$APP_NAME"

cd "$REPO_ROOT"

GIT_SHA="$(git rev-parse --short HEAD)"
echo "Building $APP_NAME (commit $GIT_SHA, ad-hoc signed — no expiration)..."
flutter build macos --release --dart-define="GIT_SHA=$GIT_SHA"

if [[ ! -d "$APP_SRC" ]]; then
  echo "Error: expected build output at $APP_SRC" >&2
  exit 1
fi

codesign --verify --deep --strict "$APP_SRC"

if pgrep -x "ChronoPulse Active" >/dev/null 2>&1; then
  echo "Quitting running ChronoPulse Active..."
  osascript -e 'tell application "ChronoPulse Active" to quit' || true
  sleep 1
fi

echo "Installing to $APP_DST..."
STAGE_DST="/Applications/.${APP_NAME}.new.$$"
rm -rf "$STAGE_DST"
ditto "$APP_SRC" "$STAGE_DST"
rm -rf "$APP_DST"
mv "$STAGE_DST" "$APP_DST"

codesign --verify --deep --strict "$APP_DST"
echo "Installed $APP_NAME ($GIT_SHA) to $APP_DST (ad-hoc signed, does not expire)."
