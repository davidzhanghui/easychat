#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"
APP_DIR="$REPO_ROOT/client/EasyChatApp"
OUT_DIR="$REPO_ROOT/build/macos"
DERIVED_DIR="$REPO_ROOT/build/DerivedData-macOS"

if [[ "${EASYCHAT_FORCE_PURE_SWIFT:-0}" == "1" ]]; then
  echo "❌ 正式 macOS 构建禁止设置 EASYCHAT_FORCE_PURE_SWIFT=1" >&2
  exit 1
fi
if [[ ! -d "$REPO_ROOT/client/Vendor/LibSignalFfi.xcframework/macos-arm64" ]] || [[ ! -f "$REPO_ROOT/client/Vendor/libsignal/Package.swift" ]]; then
  echo "❌ 缺少官方 libsignal macOS slice (client/Vendor/LibSignalFfi.xcframework/macos-arm64)" >&2
  exit 1
fi

echo "▶ 1. XcodeGen 生成 EasyChat.xcodeproj..."
(cd "$APP_DIR" && xcodegen generate)

echo "▶ 2. 编译 EasyChat-macOS (Release)..."
xcodebuild \
  -project "$APP_DIR/EasyChat.xcodeproj" \
  -scheme EasyChat-macOS \
  -configuration Release \
  -derivedDataPath "$DERIVED_DIR" \
  CODE_SIGNING_ALLOWED=NO \
  build

mkdir -p "$OUT_DIR"
APP_SRC="$DERIVED_DIR/Build/Products/Release/EasyChat.app"
APP_DST="$OUT_DIR/EasyChat.app"
rm -rf "$APP_DST"
cp -R "$APP_SRC" "$APP_DST"

# 优先使用环境变量 CODESIGN_IDENTITY；未设置且 REQUIRE_CODESIGN!=1 时回退 ad-hoc 签名
SIGN_ID="${CODESIGN_IDENTITY:-}"
if [[ -n "$SIGN_ID" ]]; then
  echo "▶ 3. 使用证书签名: $SIGN_ID"
  codesign --force --deep --options runtime --sign "$SIGN_ID" "$APP_DST"
  codesign --verify --deep --strict --verbose=2 "$APP_DST"
  REQ_OUT="$(codesign -d -r- "$APP_DST" 2>&1 || true)"
  echo "   Designated requirement: $REQ_OUT"
  if echo "$REQ_OUT" | grep -q 'cdhash'; then
    echo "❌ designated requirement 不应包含 cdhash" >&2
    exit 1
  fi
elif [[ "${REQUIRE_CODESIGN:-0}" == "1" ]]; then
  echo "❌ REQUIRE_CODESIGN=1 但未设置 CODESIGN_IDENTITY" >&2
  exit 1
else
  echo "⚠ 未设置 CODESIGN_IDENTITY，回退 ad-hoc 签名"
  codesign --force --deep --sign - "$APP_DST"
  codesign --verify --deep --strict "$APP_DST"
fi

echo "✅ macOS 应用构建并签名验证通过: $APP_DST"
