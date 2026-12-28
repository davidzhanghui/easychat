# EasyChat（轻聊）通信协议契约

> 协议版本：`v1`。控制面采用 HTTPS + JSON，实时信令与密文通道采用 WSS（`/v1/ws`），二进制契约定义见 [proto/easychat.proto](../proto/easychat.proto)。

## 1. 通用约束与配额

| 项 | 值 |
|---|---|
| 视频单文件上限 | `200 MiB` (`209715200` 字节) |
| 非视频单文件上限 | `50 MiB` (`52428800` 字节) |
| 分片大小 | `10 MiB` (`10485760` 字节) |
| 服务端密文/临时附件最大 TTL | `48h` (`172800` 秒) |
| Cloudflare R2 桶名 | `easychat` |
| 单次 HTTP 请求体上限 | `1 MiB`（密文信封与控制请求，大文件直传 R2） |

## 2. 鉴权流程（无账号 Ed25519 Challenge-Response）

1. **`POST /v1/auth/challenge`**
   - 请求：`{ "mailbox_id": "...", "ed25519_pub": "<base64>" }`
   - 响应：`{ "challenge_id": "...", "nonce": "<base64 32B>", "expires_at": 1700000000 }`
   - 说明：`challenge` 有效期 2 分钟，一次性消费。
2. **`POST /v1/auth/verify`**
   - 请求：`{ "challenge_id": "...", "mailbox_id": "...", "ed25519_pub": "<base64>", "signature": "<base64 Ed25519(nonce)>" }`
   - 响应：`{ "token": "<HMAC Bearer>", "expires_at": 1700003600 }`
   - 说明：校验 `SHA256(ed25519_pub)` 与 `mailbox_id` 的绑定关系，验证签名通过后签发短期 Bearer Token。

除 `/healthz`、`/v1/auth/*` 与投递接口（`/v1/messages` 依赖 Delivery Token 鉴权）外，其余接口均需 `Authorization: Bearer <token>`。

## 3. 配对与预密钥接口

- **`POST /v1/pair/create`**：生成一次性临时连接码（如 `RN-8942-K7M3`），附带发起方加密配对载荷（身份公钥、PreKey Bundle、接收用 Delivery Token），默认 10 分钟过期。
- **`POST /v1/pair/claim`**：通过连接码领取对方配对载荷；**原子一次性消费**，第二次领取返回 `404` / `410`。
- **`POST /v1/prekeys`**：上传本机 Signed PreKey 与一组一次性 One-Time PreKeys。
- **`GET /v1/prekeys/{mailbox_id}`**：拉取目标方最新 PreKey Bundle，一次性 PreKey **取出即删**。
- **`POST /v1/delivery-tokens`**：注册一个被允许向自己信箱投递的 Delivery Token（服务端仅存 `SHA-256` 哈希）。
- **`DELETE /v1/delivery-tokens/{token_hash}`**：吊销某个联系人的投递凭证（拉黑）。

## 4. 消息投递、补拉与销毁

- **`POST /v1/messages`**
  - 校验 `delivery_token` 是否匹配 `recipient_mailbox_id` 且未吊销。
  - 按 `msg_id` 唯一索引幂等写入 `envelopes` 表，分配递增 `inbox_seq`，`expires_at <= now + 48h`。
  - 返回 `{ "msg_id": "...", "inbox_seq": 42, "duplicate": false }`。
  - 若接收方在线，异步通过 `relay.Hub` 推送 WebSocket `push` 帧。
- **`GET /v1/messages?after_seq=<n>&limit=<1..100>`**：按 `inbox_seq` 升序补拉当前认证信箱未签收的密文。
- **`POST /v1/messages/ack`**：`{ "inbox_seq": 42, "msg_id": "..." }`，事务物理删除该信箱下对应密文，若存在关联 `attachment_key` 则同步删除 R2 临时对象。
- **`GET /v1/ws`**：支持 Bearer Token（header 或 `?token=`）建立长连接，双向 JSON 控制帧：
  - 服务端推送：`{ "type": "push", "envelope": { ... } }`
  - 客户端补拉：`{ "type": "pull_since", "after_seq": 41, "limit": 50 }`
  - 服务端响应：`{ "type": "pull_resp", "envelopes": [...], "has_more": false }`
  - 客户端签收：`{ "type": "ack", "inbox_seq": 42, "msg_id": "..." }`
  - 服务端确认：`{ "type": "ack_ok", "inbox_seq": 42, "msg_id": "..." }`
  - 心跳：`{ "type": "ping" }` / `{ "type": "pong" }`

## 5. 大文件分片直传（Cloudflare R2 `easychat`）

1. **`POST /v1/media/init`**
   - 请求：`{ "kind": "video|image|audio|document", "size_bytes": 104857600 }`
   - 校验：视频 `1..200 MiB`，非视频 `1..50 MiB`，切片固定 `10 MiB`。
   - 响应：`{ "blob_id": "...", "upload_id": "...", "object_key": "tmp/<blob_id>", "chunk_size": 10485760, "part_count": 10, "part_urls": [{ "part_number": 1, "url": "<presigned PUT>" }], "expires_at": ... }`
2. 客户端逐片并发（建议 2~3 并发）将 **AES-256-GCM 密文切片**直接 PUT 至预签名 URL，记录每片响应头 `ETag`。
3. **`POST /v1/media/complete`**
   - 请求：`{ "blob_id": "...", "upload_id": "...", "parts": [{ "part_number": 1, "etag": "..." }] }`
   - 服务端完成 R2 `CompleteMultipartUpload` 并登记对象 TTL（≤ 48h）。
4. 发送端把 `{ blob_id, file_key, file_sha256, chunk_size, part_count, kind, file_name, mime_type }` 封装在 Signal 加密的 `MessagePayload` 里发给接收方。
5. 接收端调用 **`GET /v1/media/download?blob_id=<id>`**（携带有效 Bearer Token）获取短效预签名 GET URL，下载后流式校验解密；消息 `ClientAck` 后服务端同步删除 R2 对象。

## 6. 健康检查

- **`GET /healthz`**：返回 `200 OK` `{ "status": "ok", "pending_envelopes": 0, "max_ttl_seconds": 172800 }`，不包含任何用户标识。
