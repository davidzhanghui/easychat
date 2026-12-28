# 核心行为验收场景（Given / When / Then）

以下场景用于持续保障 **EasyChat（轻聊）** 的安全性、可靠性与配额红线，尽量与自动化测试一一对应。

## 1. 自动化验收矩阵（当前已覆盖）

### 1.1 端到端加密与安全指纹
- **S-E2EE-01 安全指纹对称性**
  - Given 两位联系人 A、B 各自的身份公钥
  - When A 计算 `fingerprint(A, B)`，B 计算 `fingerprint(B, A)`
  - Then 双方生成的 16 位数字分组完全一致；任一方更换公钥后指纹必然变化。
- **S-E2EE-02 10MB 流式分片加解密与防篡改**
  - Given 任意长度文件（空文件、单块、恰好整除切片、多块）与 `blobID`
  - When 流式分片加密后再解密
  - Then 还原字节与原文完全一致；若篡改任意密文字节、交换两片顺序、截断末尾分片或替换 `blobID`，解密必须立即报错拒绝。
- **S-E2EE-03 Signal 会话契约往返**
  - Given 双方建立 Signal 会话
  - When A 加密多条消息发送给 B
  - Then B 解密后内容一致，且密文不包含明文子串。

### 1.2 配额与 TTL 红线
- **S-QUOTA-01 大文件大小限制**
  - Given 固定切片 `10 MiB`
  - When 发起 `200 MiB` 视频上传 → 通过且 `part_count = 20`
  - When 发起 `200 MiB + 1 B` 视频上传 → 拒绝
  - When 发起 `50 MiB` 非视频文件上传 → 通过且 `part_count = 5`
  - When 发起 `50 MiB + 1 B` 非视频文件上传 → 拒绝
  - When 发起 `0 B` 或负数大小上传 → 拒绝
- **S-TTL-01 服务端最大 TTL 硬限制**
  - Given 服务端配置 `MAX_TTL` 超过 `48h`
  - When 启动服务端
  - Then 配置校验立即报错拒绝启动。

### 1.3 无账号鉴权与防垃圾消息
- **S-AUTH-01 Ed25519 Challenge-Response**
  - Given 客户端持有本机 Ed25519 密钥对
  - When 签名正确 Challenge → 获得短期 Bearer Token；重复提交同一 Challenge → 拒绝；使用错误私钥签名 → 拒绝。
- **S-AUTH-02 临时连接码一次性领取**
  - Given A 创建连接码
  - When B 首次领取 → 成功；第三方或 B 第二次领取 → 返回未找到/已失效。
- **S-AUTH-03 Delivery Token 投递授权**
  - Given 未注册或已吊销的 Delivery Token
  - When 向 B 信箱投递消息 → 服务端返回 `403` 且不写入 SQLite。

### 1.4 不丢消息与签收即销毁
- **S-REL-01 发送端 Outbox 幂等重发**
  - Given 网络抖动导致首次发送未收到 `RelayAck`
  - When 客户端用同一 `msg_id` 重发
  - Then 服务端返回 `duplicate: true` 且仅保存 1 条密文；客户端收到 `RelayAck` 后才移出重试队列。
- **S-REL-02 离线补拉与顺序保障**
  - Given B 离线期间 A 发送 5 条消息
  - When B 重连调用 `PullSince(after_seq = 0)`
  - Then B 按 `inbox_seq` 升序完整收到全部 5 条。
- **S-REL-03 先落盘再 ACK**
  - Given B 收到消息但模拟本地数据库落盘失败
  - When 处理完成
  - Then B 绝不发送 `ClientAck`；下次重试仍可重新拉取并成功落盘。
- **S-REL-04 签收后服务端物理销毁**
  - Given B 成功落盘并发送 `ClientAck`
  - When 服务端处理完成
  - Then SQLite 中对应密文记录被物理 `DELETE`（留存为 0），关联 R2 临时对象被同步删除。
- **S-REL-05 48 小时 TTL 自动清理**
  - Given 一条未签收密文与临时附件租约超过 48h
  - When 清理任务执行
  - Then SQLite 密文行与对应 R2 临时对象均被彻底删除。

## 2. 真机与线上抽检项（后续壳工程与上线阶段执行）

- `[真机抽检]` iOS 应用切后台/被杀进程后，收到 APNs 静默/唤醒通知时 **Notification Service Extension** 能在 24MB 内存限制内完成解密并展示通知预览。
- `[真机抽检]` iOS 与 macOS 端真实上传 200MB 视频至 Cloudflare R2 `easychat` 桶（20 片并发直传）并由对端流式下载解密播放无 OOM。
- `[真机抽检]` 局域网近场换机（Wi-Fi Bonjour + PAKE + TLS）不经服务端完成历史迁移。
- `[线上抽检]` 生产 VPS 执行真实部署后验证 `/healthz`、WSS 长连接保活、R2 桶 2 天生命周期规则生效。

## 可靠投递与备份恢复

| 前置条件 | 操作 | 验收结果 |
|---|---|---|
| 本地索引写入失败 | 收到新消息 | 消息、未读数和会话状态均未变更，不发送 ACK |
| 已成功落盘 | ACK 超时后重复投递，重启并回复 | 不重复解密或计未读，回复可被解密 |
| 两个操作以同一会话快照开始 | 交错提交 | 拒绝过时写入，用最新状态重试 |
| 本机已有附件 | 恢复含同名附件的备份 | 失败时原数据完整，成功时重启可读取新附件 |
| 完成响应丢失或 R2 合并后本地提交失败 | 原上传者重试完成 | 不重传、不重复计费，原凭证失效，已绑定禁止轮换 |
| R2 删除或中止失败 | ACK 或主动取消后重新申请额度 | 请求不等待 R2，失败及重启后仍计入全局预算，清理成功后释放 |
