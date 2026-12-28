#!/usr/bin/env bash
set -euo pipefail

HOST="${EASYCHAT_DEPLOY_HOST:?请先设置环境变量 EASYCHAT_DEPLOY_HOST（SSH 主机别名或 user@host）}"
REMOTE_DIR="/opt/easychat"
SERVICE_NAME="easychat-relay.service"
HEALTH_URL="${EASYCHAT_HEALTH_URL:-http://127.0.0.1:8080/healthz}"

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"

echo "▶ 1. 本地门禁与 linux/amd64 静态交叉编译..."
make verify

BIN_PATH="$REPO_ROOT/server/bin/relayd-linux-amd64"
echo "▶ 2. 上传二进制到 ${HOST}:${REMOTE_DIR}/relayd.new ..."
scp "$BIN_PATH" "${HOST}:${REMOTE_DIR}/relayd.new"

echo "▶ 3. 原子替换并重启 ${SERVICE_NAME} ..."
ssh "$HOST" "
  set -euo pipefail
  chmod +x ${REMOTE_DIR}/relayd.new
  mv -f ${REMOTE_DIR}/relayd.new ${REMOTE_DIR}/relayd
  sudo systemctl restart ${SERVICE_NAME}
  for i in 1 2 3 4 5 6 7 8 9 10; do
    if curl -fsS '${HEALTH_URL}'; then
      echo ''
      exit 0
    fi
    sleep 1
  done
  sudo systemctl status --no-pager ${SERVICE_NAME}
  exit 1
"
echo "✅ EasyChat 服务端已部署至 ${HOST} 并通过健康检查"
