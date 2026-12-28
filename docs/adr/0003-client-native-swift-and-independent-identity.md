# ADR-0003：纯原生 SwiftUI 客户端与双端独立身份模型

- **状态**：已采纳
- **日期**：2026-12-28

## 背景

EasyChat 当前仅面向 iOS 与 macOS，且强依赖后台解密推送（Notification Service Extension）、Keychain / Secure Enclave、QuickLook 文档预览与局域网近场换机（Bonjour）。

## 决策

- 客户端采用纯原生 **Swift 6 + SwiftUI**，最低目标 iOS 17 / macOS 14。
- 将领域模型、加密、本地存储、可靠传输抽为共享 Swift Package `client/EasyChatCore`，iOS/macOS App 壳工程仅负责自适应视图与系统集成。
- iPhone 与 macOS **各自拥有独立身份与 Signal 棘轮**，不做多设备扇出同步；换机通过局域网近场迁移（PAKE + TLS）或加密备份包完成。
- 生产本地数据库规划采用 SQLCipher（AES-256）+ Keychain 主密钥，大附件独立分块加密存储于沙盒目录。

## 后果

- 优点：无跨端运行时开销，NSE 24MB 内存限制可控，原生体验最佳，协议复杂度最低。
- 代价：同一用户同时用 iPhone 和 Mac 需分别配对联系人。
