# EasyChat（轻聊）系统架构指南

## 1. 定位与核心原则

EasyChat（轻聊）是一款面向 iOS 与 macOS 的 **1 对 1 端到端加密（E2EE）聊天应用**，遵循四条核心原则：

1. **云端零长期留存（签收即销毁）**：服务端不保存用户档案、好友列表、聊天明文或历史记录，仅提供带 **48 小时硬 TTL** 的盲化密文信箱。
2. **严格不丢消息**：通过 Outbox 幂等重发、SQLite WAL 持久化单调序号、断线补拉以及「先事务落盘再 ACK」实现闭环。
3. **双端独立身份**：iPhone 与 macOS 各自持有独立身份密钥和 Signal 棘轮状态，避免多设备扇出复杂度，换机使用近场 P2P 迁移或加密备份包。
4. **极简低成本部署**：服务端采用单文件 Go 静态二进制 + 纯 Go SQLite WAL（`CGO_ENABLED=0`）部署于单台 Linux VPS，大文件走 Cloudflare R2（`easychat` 桶）预签名直传，不压垮中转节点带宽。

## 2. 系统全景图

```mermaid
flowchart LR
    subgraph ClientA["发送端 (iOS / macOS 原生 SwiftUI)"]
        A_UI["SwiftUI 界面"]
        A_Outbox["EasyChatStorage<br/>Outbox 本地加密库"]
        A_Crypto["EasyChatCrypto<br/>libsignal + 10MB 分片 AEAD"]
    end

    subgraph Server["盲化中转服务 (Linux VPS · Ubuntu 20.04+)"]
        Caddy["Caddy<br/>TLS 1.3 / WSS 反向代理"]
        GW["Go relayd<br/>HTTP + WebSocket 网关"]
        DB["SQLite WAL<br/>临时密文信箱 (TTL ≤ 48h)"]
        Purger["TTL 清理协程<br/>物理删除过期密文与对象"]
    end

    subgraph Storage["Cloudflare R2"]
        R2["Bucket: easychat<br/>10MB 分片密文 · 2天生命周期"]
    end

    subgraph Push["苹果推送"]
        APNs["APNs (仅唤醒信号 · 无明文)"]
    end

    subgraph ClientB["接收端 (iOS / macOS 原生 SwiftUI)"]
        B_NSE["iOS Notification Service Ext"]
        B_Crypto["EasyChatCrypto"]
        B_DB["EasyChatStorage<br/>SQLCipher + 加密本地附件"]
    end

    A_UI --> A_Outbox --> A_Crypto
    A_Crypto -->|"1. 10MB 切片预签名 PUT"| R2
    A_Crypto -->|"2. 密文信封 (WSS / HTTPS)"| Caddy --> GW
    GW -->|"3. 幂等入库 + 分配 inbox_seq"| DB
    GW -.->|"4a. 离线唤醒"| APNs -.-> B_NSE
    GW -->|"4b. 实时推送 / PullSince 补拉"| B_Crypto
    R2 -->|"5. 预签名 GET 下载密文"| B_Crypto
    B_Crypto -->|"6. 解密校验并事务落盘"| B_DB
    B_DB -->|"7. ClientAck(inbox_seq, msg_id)"| GW
    GW -->|"8. 立即物理 DELETE"| DB
    GW -->|"8. 立即 DeleteObject"| R2
    Purger --> DB
    Purger --> R2
```

## 3. E2EE 加密架构

### 3.1 消息通道：Signal Protocol（`signalapp/libsignal` `v0.110.0`）

- **首次建链（X3DH）**：通过临时连接码完成一次性握手，双方交换身份公钥、Signed PreKey 与一次性 PreKey（服务端取出即删）。
- **持续通信（Double Ratchet）**：每条消息派生独立密钥，具备**前向安全（Forward Secrecy）**与**泄露自愈（Post-Compromise Security）**。
- **防中间人核验（Safety Number）**：双方对各自身份公钥做排序拼接并迭代 SHA-256，生成对称的 16 位数字分组指纹（如 `4821 · 9034 · 1172 · 8840`）。双方核对一致即可排除服务端替换公钥的可能。
- **抽象与测试**：`EasyChatCrypto` 通过 `SignalSessionEngine` 协议隔离 `libsignal` Rust FFI 细节，本机与 CI 在未预编 XCFramework 时仍可运行完整的契约与分片加密测试。

### 3.2 大文件与媒体：10 MB 流式分片 AEAD

为防止 iOS 端大视频导致 OOM，并适配 Cloudflare R2 分片直传：

- 单条文件大小硬上限：视频 **200 MB**（最多 20 片）、非视频 **50 MB**（最多 5 片），固定切片大小 **10 MB**。
- 每个附件随机生成一次性 256-bit `file_key`。
- 按切片序号用 HKDF 派生独立 nonce，并以 `AES-256-GCM` 加密，AAD 绑定 `blob_id | chunk_index | is_final`：
  - 篡改任意密文字节 → 认证标签校验失败。
  - 调换任意两片顺序 → AAD `chunk_index` 不匹配失败。
  - 截断末尾分片 → 缺少 `is_final = 1` 校验失败。
  - 跨文件替换密文块 → AAD `blob_id` 不匹配失败。
- 解密密钥 `file_key`、`file_sha256`、`mime_type`、`file_name` 全部封装在 Signal 加密的 `MessagePayload` 中发送，R2 与中转服务端全程零明文感知。

## 4. 不丢消息四重保障机制

