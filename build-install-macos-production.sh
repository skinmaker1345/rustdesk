#!/usr/bin/env bash
# Builds this fork and installs it in place of /Applications/RustDesk.app so the
# existing com.carriez.RustDesk service (LaunchDaemon) and server (LaunchAgent)
# run the forked binaries with the same ID, password and settings.
#
#   SKIP_BUILD=1 ./build-install-macos-production.sh   # reinstall the last build
set -euo pipefail

readonly REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly FLUTTER_BIN="${FLUTTER_BIN:-$HOME/Developer/flutter-3.44.9/bin/flutter}"
readonly RUST_BIN_DIR="${RUST_BIN_DIR:-$HOME/.rustup/toolchains/1.81.0-aarch64-apple-darwin/bin}"
readonly VCPKG_ROOT="${VCPKG_ROOT:-$HOME/vcpkg}"
readonly GNU_SED_BIN_DIR="${GNU_SED_BIN_DIR:-/opt/homebrew/opt/gnu-sed/libexec/gnubin}"
readonly SIGNING_IDENTITY="${SIGNING_IDENTITY:-Apple Development: Sunghyun Cho (9XZ7YFMATF)}"
readonly SKIP_BUILD="${SKIP_BUILD:-0}"
readonly DESTINATION="/Applications/RustDesk.app"
readonly OFFICIAL_BACKUP_DIR="${OFFICIAL_BACKUP_DIR:-$HOME/RustDesk-official-backup}"
readonly ENTITLEMENTS="$REPOSITORY_ROOT/flutter/macos/Runner/Release.entitlements"
readonly ARM64_XCCONFIG="$REPOSITORY_ROOT/flutter/macos/Runner/Configs/Arm64.xcconfig"
readonly SERVICE_BINARY="$REPOSITORY_ROOT/target/release/service"
readonly SOURCE_APP="$REPOSITORY_ROOT/flutter/build/macos/Build/Products/Release/RustDesk.app"
readonly DAEMON_LABEL="com.carriez.RustDesk_service"
readonly DAEMON_PLIST="/Library/LaunchDaemons/$DAEMON_LABEL.plist"
readonly AGENT_LABEL="com.carriez.RustDesk_server"
readonly AGENT_PLIST="/Library/LaunchAgents/$AGENT_LABEL.plist"
# Left behind by the previous side-by-side "RustDesk Dev" install of this script.
readonly LEGACY_DEV_APP="$HOME/Applications/RustDesk Dev.app"
readonly LEGACY_DEV_AGENT_LABEL="dev.skinmaker.rustdesk.macos.server"
readonly LEGACY_DEV_AGENT="$HOME/Library/LaunchAgents/$LEGACY_DEV_AGENT_LABEL.plist"
readonly GUI_DOMAIN="gui/$(id -u)"

require_file() {
  if [[ ! -x "$1" ]]; then
    echo "Required executable is unavailable: $1" >&2
    exit 1
  fi
}

require_readable_file() {
  if [[ ! -r "$1" ]]; then
    echo "Required file is unavailable: $1" >&2
    exit 1
  fi
}

require_directory() {
  if [[ ! -d "$1" ]]; then
    echo "Required directory is unavailable: $1" >&2
    exit 1
  fi
}

require_readable_file "$ENTITLEMENTS"
security find-identity -v -p codesigning | grep -Fq "$SIGNING_IDENTITY" || {
  echo "Signing identity is unavailable: $SIGNING_IDENTITY" >&2
  exit 1
}

cd "$REPOSITORY_ROOT"

if [[ "$SKIP_BUILD" != 1 ]]; then
  require_file "$FLUTTER_BIN"
  require_file "$RUST_BIN_DIR/cargo"
  require_readable_file "$ARM64_XCCONFIG"
  require_directory "$VCPKG_ROOT"
  require_directory "$GNU_SED_BIN_DIR"
  command -v pod >/dev/null || {
    echo "CocoaPods is unavailable. Install it before running this script." >&2
    exit 1
  }
  if [[ ! -f src/bridge_generated.rs || ! -f flutter/lib/generated_bridge.dart ]]; then
    echo "flutter_rust_bridge output is missing. Generate it first (see .github/workflows/bridge.yml)." >&2
    exit 1
  fi

  export PATH="$GNU_SED_BIN_DIR:$RUST_BIN_DIR:$PATH"
  export VCPKG_ROOT
  export GIT_CONFIG_COUNT=1
  export GIT_CONFIG_KEY_0=safe.bareRepository
  export GIT_CONFIG_VALUE_0=all

  bash .github/patches/apply_flutter_3.44_source_patches.sh

  (
    cd flutter
    "$FLUTTER_BIN" pub get
  )
  pod install --project-directory=flutter/macos

  cargo build --release --locked --features flutter
  (
    cd flutter
    XCODE_XCCONFIG_FILE="$ARM64_XCCONFIG" "$FLUTTER_BIN" build macos --release
  )
