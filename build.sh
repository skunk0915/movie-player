#!/usr/bin/env bash
set -euo pipefail

APP_NAME="Movie Player"
APP_BUNDLE="$APP_NAME.app"
BUILD_DIR="build"
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
ICNS_NAME="AppIcon.icns"
RESOURCES_DIR="$APP_BUNDLE/Contents/Resources"
MACOS_DIR="$APP_BUNDLE/Contents/MacOS"
PLIST_SRC="Info.plist"

# Clean
rm -rf "$APP_BUNDLE" "$BUILD_DIR"

# Create bundle structure
mkdir -p "$RESOURCES_DIR" "$MACOS_DIR" "$BUILD_DIR"

# Generate .icns from icon.png if available
if [[ -f "icon.png" ]]; then
  mkdir -p "$ICONSET_DIR"
  sips -z 16 16     icon.png --out "$ICONSET_DIR/icon_16x16.png" >/dev/null
  sips -z 32 32     icon.png --out "$ICONSET_DIR/icon_16x16@2x.png" >/dev/null
  sips -z 32 32     icon.png --out "$ICONSET_DIR/icon_32x32.png" >/dev/null
  sips -z 64 64     icon.png --out "$ICONSET_DIR/icon_32x32@2x.png" >/dev/null
  sips -z 128 128   icon.png --out "$ICONSET_DIR/icon_128x128.png" >/dev/null
  sips -z 256 256   icon.png --out "$ICONSET_DIR/icon_128x128@2x.png" >/dev/null
  sips -z 256 256   icon.png --out "$ICONSET_DIR/icon_256x256.png" >/dev/null
  sips -z 512 512   icon.png --out "$ICONSET_DIR/icon_256x256@2x.png" >/dev/null
  sips -z 512 512   icon.png --out "$ICONSET_DIR/icon_512x512.png" >/dev/null
  cp icon.png "$RESOURCES_DIR/icon.png"
  if command -v iconutil >/dev/null 2>&1; then
    iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/$ICNS_NAME"
  else
    # Fallback: use the largest PNG as icns placeholder
    cp "$ICONSET_DIR/icon_512x512.png" "$RESOURCES_DIR/$ICNS_NAME"
  fi
fi

# Write Info.plist into bundle (use repo Info.plist if present)
if [[ -f "$PLIST_SRC" ]]; then
  cp "$PLIST_SRC" "$APP_BUNDLE/Contents/Info.plist"
else
  cat > "$APP_BUNDLE/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>Movie Player</string>
  <key>CFBundleDisplayName</key>
  <string>Movie Player</string>
  <key>CFBundleIdentifier</key>
  <string>local.movie-player</string>
  <key>CFBundleVersion</key>
  <string>3</string>
  <key>CFBundleShortVersionString</key>
  <string>1.2</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleExecutable</key>
  <string>Movie Player</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.video</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key>
      <string>Movies</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.movie</string>
        <string>public.video</string>
        <string>public.mpeg-4</string>
        <string>com.apple.quicktime-movie</string>
      </array>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSHandlerRank</key>
      <string>Alternate</string>
    </dict>
    <dict>
      <key>CFBundleTypeName</key>
      <string>Audio</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.audio</string>
        <string>public.mp3</string>
        <string>public.mpeg-4-audio</string>
        <string>com.apple.m4a-audio</string>
        <string>com.microsoft.waveform-audio</string>
        <string>public.aiff-audio</string>
        <string>public.midi-audio</string>
        <string>org.xiph.flac</string>
      </array>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSHandlerRank</key>
      <string>Alternate</string>
    </dict>
  </array>
</dict>
</plist>
EOF
fi

# Compile Swift sources into the bundle executable
SDK_PATH=$(xcrun --show-sdk-path --sdk macosx)
swiftc \
  -sdk "$SDK_PATH" \
  -O \
  -framework Cocoa \
  -framework AVKit \
  -framework AVFoundation \
  AppDelegate.swift main.swift \
  -o "$MACOS_DIR/$APP_NAME"

# Optionally install into /Applications if requested
if [[ "${1:-}" == "install" ]]; then
  echo "Installing to /Applications..."
  rm -rf "/Applications/$APP_BUNDLE"
  cp -R "$APP_BUNDLE" /Applications/
  # Register with Launch Services so it appears in app lists / Open With
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -f "/Applications/$APP_BUNDLE"
  echo "Installed: /Applications/$APP_BUNDLE"
  echo "You may need to right-click > Open on first launch due to Gatekeeper."
fi

# Force register the local build to ensure Finder uses this one
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$APP_BUNDLE"

echo "Built $APP_BUNDLE"
