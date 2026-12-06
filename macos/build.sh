#!/usr/bin/env bash
set -euo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="${SPARK_WIDGETS_APP_DIR:-$HOME/Applications/SparkWidgets.app}"
BIN="$APP_DIR/Contents/MacOS/SparkWidgets"
PLIST="$APP_DIR/Contents/Info.plist"
AGENT="$HOME/Library/LaunchAgents/com.sparkngx.widgets.plist"
CONFIG_DIR="$HOME/.config/spark-widgets"
CONFIG_FILE="$CONFIG_DIR/config.json"

mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources" "$HOME/Library/LaunchAgents" "$CONFIG_DIR"

if [ ! -f "$CONFIG_FILE" ]; then
  cp "$DIR/../config.example.json" "$CONFIG_FILE"
  echo "Created starter config at $CONFIG_FILE — edit your node URLs there."
fi

echo "Compiling SparkWidgets.swift..."
swiftc \
  -O \
  -framework AppKit \
  -framework SwiftUI \
  -framework Combine \
  "$DIR/SparkWidgets.swift" \
  -o "$BIN"

cat > "$PLIST" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>SparkWidgets</string>
  <key>CFBundleDisplayName</key>
  <string>SparkWidgets</string>
  <key>CFBundleIdentifier</key>
  <string>com.sparkngx.widgets</string>
  <key>CFBundleVersion</key>
  <string>1.0</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0</string>
  <key>CFBundleExecutable</key>
  <string>SparkWidgets</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
    <key>NSAllowsArbitraryLoads</key>
    <true/>
  </dict>
</dict>
</plist>
EOF

codesign --force --deep --sign - "$APP_DIR" >/dev/null 2>&1 || true

cat > "$AGENT" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.sparkngx.widgets</string>
  <key>ProgramArguments</key>
  <array>
    <string>$BIN</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <false/>
</dict>
</plist>
EOF

echo "Built $APP_DIR"
if [ "${1:-}" = "--launch" ]; then
  launchctl bootout "gui/$(id -u)" "$AGENT" 2>/dev/null || true
  pkill -x SparkWidgets 2>/dev/null || true
  sleep 0.4
  launchctl bootstrap "gui/$(id -u)" "$AGENT"
  echo "Launched SparkWidgets (autostarts on login)."
else
  echo "Run './macos/build.sh --launch' (or 'open \"$APP_DIR\"') to start it now."
fi
