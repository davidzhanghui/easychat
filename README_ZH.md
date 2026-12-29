<div align="center">
  <img src="docs/assets/app-icon.svg" width="112" height="112" alt="轻聊 EasyChat 图标" />
  <h1>轻聊 · EasyChat</h1>
  <p><strong>端到端加密（E2EE）、服务端零长期留存的 1 对 1 原生私聊应用（iOS / macOS + Go + SQLite WAL 盲化中转服务）。</strong></p>

  <p>
    <a href="README.md">English</a> &nbsp;·&nbsp;
    <a href="README_ZH.md"><strong>简体中文</strong></a> &nbsp;·&nbsp;
    <a href="https://davidzhanghui.github.io/easychat/">项目落地页（含 46 秒宣传片）</a> &nbsp;·&nbsp;
    <a href="https://davidzhanghui.github.io/easy-series/">轻系列 Easy Series</a>
  </p>

  <p>
    <img src="https://img.shields.io/badge/Platform-iOS%2017%2B%20%7C%20macOS%2014%2B-C2410C?style=flat-square&logo=apple" alt="iOS 17+ & macOS 14+" />
    <img src="https://img.shields.io/badge/Crypto-Signal%20libsignal%20v0.110.0-3E6A00?style=flat-square" alt="Signal Protocol" />
    <img src="https://img.shields.io/badge/Relay-Go%20%2B%20SQLite%20WAL%20(%E2%89%A448h%20TTL)-A83300?style=flat-square&logo=go&logoColor=white" alt="Go Relay" />
    <img src="https://img.shields.io/badge/Media-R2%2010MB%20%E5%88%86%E7%89%87%20AEAD-59413A?style=flat-square" alt="Chunked AEAD" />
    <img src="https://img.shields.io/badge/Tests-83%20%E9%A1%B9%E8%87%AA%E5%8A%A8%E6%B5%8B%E8%AF%95%20(57%20Swift%20%2B%2026%20Go)-2D4F00?style=flat-square" alt="83 Automated Tests" />
    <img src="https://img.shields.io/badge/License-MIT-555555?style=flat-square" alt="MIT License" />
  </p>
</div>

---

## 为什么做「轻聊」？

绝大多数聊天软件会把你的关系链、历史记录与媒体附件永久托管在云端账号里。**轻聊（EasyChat）** 坚持相反的架构选择：**服务端只是短暂保管密文的盲化信箱，绝非档案库**。

- **云端零留存（签收即销毁）**：服务端**不保存**用户档案、好友列表、明文消息或历史记录；离线密文信箱最长保留 **48 小时（硬上限）**，接收方解密落盘并发送 `ClientAck` 后**立即物理删除**。
- **双端独立身份**：iPhone 与 macOS 各自持有独立的 Ed25519 身份与 Signal 棘轮状态（单设备单棘轮），不支持云端多端同步；换机通过局域网近场迁移或 `.ecbk` 口令加密备份完成。
- **可靠防丢消息闭环**：发送端 Outbox 幂等重发 + 服务端 SQLite WAL 持久化单调 `inbox_seq` + 断线 `PullSince` 补拉 + 严格「先原子落盘再 `ClientAck`」。
- **单二进制极简自建 + R2 直传**：服务端为纯 Go 静态二进制（`CGO_ENABLED=0`），配 Caddy TLS 1.3 即可运行于低配 Linux VPS。视频（上限 **200 MB**）与非视频文件（上限 **50 MB**）固定 **10 MB** 分片预签名直传 Cloudflare R2，不压垮中转节点内存。

---

## 界面预览与 46 秒产品宣传片

