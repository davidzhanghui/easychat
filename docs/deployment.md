# Linux VPS 部署手册

目标主机：任意 Ubuntu 20.04+ `x86_64` VPS（建议 ≥ 1 vCPU、1 GiB 内存，`systemd` 托管）。通过环境变量 `EASYCHAT_DEPLOY_HOST` 指定你的 SSH 主机别名或 `user@host`。

## 1. Cloudflare R2 前置准备

1. 在 Cloudflare Dashboard → **R2** 创建存储桶 **`easychat`**。
2. 配置 **Object Lifecycle Rule**：前缀 `tmp/`，过期自动删除天数设为 **2 天（48 小时）**（作为服务端定时清理协程的云端兜底，防止异常情况下残留孤儿对象）。
3. 创建仅授权 `easychat` 桶的 API Token（`Object Read & Write`），记录 `Account ID`、`Access Key ID`、`Secret Access Key`。

## 2. 服务端目录与环境文件

在目标 VPS 上准备目录：

```bash
ssh "$EASYCHAT_DEPLOY_HOST" '
  sudo mkdir -p /opt/easychat /var/lib/easychat /etc/easychat
  sudo useradd --system --home /var/lib/easychat --shell /usr/sbin/nologin easychat 2>/dev/null || true
  sudo chown -R easychat:easychat /var/lib/easychat
'
```

将 [server/.env.example](../server/.env.example) 复制到 `/etc/easychat/relayd.env` 并填入真实密钥（权限 `600`，属主 `root:easychat`）。

## 3. Caddy 自动 TLS 1.3 反向代理

参考 [server/deploy/Caddyfile.example](../server/deploy/Caddyfile.example) 配置域名反向代理至 `127.0.0.1:8080`（Caddy 自动申请/续期 Let's Encrypt 证书并原生透传 WebSocket Upgrade）。

### 3.1 无域名 IP 自签名 TLS 1.3（替代方案）

若暂未绑定域名，可通过 `EASYCHAT_TLS_CERT_FILE` / `EASYCHAT_TLS_KEY_FILE` 在 Go 服务端直接启用原生 TLS 1.3，并在客户端配置叶子证书 DER 的 SHA-256 指纹（Certificate Pinning）。签发自签名证书时**必须满足 Apple `.app`（iOS / macOS）合规策略**：

- 有效期 **`≤ 398 天`**（建议 `-days 390`，超过会触发 `SecTrust` `-67901` 拒绝连接）；
- 必须包含 `subjectAltName = IP:<VPS_IP>`、`extendedKeyUsage = serverAuth` 与 `keyUsage = critical,digitalSignature`；
- 在客户端 `Info.plist` 的 `NSAppTransportSecurity` 中不要与 `NSAllowsArbitraryLoads: true` 同时设置 `NSAllowsLocalNetworking: true`（后者会让前者在 Apple 平台上失效）。

生成示例（在 VPS 执行）：

```bash
openssl ecparam -name prime256v1 -genkey -noout -out /etc/easychat/tls/server.key
openssl req -new -x509 -sha256 -days 390 -key /etc/easychat/tls/server.key -out /etc/easychat/tls/server.crt \
  -subj "/CN=<VPS_IP>" \
  -addext "basicConstraints=critical,CA:FALSE" \
  -addext "keyUsage=critical,digitalSignature" \
  -addext "extendedKeyUsage=serverAuth" \
  -addext "subjectAltName=IP:<VPS_IP>"
openssl x509 -in /etc/easychat/tls/server.crt -outform DER | sha256sum | awk '{print $1}'
```

将最后一行输出的 64 位小写十六进制指纹写入本地被 `.gitignore` 忽略的 `.tls_sha256.txt`，填入客户端即可。

## 4. `systemd` 托管

```bash
scp server/deploy/easychat-relay.service "$EASYCHAT_DEPLOY_HOST":/etc/systemd/system/easychat-relay.service
ssh "$EASYCHAT_DEPLOY_HOST" 'sudo systemctl daemon-reload && sudo systemctl enable easychat-relay'
```

## 5. 一键发布与健康验收

从本地仓库根目录运行：

```bash
EASYCHAT_DEPLOY_HOST=<your-vps-ssh-host> ./scripts/deploy.sh
```

脚本执行流程：
1. 交叉编译 `CGO_ENABLED=0 GOOS=linux GOARCH=amd64` 静态二进制；
2. 上传至 `/opt/easychat/relayd.new` 并原子替换 `/opt/easychat/relayd`；
3. 重启 `easychat-relay.service`；
4. 轮询探测 `http://127.0.0.1:8080/healthz`（或 `EASYCHAT_HEALTH_URL`）确认服务健康。
