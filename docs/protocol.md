# EasyChat（轻聊）通信协议契约

> 协议版本：`v1`。控制面采用 HTTPS + JSON，实时信令与密文通道采用 WSS（`/v1/ws`），二进制契约定义见 [proto/easychat.proto](../proto/easychat.proto)。

## 1. 通用约束与配额

| 项 | 值 |
|---|---|
| 视频单文件上限 | `200 MiB` (`209715200` 字节) |
| 非视频单文件上限 | `50 MiB` (`52428800` 字节) |
| 分片大小 | `10 MiB` (`10485760` 字节) |
| 单块密文封装开销 | `33` 字节（`4B` 大端长度 + `1B` isFinal + `12B` nonce + `16B` GCM tag） |
| 预期密文总长度 | `size_bytes + 33 × part_count`（50 MiB → `52428965`；200 MiB → `209715860`） |
| 服务端密文/临时附件最大 TTL | `48h` (`172800` 秒)，且信封到期时间不得晚于所绑附件租约的绝对截止时间 |
| Cloudflare R2 桶名 | `easychat`（`/healthz` 不对外暴露桶名） |
| 单次 HTTP 请求体上限 | `1 MiB`（密文信封与控制请求，大文件直传 R2） |

## 2. 鉴权流程（无账号 Ed25519 Challenge-Response）

1. **`POST /v1/auth/challenge`**
   - 请求：`{ "mailbox_id": "...", "ed25519_pub": "<base64>" }`
   - 响应：`{ "challenge_id": "...", "nonce": "<base64 32B>", "expires_at": 1700000000 }`
   - 说明：`challenge` 有效期 2 分钟，一次性消费，并设内存待消费上限（超限返回 `429`）。
2. **`POST /v1/auth/verify`**
   - 请求：`{ "challenge_id": "...", "mailbox_id": "...", "ed25519_pub": "<base64>", "signature": "<base64 Ed25519(nonce)>" }`
   - 响应：`{ "token": "<HMAC Bearer>", "expires_at": 1700003600 }`
   - 说明：校验 `SHA256(ed25519_pub)` 与 `mailbox_id` 的绑定关系，验证签名通过后签发短期 Bearer Token。

除 `/healthz`、`/v1/auth/*` 与投递接口（`/v1/messages` 依赖 Delivery Token 鉴权）外，其余 HTTP 接口**仅接受** `Authorization: Bearer <token>` 请求头，禁止通过 URL `?token=` 传参。`/v1/ws` 可兼容 `?token=`。

## 3. 配对与 PQXDH 预密钥接口

- **`POST /v1/pair/create`**：生成一次性临时连接码，附带发起方加密配对载荷，默认 10 分钟过期。
- **`POST /v1/pair/claim`**：通过连接码领取对方配对载荷；**原子一次性消费**，第二次领取返回 `404`。
- **`POST /v1/prekeys`**：上传本机 Signal PQXDH 预密钥包（`registration_id`、`identity_pub`、`signed_prekey*`、`kyber_prekey*` 与一批一次性 `one_time_prekeys`）。
- **`GET /v1/prekeys/{mailbox_id}`**：拉取目标方最新 PQXDH PreKey Bundle，一次性 PreKey **取出即删**。
- **`POST /v1/delivery-tokens`**：注册一个被允许向自己信箱投递的 Delivery Token（服务端仅存 `SHA-256` 哈希）。
- **`DELETE /v1/delivery-tokens/{token_hash}`**：吊销某个联系人的投递凭证（拉黑）。

## 4. 消息投递、补拉与销毁

- **`POST /v1/messages`**
  - 校验 `delivery_token` 是否匹配 `recipient_mailbox_id` 且未吊销。
  - 若携带 `attachment_key` 或 `attachment_claim_token`，**必须校验一次性 `attachment_claim_token`**；服务端从已完成且未过期的租约解析 `object_key` 并在同一事务中绑定至 `(recipient_mailbox_id, msg_id)`，且消息 `expires_at <= lease.expires_at`。禁止无凭证伪造关联或跨消息复用同一租约。
  - 按 `(recipient_mailbox_id, msg_id)` 联合唯一索引幂等写入 `envelopes` 表，分配递增 `inbox_seq`。
  - 返回 `{ "msg_id": "...", "inbox_seq": 42, "duplicate": false }`。
  - 若接收方在线，异步通过 `relay.Hub` 推送 WebSocket `push` 帧。
- **`GET /v1/messages?after_seq=<n>&limit=<1..100>`**：按 `inbox_seq` 升序补拉当前认证信箱未签收的密文。
- **`POST /v1/messages/ack`**：`{ "inbox_seq": 42, "msg_id": "..." }`，在同一 SQLite 事务内物理删除密文、关联租约并写入 `media_cleanup_jobs` 发件箱任务，提交后立即通知后台清理线程。响应确认本地事务已提交，远端删除失败会退避重试，重启后继续。
- **`GET /v1/ws`**：双向 JSON 控制帧（`push` / `pull_since` / `pull_resp` / `ack` / `ack_ok` / `ping` / `pong`）。

## 5. 大文件分片直传（Cloudflare R2 `easychat`）

1. **`POST /v1/media/init`**
   - 受 IP 限流、单邮箱预算（在途数/未签收字节/24h 滚动累计）与全局临时存储预算约束，超限返回 `429`。
   - 先在 SQLite 事务原子预留额度，再创建 R2 分片上传，并对每片签发绑定预期 `Content-Length` 的短效预签名 PUT URL（30 分钟）。
   - 响应返回 `blob_id`、`upload_id`、`object_key`、`chunk_size`、`part_count`、`expected_ciphertext_bytes`、`part_urls`（含 `content_length`）、`expires_at`。
2. 客户端使用文件句柄流式 AES-256-GCM 加密，逐片上传至预签名 URL 并记录每片 `ETag`。
3. **`POST /v1/media/complete`**
   - 合并前通过 R2 `ListParts` 核对分片数、连续编号、ETag 与每片实际字节数；合并后通过 `HeadObject` 复核总密文长度。任何不符均立即删除租约并入队中止/删除任务。
   - 校验通过后标记完成、写入 24h 计量事件，并一次性返回 `claim_token`（服务端仅存 SHA-256 哈希）。
   - 普通重复调用不重复计费、不返回凭证。完成响应丢失时，由已登录上传者使用原 `blob_id`、`upload_id`、`parts` 和 `recover_claim: true` 重试。若已完成且未绑定，在原有效期内原子轮换凭证，旧凭证立即失效。已绑定返回 409。若 R2 已合并但本地未提交，通过对象长度复核后继续提交。客户端在本次发送中最多重试 4 次，不重传分片。
4. **`POST /v1/media/abort`**：客户端取消或中途失败时主动中止未绑定上传（`uploading` → `abort_multipart`，`completed` 未投递 → `delete_object`），释放业务租约。全局字节额度由清理任务继承，远端清理成功并确认任务后释放。
5. **`GET /v1/media/download?blob_id=<id>`**
   - 校验当前认证邮箱拥有引用该租约、未过期且未 ACK 的信封（未授权/未绑定/已 ACK/已过期均返回 `404`）。
   - 预签名 GET URL 有效期取 `min(15m, remaining_ttl)`。

## 6. 健康检查

- **`GET /healthz`**：返回 `200 OK` `{ "status": "ok", "pending_envelopes": 0, "pending_cleanup_jobs": 0, "cleanup_overdue_jobs": 0, "max_ttl_seconds": 172800, "server_time_unix_ms": ... }`，不含任何用户标识或存储桶名称。
