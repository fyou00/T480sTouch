#!/usr/bin/env bash
set -euo pipefail

APP_DIR="${HOME}/Applications/T480sTouch.app"
mkdir -p "${APP_DIR}/Contents/MacOS"
cp Info.plist "${APP_DIR}/Contents/Info.plist"

swiftc -O main.swift \
  -o "${APP_DIR}/Contents/MacOS/T480sTouch" \
  -framework Cocoa -framework IOKit -framework CoreGraphics -framework ApplicationServices

codesign --force --deep --sign - --identifier com.kindtomato.T480sTouch "${APP_DIR}"
echo "Built and signed: ${APP_DIR}"
