#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"
APP_BUNDLE="$DIST_DIR/MemLane.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
CLI_LINK_DIR="${HOME}/.local/bin"

INSTALL_APP=false
INSTALL_LAUNCH_AGENT=false

for arg in "$@"; do
  case "$arg" in
    --install-app) INSTALL_APP=true ;;
    --install-launch-agent) INSTALL_LAUNCH_AGENT=true ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 1
      ;;
  esac
done

echo "[1/4] Building MemLaneApp & memlane (release)..."
cd "$ROOT_DIR"
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
APP_BIN="$BIN_DIR/MemLaneApp"
CLI_BIN="$BIN_DIR/memlane"

if [[ ! -x "$APP_BIN" || ! -x "$CLI_BIN" ]]; then
  echo "Build artifacts missing in $BIN_DIR" >&2
  exit 1
fi

echo "[2/4] Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$APP_BIN" "$MACOS_DIR/MemLaneApp"
cp "$CLI_BIN" "$MACOS_DIR/memlane"
chmod +x "$MACOS_DIR/MemLaneApp" "$MACOS_DIR/memlane"

BRAND_DIR="$ROOT_DIR/assets/brand/final"
if [[ -f "$BRAND_DIR/AppIcon.icns" ]]; then
  cp "$BRAND_DIR/AppIcon.icns" "$RESOURCES_DIR/AppIcon.icns"
fi
if [[ -f "$BRAND_DIR/TrayIconTemplate.png" ]]; then
  cp "$BRAND_DIR/TrayIconTemplate.png" "$RESOURCES_DIR/TrayIconTemplate.png"
fi
if [[ -f "$BRAND_DIR/TrayIconTemplate@2x.png" ]]; then
  cp "$BRAND_DIR/TrayIconTemplate@2x.png" "$RESOURCES_DIR/TrayIconTemplate@2x.png"
fi

cat > "$CONTENTS_DIR/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleExecutable</key>
  <string>MemLaneApp</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.kasparchen.memlane</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>MemLane</string>
  <key>CFBundleDisplayName</key>
  <string>MemLane</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <!-- Limit allocator fragmentation in the resident menu app. -->
  <key>LSEnvironment</key>
  <dict>
    <key>MallocMaxMagazines</key><string>1</string>
    <key>MallocNanoZone</key><string>0</string>
    <key>MallocSpaceEfficient</key><string>1</string>
  </dict>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || true

echo "[3/4] Installing memlane CLI symlink -> $CLI_LINK_DIR/memlane..."
mkdir -p "$CLI_LINK_DIR"
TARGET_CLI="$MACOS_DIR/memlane"

if [[ "$INSTALL_APP" == "true" ]]; then
  echo "Installing MemLane.app -> /Applications/MemLane.app..."
  rm -rf "/Applications/MemLane.app"
  cp -R "$APP_BUNDLE" "/Applications/MemLane.app"
  TARGET_CLI="/Applications/MemLane.app/Contents/MacOS/memlane"
fi

ln -sf "$TARGET_CLI" "$CLI_LINK_DIR/memlane"
chmod +x "$ROOT_DIR/hooks/claude-heavy-cmd-gate.py"

if [[ "$INSTALL_LAUNCH_AGENT" == "true" ]]; then
  LAUNCH_PLIST="$HOME/Library/LaunchAgents/com.kasparchen.memlane.plist"
  APP_EXEC="$MACOS_DIR/MemLaneApp"
  if [[ "$INSTALL_APP" == "true" ]]; then
    APP_EXEC="/Applications/MemLane.app/Contents/MacOS/MemLaneApp"
  fi
  mkdir -p "$HOME/Library/LaunchAgents"
  cat > "$LAUNCH_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.kasparchen.memlane</string>
  <key>ProgramArguments</key>
  <array>
    <string>${APP_EXEC}</string>
  </array>
  <!-- Limit allocator fragmentation in the resident menu app. -->
  <key>EnvironmentVariables</key>
  <dict>
    <key>MallocMaxMagazines</key><string>1</string>
    <key>MallocNanoZone</key><string>0</string>
    <key>MallocSpaceEfficient</key><string>1</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <false/>
</dict>
</plist>
EOF
  echo "LaunchAgent written to $LAUNCH_PLIST"
fi

echo "[4/4] Done."
echo "  App Bundle : $APP_BUNDLE"
echo "  CLI Link   : $CLI_LINK_DIR/memlane -> $TARGET_CLI"
