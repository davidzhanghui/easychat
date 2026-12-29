# EasyChat（轻聊）项目开发与架构规范

> 本文件是 EasyChat 项目级 AI 指令与工程规范的**唯一正文（Single Source of Truth）**。其他工具薄封装（如 `CLAUDE.md`）仅引用本文件，禁止重复粘贴正文。

## 1. 项目概览与不可违背的红线

**EasyChat（轻聊）** 是一款端到端加密（E2EE）、服务端零长期留存的 1 对 1 加密聊天应用（iOS + macOS）。

以下核心边界属于架构红线，未经维护者明确批准禁止更改：

- **身份模型**：iPhone 与 macOS **各自独立身份**（单设备单棘轮），不支持多端同步同一账号；换机通过局域网近场迁移或加密备份包完成。
- **数据留存**：服务端**不储存用户档案、好友列表、明文消息或历史记录**，仅做盲化密文暂存与转发，接收方确认落盘（`ClientAck`）后立即**物理删除**密文与关联临时对象。
- **离线 TTL 上限**：服务端离线密文信箱与 R2 临时附件最长保留 **2 天（48 小时）**。配置超过 48 小时时服务端启动必须直接失败。
- **大文件与媒体配额**：
  - 视频上限：**200 MB**（`200 * 1024 * 1024` 字节）
  - 非视频文件上限：**50 MB**（`50 * 1024 * 1024` 字节）
  - R2 分片切片大小：**10 MB**（`10 * 1024 * 1024` 字节）
  - 存储桶：Cloudflare R2，桶名 **`easychat`**，预签名直传（大文件不经 Go 网关内存/带宽）。
- **加密协议**：底层 E2EE 引擎一步到位采用 **Signal Protocol（`signalapp/libsignal` `v0.110.0`）**，严禁自研密码学协议。
- **技术栈边界**：
  - 客户端：纯原生 **Swift 6 + SwiftUI**（iOS 17+ / macOS 14+），共享核心包 `client/EasyChatCore`。
  - 服务端：**Go + 纯 Go SQLite（`modernc.org/sqlite`，WAL 模式，`CGO_ENABLED=0`）**，暂不使用 PostgreSQL。
  - 部署目标：**`<your-vps-host>`**（Ubuntu 20.04+ x86_64、`systemd`、Caddy 自动 TLS 1.3）。
- **暂不支持**：群聊、语音通话、视频通话、云端账号/密码登录、云端历史记录同步。

## 2. 活文档导航

- **系统架构指南**：[docs/architecture.md](docs/architecture.md)
- **通信协议契约**：[docs/protocol.md](docs/protocol.md) 与 [proto/easychat.proto](proto/easychat.proto)
- **核心验收场景（Given / When / Then）**：[docs/verification-scenarios.md](docs/verification-scenarios.md)
- **VPS 部署手册**：[docs/deployment.md](docs/deployment.md)
- **架构决策记录（ADR）**：[docs/adr/README.md](docs/adr/README.md)

## 3. 分层架构依赖红线

`scripts/static-guard.sh` 在 `pre-commit`、`pre-push` 与 CI 中强制校验以下规则：

### 客户端（`client/EasyChatCore`）

- `EasyChatDomain`：**零第三方与 UI 依赖**，严禁依赖 `EasyChatCrypto`、`EasyChatStorage`、`EasyChatTransport`、`SwiftUI`、`UIKit`、`AppKit`。
- `EasyChatCrypto`：仅依赖 `EasyChatDomain` 与 `CryptoKit` / Signal 引擎，严禁依赖 `SwiftUI`、`UIKit`、`AppKit`。
- `EasyChatStorage`：仅依赖 `EasyChatDomain`，严禁依赖 UI 框架。
- `EasyChatTransport`：依赖 `EasyChatDomain`、`EasyChatCrypto`、`EasyChatStorage`，严禁依赖 UI 框架。
- 生产代码严禁使用 `try!`。

### 服务端（`server/`）

- `internal/config`：零内部依赖。
- `internal/storage`、`internal/auth`、`internal/media`：严禁反向依赖 `internal/httpapi` 或 `internal/relay`。
- 严禁在日志中打印明文内容、私钥、完整会话密钥、完整 Bearer Token 或完整 Delivery Token。
- 所有 Go 文件必须通过 `gofmt` 与 `go vet`。