fi

require_file "$SERVICE_BINARY"
require_directory "$SOURCE_APP"

# Ask for the admin password up front so the install is not interrupted half way.
sudo -v

stage_dir="$(mktemp -d /Applications/.rustdesk-install.XXXXXX)"
staged_app="$stage_dir/RustDesk.app"
previous_app="$stage_dir/previous.app"
installed=false

cleanup() {
  local status=$?
  if [[ "$installed" == false && -d "$previous_app" && ! -e "$DESTINATION" ]]; then
    mv "$previous_app" "$DESTINATION"
    echo "Install failed; restored the previous $DESTINATION" >&2
  fi
  rm -rf "$stage_dir"
  exit "$status"
}
trap cleanup EXIT

ditto "$SOURCE_APP" "$staged_app"
cp "$SERVICE_BINARY" "$staged_app/Contents/MacOS/service"
codesign --force --deep --sign "$SIGNING_IDENTITY" --entitlements "$ENTITLEMENTS" "$staged_app"
codesign --verify --deep --strict --verbose=2 "$staged_app"

if [[ -e "$LEGACY_DEV_AGENT" ]]; then
  launchctl bootout "$GUI_DOMAIN/$LEGACY_DEV_AGENT_LABEL" 2>/dev/null || true
  rm -f "$LEGACY_DEV_AGENT"
fi
rm -rf "$LEGACY_DEV_APP"

launchctl bootout "$GUI_DOMAIN/$AGENT_LABEL" 2>/dev/null || true
pkill -f "^$DESTINATION/Contents/MacOS/RustDesk" 2>/dev/null || true

if [[ -e "$DESTINATION" ]]; then
  if [[ ! -e "$OFFICIAL_BACKUP_DIR/RustDesk.app" ]]; then
    # The first run replaces the official release: keep it for rollback.
    mkdir -p "$OFFICIAL_BACKUP_DIR"
    mv "$DESTINATION" "$OFFICIAL_BACKUP_DIR/RustDesk.app"
  else
    mv "$DESTINATION" "$previous_app"
  fi
fi
mv "$staged_app" "$DESTINATION"
installed=true

if [[ -f "$DAEMON_PLIST" ]]; then
  sudo launchctl kickstart -k "system/$DAEMON_LABEL"
else
  echo "Service is not installed: $DAEMON_PLIST is missing. Install it from RustDesk settings." >&2
fi
if [[ -f "$AGENT_PLIST" ]]; then
  launchctl bootstrap "$GUI_DOMAIN" "$AGENT_PLIST" 2>/dev/null ||
    launchctl kickstart -k "$GUI_DOMAIN/$AGENT_LABEL"
fi

# With auto-update on, the root service replaces this fork with the official release.
if sudo grep -qs "allow-auto-update = 'Y'" \
  "$HOME/Library/Preferences/com.carriez.RustDesk/RustDesk2.toml" \
  /var/root/Library/Preferences/com.carriez.RustDesk/RustDesk2.toml; then
  echo "WARNING: auto-update is on and will overwrite this build. Turn it off in RustDesk settings." >&2
fi

echo "Installed Release build at: $DESTINATION"
[[ -d "$OFFICIAL_BACKUP_DIR/RustDesk.app" ]] && echo "Official release backup: $OFFICIAL_BACKUP_DIR/RustDesk.app"
codesign -dv --verbose=2 "$DESTINATION" 2>&1 | grep -E 'Identifier=|TeamIdentifier='
sudo launchctl print "system/$DAEMON_LABEL" 2>/dev/null | grep -E '^\s+(state|pid) =' || true
launchctl print "$GUI_DOMAIN/$AGENT_LABEL" 2>/dev/null | grep -E '^\s+(state|pid) =' || true
echo "Grant Screen Recording and Accessibility to RustDesk again in System Settings (the signature changed)."
