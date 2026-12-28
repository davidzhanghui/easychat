# EasyChat（轻聊）

端到端加密（E2EE）、服务端零长期留存的 1 对 1 私聊应用（iOS + macOS 原生客户端 + Go 盲化中转服务端）。

## 核心特性

- **零云端留存**：服务端不存用户档案、好友列表、明文消息或历史记录；密文信箱仅做短暂暂存（最大 TTL **48 小时**），接收方解密落盘确认（`ClientAck`）后**立即物理销毁**。
- **Signal Protocol（`libsignal` `v0.110.0`）**：支持 X3DH + Double Ratchet 前向安全与泄露自愈；大文件采用 **10 MB 流式分片 AEAD 加密**。
- **双端独立身份**：iPhone 与 macOS 各自持有独立本机身份与会话棘轮，换机通过局域网近场或加密备份包迁移。
- **可靠的防丢消息闭环**：发送端 Outbox 幂等重试 + 服务端 SQLite WAL 持久化单调 `inbox_seq` + 断线 `PullSince` 补拉 + 先事务落盘再 `ClientAck`。
- **大文件预签名直传**：Cloudflare R2（桶名 `easychat`），视频上限 **200 MB**、非视频文件上限 **50 MB**、固定 **10 MB** 分片。

## 目录结构

```text
easychat/
├── AGENTS.md                 # 项目唯一开发规范与架构红线
├── CLAUDE.md                 # Claude Code 薄封装（引入 AGENTS.md）
├── Makefile                  # 统一构建、测试、门禁与交叉编译入口
├── proto/easychat.proto      # 统一 Protobuf v3 协议契约
├── docs/                     # 架构、协议、验收场景、部署手册与 ADR
├── server/                   # Go + 纯 Go SQLite WAL + Cloudflare R2 盲化中转服务
├── client/                   # Swift 6 + SwiftUI 原生客户端与共享核心包 EasyChatCore
├── scripts/                  # 静态守卫、Git Hooks、libsignal 构建与 VPS 部署脚本
└── .github/workflows/ci.yml  # GitHub Actions CI（repo-guard / server-ci / client-ci）
```

## 快速开始

```bash
# 1. 启用本地 pre-commit 与 pre-push 质量门禁
make install-hooks

# 2. 运行全量验证（静态守卫 + Go 竞态单测/集成测试 + Swift 零警告构建/单测 + Linux 静态交叉编译）
make verify
```

## 关键文档

- [系统架构](docs/architecture.md)
- [通信协议](docs/protocol.md)
- [核心验收场景](docs/verification-scenarios.md)
- [VPS 部署手册](docs/deployment.md)
- [架构决策记录（ADR）](docs/adr/README.md)
- [客户端工程说明](client/README.md)
