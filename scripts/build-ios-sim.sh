#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
APP_DIR="$REPO_ROOT/client/EasyChatApp"
DERIVED_DIR="$REPO_ROOT/build/DerivedData-iOS"

echo "▶ 1. XcodeGen 生成 EasyChat.xcodeproj..."
(cd "$APP_DIR" && xcodegen generate)

echo "▶ 2. 编译 EasyChat-iOS (iOS Simulator)..."
xcodebuild \
  -project "$APP_DIR/EasyChat.xcodeproj" \
  -scheme EasyChat-iOS \
  -configuration Debug \
  -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath "$DERIVED_DIR" \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=YES \
  build

echo "✅ iOS 模拟器应用编译通过"
