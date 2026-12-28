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
