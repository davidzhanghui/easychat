# ADR-0002：一步到位采用 Signal Protocol（`libsignal` `v0.110.0`）与 XCFramework 策略

- **状态**：已采纳
- **日期**：2026-12-28

## 背景

需要选择端到端加密协议。轻量静态公钥协商（X25519 + AES-GCM）缺少前向安全与泄露自愈；自研协议风险极高。

## 决策

- 一步到位采用官方 **`signalapp/libsignal`（固定版本 `v0.110.0`）**，提供 X3DH + Double Ratchet。
- 官方 iOS 预编译包 SHA-256：`95ffe7dade92a6859e82f242765b682f388f40a37785d009bf98f31600ba66c8`。
- 由于官方预编译 XCFramework 不包含 macOS slice，macOS 端通过 [scripts/build-libsignal-xcframework.sh](../../scripts/build-libsignal-xcframework.sh) 基于 Rust 工具链本地构建统一 XCFramework。
- 客户端 `EasyChatCrypto` 通过 `SignalSessionEngine` 协议抽象隔离底层 FFI，使未预编 Rust FFI 的开发环境和云端 CI 仍可快速跑通全部业务与分片加密测试。
- **许可证提示**：`signalapp/libsignal` 采用 **AGPL-3.0-only** 许可证；如未来面向外部闭源商业分发，须提前完成合规评估。

## 后果

- 优点：行业最高标准前向安全与泄露自愈，避免后续协议大迁移。
- 代价：首次构建 macOS XCFramework 需要安装 Rust 目标工具链并耗时数分钟；`EasyChatCrypto` 严格隔离了该构建复杂度。