<div align="center">
  <table>
    <tr>
      <td align="center" width="50%">
        <img src="docs/screenshots/mac-chat-light.png" alt="轻聊 macOS 暖亚麻浅色工作台" /><br />
        <sub><strong>macOS 浅色（暖亚麻）</strong> — 三栏工作台、PDF 卡片、语音波形与送达状态</sub>
      </td>
      <td align="center" width="50%">
        <img src="docs/screenshots/mac-chat-dark.png" alt="轻聊 macOS 深色炭黑主题" /><br />
        <sub><strong>macOS 深色</strong> — 赤陶橙与鼠尾草绿语义化深浅配色</sub>
      </td>
    </tr>
    <tr>
      <td align="center" width="50%">
        <img src="docs/screenshots/mac-pairing.png" alt="轻聊双向扫码配对弹窗" /><br />
        <sub><strong>双向扫码配对</strong> — 10 分钟一次性连接码，支持扫码、识别图片与粘贴</sub>
      </td>
      <td align="center" width="50%">
        <img src="docs/screenshots/mac-storage.png" alt="轻聊本机加密库存储管理" /><br />
        <sub><strong>存储与缓存管理</strong> — 分类占比条、单聊快捷清理与一键清媒体缓存</sub>
      </td>
    </tr>
  </table>
  <br />
  <table>
    <tr>
      <td align="center" width="25%">
        <img src="docs/screenshots/ios-chats.png" width="220" alt="轻聊 iOS 聊天列表" /><br />
        <sub><strong>三 Tab 聊天列表</strong></sub>
      </td>
      <td align="center" width="25%">
        <img src="docs/screenshots/ios-chat-room.png" width="220" alt="轻聊 iOS 聊天对话页" /><br />
        <sub><strong>对话与输入栏</strong></sub>
      </td>
      <td align="center" width="25%">
        <img src="docs/screenshots/ios-contact-safety.png" width="220" alt="轻聊 16 位安全指纹" /><br />
        <sub><strong>16 位安全指纹</strong></sub>
      </td>
      <td align="center" width="25%">
        <img src="docs/screenshots/ios-backup.png" width="220" alt="轻聊局域网迁机与加密备份" /><br />
        <sub><strong>近场迁机 &amp; .ecbk</strong></sub>
      </td>
    </tr>
  </table>
</div>

