#!/usr/bin/env bash
set -euo pipefail

LIBSIGNAL_VERSION="v0.110.0"
IOS_PREBUILT_URL="https://build-artifacts.signal.org/libraries/libsignal-client-ios-build-${LIBSIGNAL_VERSION}.xcframework.zip"
IOS_PREBUILT_SHA256="95ffe7dade92a6859e82f242765b682f388f40a37785d009bf98f31600ba66c8"

REPO_ROOT="$(git rev-parse --show-toplevel)"
VENDOR_DIR="$REPO_ROOT/client/Vendor"
MODE="${1:---ios-prebuilt}"

mkdir -p "$VENDOR_DIR"

fetch_ios_prebuilt() {
  local zip_path="$VENDOR_DIR/libsignal-client-ios-build-${LIBSIGNAL_VERSION}.xcframework.zip"
  echo "▶ 下载 signalapp/libsignal ${LIBSIGNAL_VERSION} iOS 预编译 XCFramework..."
  curl -fL "$IOS_PREBUILT_URL" -o "$zip_path"
  echo "${IOS_PREBUILT_SHA256}  ${zip_path}" | shasum -a 256 -c -
  rm -rf "$VENDOR_DIR/LibSignalFfi.xcframework"
  unzip -q "$zip_path" -d "$VENDOR_DIR"
  rm -f "$zip_path"
}

build_macos_arm64() {
  local src_dir="$VENDOR_DIR/libsignal"
  if [[ ! -d "$src_dir/.git" ]]; then
    git clone --depth 1 --branch "$LIBSIGNAL_VERSION" https://github.com/signalapp/libsignal.git "$src_dir"
  fi
  echo "▶ 编译 macOS arm64 libsignal_ffi.a (release)..."
  (
    cd "$src_dir"
    MACOSX_DEPLOYMENT_TARGET=14.0 swift/build_ffi.sh --release
  )
}

case "$MODE" in
  --ios-prebuilt)
    fetch_ios_prebuilt
    echo "✅ 已就绪: $VENDOR_DIR/LibSignalFfi.xcframework (iOS only)"
    ;;
  --macos-and-ios|--all)
    if [[ ! -d "$VENDOR_DIR/LibSignalFfi.xcframework/ios-arm64" ]]; then
      fetch_ios_prebuilt
    fi
    build_macos_arm64
    TMP_DIR="$(mktemp -d)"
    trap 'rm -rf "$TMP_DIR"' EXIT
    cp -R "$VENDOR_DIR/LibSignalFfi.xcframework/ios-arm64" "$TMP_DIR/"
    cp -R "$VENDOR_DIR/LibSignalFfi.xcframework/ios-arm64_x86_64-simulator" "$TMP_DIR/"
    rm -rf "$VENDOR_DIR/LibSignalFfi.xcframework"
    MAC_LIB="$VENDOR_DIR/libsignal/target/release/libsignal_ffi.a"
    echo "▶ 执行 strip -S 去除调试符号瘦身 macOS 静态库..."
    strip -S "$MAC_LIB"
    xcodebuild -create-xcframework \
      -library "$TMP_DIR/ios-arm64/libsignal_ffi.a" \
      -library "$TMP_DIR/ios-arm64_x86_64-simulator/libsignal_ffi.a" \
      -library "$MAC_LIB" \
      -output "$VENDOR_DIR/LibSignalFfi.xcframework"
    echo "✅ 三端合一 XCFramework 已就绪: $VENDOR_DIR/LibSignalFfi.xcframework (ios-arm64 + ios-sim + macos-arm64)"
    ;;
  *)
    echo "用法: $0 [--ios-prebuilt|--macos-and-ios|--all]" >&2
    exit 2
    ;;
esac