```mermaid
sequenceDiagram
    autonumber
    participant A as 发送端 A
    participant S as 中转服务 relayd (SQLite WAL)
    participant B as 接收端 B

    Note over A: 生成 msg_id (UUIDv7)<br/>先写入本地 Outbox (pending)
    A->>S: POST /v1/messages (或 WSS)
    Note over S: 按 msg_id 唯一索引幂等写入<br/>分配严格递增 inbox_seq
    S-->>A: RelayAck(msg_id, inbox_seq, duplicate)
    Note over A: 更新本地状态 relayAccepted<br/>停止重发；未收到则指数退避重试

    alt B 在线
        S->>B: PushEnvelope(inbox_seq, msg_id, ciphertext)
    else B 离线或断线重连
        S-->>B: APNs 静默唤醒 (无明文)
        B->>S: PullSince(after_seq = lastAckedSeq)
        S-->>B: 返回按 inbox_seq 升序排列的密文列表
    end

    Note over B: 1. 本地按 msg_id 去重<br/>2. Signal 解密 + 附件完整性校验<br/>3. 原子写入消息、未读计数和 Signal 状态
    B->>S: ClientAck(inbox_seq, msg_id)
    Note over S: 事务 DELETE 密文行<br/>同时登记清理任务，后台执行 R2 删除
```

1. **发送端 Outbox**：未收到 `RelayAck` 前绝不丢弃消息，弱网下指数退避重试。
2. **服务端持久化幂等**：`envelopes.msg_id` 建唯一索引，重复投递返回 `duplicate: true` 与原 `inbox_seq`。
3. **单调游标补拉**：每次 WebSocket 重连均从本地 `lastAckedSeq` 调用 `PullSince` 补齐窗口期遗漏消息。
4. **先落盘再 ACK**：接收端若本地落盘失败，**绝不发送 `ClientAck`**，服务端继续保留密文至签收或 48 小时到期。
5. **独立补签**：落盘后如签收失败，客户端按 5、15、30 秒补签。重连时分页拉取尚未签收的信封，已落盘的消息仅补签。

详见 [ADR-0006](adr/0006-delivery-and-cleanup.md)。

## 5. 无账号安全模型

- **Ed25519 Challenge-Response 鉴权**：服务端下发 32 字节随机 Challenge（2 分钟过期、一次性消费），客户端用身份私钥签名换取短期 HMAC Bearer Token，防止他人冒领或恶意销毁他人信箱。
- **Delivery Token 投递凭证**：连接码握手时双方交换随机 32 字节投递凭证（服务端仅存 SHA-256 哈希）。任何向目标信箱投递消息的请求必须携带有效且未吊销的 Token，防止未知第三方垃圾消息塞爆存储。
- **元数据最小化**：连接码一次性消费且 10 分钟过期；服务端不持久化好友关系表。

## 6. 代码分层架构

### 客户端（`client/EasyChatCore`）

```mermaid
flowchart TD
    UI["iOS / macOS SwiftUI App (EasyChatApp)"] --> T["EasyChatTransport<br/>Outbox / 补拉 / 分片规划"]
    T --> C["EasyChatCrypto<br/>SignalSessionEngine / 分片 AEAD / 安全指纹"]
    T --> S["EasyChatStorage<br/>EncryptedVaultStore (AES-256-GCM)"]
    C --> D["EasyChatDomain<br/>配额常量 / 模型 / ContactIndex (零依赖)"]
    S --> D
```

### 客户端信息架构（仿微信三 Tab + 会话/联系人解耦）

- **iOS 端**：底部 `TabView` 分为 **聊天 / 通讯录 / 设置** 三个 Tab，各自持有独立 `NavigationStack`；聊天页进入后隐藏底部 TabBar 并保留右滑返回手势；聊天与通讯录右上角均支持添加联系人。
- **macOS 端**：最左固定宽度图标导航栏（头像 / 聊天 / 通讯录 / 设置，宽 76pt 避让红绿灯）+ 中栏列表（会话 / 联系人 / 设置分类）+ 右侧详情区；移除原右侧常驻存储面板。
- **会话与联系人解耦**：`EncryptedVaultStore` 索引增加可选字段 `hiddenConversationIDs`（兼容旧索引）；删除聊天会物理删除本地消息与加密附件、清零未读并隐藏会话，同时保留联系人与 Signal 会话；收发新消息或从通讯录点击「发消息」会自动恢复会话可见。删除联系人则原子移除联系人、聊天记录、附件以及对应 Signal 会话状态。
- **多语言与外观**：使用 String Catalog（`Localizable.xcstrings`，源语言 `zh-Hans` + `en`）结合应用内 `.lproj` Bundle 解析与 `.environment(\.locale, ...)` 实现即时语言切换；外观支持 `跟随系统 / 浅色 / 深色` 三态持久化。

详见 [ADR-0007](adr/0007-wechat-layout-and-conversation-decoupling.md)。

### 服务端（`server/`）

```mermaid
flowchart TD
    CMD["cmd/relayd"] --> API["internal/httpapi<br/>REST + WSS 路由与鉴权中间件"]
    CMD --> PURGE["定时 TTL 清理任务"]
    API --> RELAY["internal/relay<br/>WebSocket 在线连接 Hub"]
    API --> AUTH["internal/auth<br/>Ed25519 Challenge-Response"]
    API --> STORE["internal/storage<br/>SQLite WAL 临时信箱"]
    API --> MEDIA["internal/media<br/>配额校验 + R2 预签名"]
    AUTH --> CFG["internal/config<br/>配额与 TTL≤48h 强校验"]
    STORE --> CFG
    MEDIA --> CFG
```