### 仓库卫生与安全红线

- 严禁提交合并冲突标记、`*.p12`、`*.pem`、`*.key`、`*.mobileprovision`、`.env`（排除 `.env.example`）、`*.db*`、`*.sqlite*`、`*.ecbk`、`*.rnbk`、`.DS_Store`、`.commandcode`。
- 严禁在 `server/` 与 `client/` 源码中硬编码 `/Users/<name>/` 本机路径。
- 严禁提交超过 2 MB 的大文件（`docs/assets/*-promo.mp4` 宣传视频上限 15 MB 除外）。

## 4. 质量门禁与常用命令

克隆仓库后运行一次 `make install-hooks` 启用本地 Git Hooks：

| 层级 | 入口 | 职责 |
|---|---|---|
| `pre-commit` | `scripts/hooks/pre-commit` | 秒级：跑 `./scripts/static-guard.sh --staged` |
| `pre-push` | `scripts/hooks/pre-push` | 全量 `static-guard`；按变更目录触发 `make test-server` / `make test-client` |
| GitHub Actions CI | `.github/workflows/ci.yml` | `repo-guard`、`server-ci`（`ubuntu-latest`，`-race` + 交叉编译）、`client-ci`（`macos-15`，零警告） |

常用命令：

```bash
make install-hooks       # 启用 pre-commit / pre-push
make static              # 全量静态守卫与分层红线检查
make test-server         # Go 格式化校验 + go vet + go test -race
make test-client         # Swift 零警告构建 + swift test
make build-server-linux  # CGO_ENABLED=0 交叉编译 linux/amd64 静态二进制
make verify              # 交付前全量门禁
```

## 5. 可验证开发协议（强制）

1. **行为与测试先行（TDD）**：新增功能或修复缺陷前，先明确 Given / When / Then 行为与边界；先写失败测试，再实现代码使其通过。
2. **测试保护红线**：严禁为了通过测试而删除、跳过或弱化已有断言。确因需求变更修改测试时，必须在回复与 PR 说明中单独列出变更清单与理由。
3. **交付前全量验证**：每次代码改动交付前必须执行 `make verify`，并如实报告测试结果与通过数。
4. **活文档同步**：变更协议、配额、模块边界或关键决策时，同步更新 `docs/` 与 `proto/`，重大架构调整新增 ADR。
5. **高敏模块独立 Review**：凡涉及以下模块或能力，交付前须进行独立安全审查（重点核查防篡改、防重放、防越权销毁、路径穿越与并发竞态）：
   - `client/EasyChatCore/Sources/EasyChatCrypto/`（Signal 会话、安全指纹、分片加解密）
   - `server/internal/auth/`（Ed25519 鉴权、Challenge 一次性消费、Bearer Token）
   - `server/internal/storage/`（签收物理删除、TTL 清理、事务一致性）
   - `server/internal/media/`（R2 预签名、配额校验、对象清理）
   - 任何备份导入/导出、Keychain/Secure Enclave、文件删除逻辑。
6. **交付摘要格式**：每次改动完成后用简体中文简要说明：改了什么、为什么这么改、影响与风险点、验证证据（自动验证 + 需真机点检项）。

## 6. 环境、构建与签名约定

- **不使用 Docker**：本地开发、测试与验证一律使用原生工具链（Go / Swift / XcodeGen / Rust），不引入本地 Docker 依赖。
- **Python 虚拟环境**：仓库门禁脚本使用纯 bash 实现，不依赖裸系统 `python`；若后续引入 Python 工具脚本，必须先创建并激活 `.venv`。
- **macOS 代码签名**：本地 Dev 与 CI Release 优先读取环境变量 `CODESIGN_IDENTITY`；未设置且未开启 `REQUIRE_CODESIGN=1` 时回退 ad-hoc 签名；CI 导入 `.p12` 至临时钥匙串并强制 `codesign --verify --deep --strict` 且 `designated requirement` 不含 `cdhash`，结束后 `if: always()` 清理。
- **`.commandcode` 目录**：始终忽略，禁止 `git add` / `commit`。
- **回复语言**：使用简体中文。
