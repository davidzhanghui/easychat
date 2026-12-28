# EasyChat（轻聊）原生客户端工程

仅面向 **iOS 17+** 与 **macOS 14+**，采用纯原生 **Swift 6 + SwiftUI**，双端各自独立身份（单设备单棘轮）。

## 目录规划

- `EasyChatCore/`：双端共享核心 Swift Package（已就绪，含严格单向分层与测试套）
  - `EasyChatDomain`：零依赖领域模型、配额常量（视频 200 MiB / 非视频 50 MiB / 分片 10 MiB / TTL 48h）
  - `EasyChatCrypto`：安全指纹、`ChunkedFileCipher` 流式分片 AEAD、`SignalSessionEngine` 协议及 `libsignal v0.110.0` 适配入口
  - `EasyChatStorage`：本地加密数据库契约（后续接入 GRDB + SQLCipher + Keychain 主密钥）
  - `EasyChatTransport`：防丢消息协调器（Outbox 幂等重发 + `PullSince` 补拉 + 先落盘再 `ClientAck`）与分片上传规划器
- 后续 XcodeGen App 壳工程规划：
  - `EasyChatApp-iOS`（含 `NotificationServiceExtension` 用于 APNs 后台解密预览）
  - `EasyChatApp-macOS`（自适应双栏工作台，优先使用环境变量 `CODESIGN_IDENTITY` 签名）

## 集成 `signalapp/libsignal` (`v0.110.0`)

```bash
# 仅下载官方预编译 iOS XCFramework（校验 SHA-256）
./scripts/build-libsignal-xcframework.sh --ios-prebuilt

# 本地构建包含 macOS arm64 + iOS 的 XCFramework（依赖 Rust 工具链）
./scripts/build-libsignal-xcframework.sh --macos-and-ios
```

## 运行客户端测试

```bash
make test-client
```