> **46 秒产品宣传片与交互模拟器**：访问 [项目落地页](https://davidzhanghui.github.io/easychat/)（或本地直接打开 [`docs/index.html`](docs/index.html)），可观看 1080p 产品介绍视频（[`docs/assets/easychat-promo.mp4`](docs/assets/easychat-promo.mp4)），并在线互动体验端到端加密签收销毁流程与 16 位安全指纹核验。

---

## 核心功能

### 1. Signal Protocol 端到端加密与对称安全指纹
- 底层采用官方 **`signalapp/libsignal` `v0.110.0`**（X3DH + Double Ratchet），具备前向安全与泄露自愈能力。
- 通过 10 分钟一次性连接码完成双向配对（支持相机扫码、相册识码与粘贴），自动交换公钥与投递凭证 `DeliveryToken`。
- 提供对称的 **16 位会话安全指纹**（如 `7926 · 9734 · 8954 · 6487`），线下或语音核对一致即可排除中间人公钥替换风险。

### 2. 零留存盲化中转与防丢闭环
- **Go + 纯 Go SQLite（`modernc.org/sqlite`，WAL 模式，`CGO_ENABLED=0`）**，配置 `MAX_TTL` 超过 **48 小时**时服务端启动直接失败。
- **Ed25519 Challenge-Response 鉴权**：2 分钟一次性 Challenge 换取短期 HMAC Bearer Token，结合 `DeliveryToken` SHA-256 哈希拦截未知垃圾投递。
- **防丢机制**：Outbox 幂等重发 → 按 `msg_id` 唯一索引入库并分配单调 `inbox_seq` → WSS 推送 / `PullSince` 补拉 → 客户端原子事务落盘 → 发送 `ClientAck` → 服务端立即物理 `DELETE`。

### 3. 10 MB 流式分片 AEAD 与全能本地预览
- 附件按固定 **10 MB** 切片使用 `AES-256-GCM` 流式加密，HKDF 派生独立 nonce，AAD 绑定 `blob_id | chunk_index | is_final`，严防篡改、乱序、截断与跨文件替换。
- 配额硬上限：视频 **200 MB**（最多 20 片）、非视频文件 **50 MB**（最多 5 片），通过预签名 URL 直传 Cloudflare R2（桶名 `easychat`）。
- 内置图片、视频、语音波形、PDF、Office / QuickLook 与语法高亮源码预览器（JSON、Markdown、HTML 与常见代码）。

### 4. 仿微信三 Tab / 三栏双端原生体验（ADR-0007）
- **iOS 17+**：底部 **聊天 / 通讯录 / 设置** 三个独立 `NavigationStack` Tab，聊天页隐藏底栏并保留右滑返回，支持按住说话、照片/拍摄/文件发送与保存到相册。
- **macOS 14+**：左侧 76pt 图标导航栏 + 中栏搜索列表 + 右侧详情区三段式布局，内置常用快捷键（`⌘N`、`⌘1`、`⌘2`、`⌘F`、`⌘,`、`⇧⌘E`）。
- **会话与联系人解耦**：删除聊天仅清空本地记录与加密附件，保留联系人与 Signal 会话；删除联系人原子移除联系人、消息、附件与对应棘轮状态。
- **主题与双语**：暖亚麻浅色 / 深色 / 跟随系统三态外观，以及基于 String Catalog（`Localizable.xcstrings`）的**简体中文 / English** 即时切换。

### 5. 零明文本地加密库与换机迁移
- 身份私钥、联系人、聊天记录、游标与附件二进制全部采用 `AES-256-GCM` 加密保存（`EncryptedVaultStore`），主密钥受 Keychain 保护（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`）。
- 支持 **局域网近场换机迁移**（Bonjour `_easychat-mig._tcp`）与 **`.ecbk` 口令加密备份包**（随机盐 + HMAC-SHA256 KDF + `AES-256-GCM`，schema v3 并兼容导入 v2）。

---

## 系统架构

```mermaid
flowchart LR
    subgraph ClientA["发送端（iOS / macOS 原生 SwiftUI）"]
        A_UI["SwiftUI 三 Tab / 三栏"]
        A_Out["Outbox & 本机加密库<br/>（AES-256-GCM）"]
        A_Crypto["libsignal v0.110.0<br/>+ 10MB 分片 AEAD"]
    end

    subgraph Server["盲化中转服务（Go 静态二进制）"]
        Caddy["Caddy（TLS 1.3 / WSS）"]
        GW["relayd HTTP + WS"]
        DB["SQLite WAL<br/>TTL ≤ 48h"]
        Purger["TTL 清理协程"]
    end

    subgraph Storage["Cloudflare R2"]
        R2["桶：easychat<br/>10MB 分片密文"]
    end

    subgraph ClientB["接收端（iOS / macOS 原生 SwiftUI）"]
        B_Crypto["解密与 AAD 校验"]
        B_DB["本机加密库"]
    end

    A_UI --> A_Out --> A_Crypto
    A_Crypto -->|"1. 预签名 PUT（10MB 切片）"| R2
    A_Crypto -->|"2. 密文信封"| Caddy --> GW
    GW -->|"3. 幂等入库 + inbox_seq"| DB
    GW -->|"4. 实时推送 / PullSince"| B_Crypto
    R2 -->|"5. 预签名 GET"| B_Crypto
    B_Crypto -->|"6. 原子事务落盘"| B_DB
    B_DB -->|"7. ClientAck"| GW
    GW -->|"8. 立即物理 DELETE"| DB
    GW -->|"8. 立即 DeleteObject"| R2
    Purger --> DB
    Purger --> R2
```

### 严格分层依赖红线（由 `scripts/static-guard.sh` 强制校验）
- **客户端（`client/EasyChatCore`）**：`EasyChatDomain`（零依赖） ← `EasyChatCrypto` / `EasyChatStorage` ← `EasyChatTransport`（禁止引入 UI 框架，生产代码禁止 `try!`）。
- **服务端（`server/`）**：`internal/config`（零内部依赖） ← `internal/storage`、`internal/auth`、`internal/media` ← `internal/relay`、`internal/httpapi`。

---

## 目录结构

```text
easychat/
├── AGENTS.md                 # 项目唯一开发规范与架构红线
├── CLAUDE.md                 # Claude Code 薄封装（引入 @AGENTS.md）
├── LICENSE                   # MIT 开源协议
├── Makefile                  # 统一构建、测试、门禁与交叉编译入口
├── README.md                 # 英文完整文档
├── README_ZH.md              # 简体中文完整文档
├── wrangler.jsonc            # Cloudflare Workers Static Assets 部署配置（./docs）
├── vercel.json               # Vercel 静态部署配置（./docs）
├── proto/easychat.proto      # 统一 Protobuf v3 协议契约
├── docs/                     # 落地页、SEO、素材、截图、架构文档与 ADR
│   ├── index.html            # 双语交互落地页（含 E2EE 模拟器）
│   ├── robots.txt            # 搜索引擎爬虫规则
│   ├── sitemap.xml           # 站点地图
│   ├── screenshots/          # 双端真实应用截图
│   ├── assets/               # 应用图标、46s 宣传视频、海报与 3:4/4:3/16:9 封面
│   └── adr/                  # 架构决策记录（0001–0007）
├── server/                   # Go + 纯 Go SQLite WAL + Cloudflare R2 盲化中转服务
├── client/                   # Swift 6 + SwiftUI 原生客户端与共享核心包 EasyChatCore
├── scripts/                  # 静态守卫、Git Hooks、libsignal 与应用构建脚本
└── .github/workflows/ci.yml  # CI：repo-guard、server-ci（-race）、client-ci（零警告）
```

---

## 快速开始

### 环境要求
- **Go 1.23+**（用于运行服务端测试与静态交叉编译）
- **Swift 6 / Xcode 16+** 与 **XcodeGen**（用于生成和编译 iOS / macOS 客户端）
- **Rust 工具链**（仅在从源码编译包含 macOS 切片的 `libsignal` XCFramework 时需要）

```bash
# 1. 克隆仓库并启用本地 pre-commit / pre-push 门禁
git clone https://github.com/davidzhanghui/easychat.git
cd easychat
make install-hooks

# 2. 运行全量质量门禁（静态守卫 + Go 竞态测试 + Swift 零警告测试 + Linux 静态编译）
make verify

# 3. 获取/构建官方 libsignal v0.110.0 XCFramework
make build-libsignal        # 下载官方预编译 iOS XCFramework
# 如需同时构建 macOS arm64 + iOS：
# ./scripts/build-libsignal-xcframework.sh --macos-and-ios

# 4. 构建原生应用
make build-macos            # 输出 build/macos/EasyChat.app（优先 CODESIGN_IDENTITY 或 ad-hoc）
make build-ios-sim          # 构建 iOS 模拟器版本（含 Keychain entitlements）
```

如需在自己的 VPS 上搭配 Caddy TLS 1.3 与 Cloudflare R2 部署中转节点，请参阅 [docs/deployment.md](docs/deployment.md)。

---

## 关键文档

- [系统架构指南](docs/architecture.md)
- [通信协议契约](docs/protocol.md)
- [核心验收场景（Given / When / Then）](docs/verification-scenarios.md)
- [VPS 部署手册](docs/deployment.md)
- [架构决策记录（ADR）](docs/adr/README.md)
- [客户端工程说明](client/README.md)

## 边界说明

轻聊刻意聚焦于 **1 对 1 私密加密聊天**，暂不支持群聊、语音通话、视频通话、云端账号/密码登录以及云端历史记录同步。

## 轻系列与开源协议

本项目属于 **[轻系列（Easy Series）](https://davidzhanghui.github.io/easy-series/)** —— 由 David（`@davidzhanghui`）打造的本地优先、克制打磨、原生性能开源软件作品集。

基于 **[MIT License](LICENSE)** 开源 © 2026 David Zhang。
