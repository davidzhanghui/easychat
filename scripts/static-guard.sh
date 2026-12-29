#!/usr/bin/env bash
set -euo pipefail

MODE="${1:---all}"
if [[ "$MODE" != "--all" && "$MODE" != "--staged" ]]; then
  echo "用法: $0 [--all|--staged]" >&2
  exit 2
fi

REPO_ROOT="$(git rev-parse --show-toplevel)"
cd "$REPO_ROOT"

FAIL=0
fail() {
  echo "❌ [static-guard] $1" >&2
  FAIL=1
}

collect_files() {
  if [[ "$MODE" == "--staged" ]]; then
    git diff --cached --name-only --diff-filter=ACM
  else
    {
      git ls-files
      git ls-files --others --exclude-standard
    } | sort -u
  fi
}

FILES=()
while IFS= read -r line; do
  [[ -n "$line" ]] && FILES+=("$line")
done < <(collect_files)

# 1. 禁提交文件与大文件检查（普通文件 > 2 MiB，宣传视频 > 15 MiB）
MAX_FILE_BYTES=$((2 * 1024 * 1024))
MAX_PROMO_VIDEO_BYTES=$((15 * 1024 * 1024))
if ((${#FILES[@]} > 0)); then
  for f in "${FILES[@]}"; do
    [[ ! -e "$f" ]] && continue
    case "$f" in
      *.DS_Store|.commandcode/*|*/.commandcode/*|*.p12|*.pem|*.key|*.mobileprovision|*.db|*.db-wal|*.db-shm|*.sqlite|*.sqlite3|*.ecbk|*.rnbk|.tls_sha256.txt)
        fail "禁止提交敏感/临时文件: $f"
        ;;
      .env|.env.*|*/.env|*/.env.*)
        if [[ "$f" != *.env.example ]]; then
          fail "禁止提交真实环境文件: $f"
        fi
        ;;
    esac

    if [[ -f "$f" ]]; then
      size=$(wc -c < "$f" | tr -d ' ')
      limit=$MAX_FILE_BYTES
      case "$f" in
        docs/assets/*-promo.mp4)
          limit=$MAX_PROMO_VIDEO_BYTES
          ;;
      esac
      if (( size > limit )); then
        fail "文件超过大小上限 ($size bytes > $limit bytes): $f"
      fi
    fi
  done
fi

# 2. 合并冲突标记与私钥泄漏扫描
if ((${#FILES[@]} > 0)); then
  for f in "${FILES[@]}"; do
    [[ ! -f "$f" ]] && continue
    if grep -qE '^(<<<<<<< |>>>>>>> )' "$f" 2>/dev/null; then
      fail "检测到合并冲突标记: $f"
    fi
    if [[ "$f" != "scripts/static-guard.sh" ]]; then
      if grep -qE 'BEGIN (RSA |EC |OPENSSH |ENCRYPTED )?PRIVATE KEY' "$f" 2>/dev/null; then
        fail "检测到私钥内容泄漏: $f"
      fi
      if grep -qE 'AKIA[0-9A-Z]{16}' "$f" 2>/dev/null; then
        fail "检测到 AWS/云厂商 Access Key 泄漏: $f"
      fi
      if grep -qiE '(racknerd|sh-server|zkf15138|ShuLan|746BDF578063DE5305649B870B1EA409BE41E9EF)' "$f" 2>/dev/null; then
        fail "检测到个人/主机敏感信息残留: $f"
      fi
    fi
  done
fi

# 3. 源码硬编码本机路径检查（server/ 与 client/，排除第三方 Vendor/ 与构建产物）
if grep -rnE '/Users/[A-Za-z0-9._-]+/' server client --exclude-dir=.build --exclude-dir=.swiftpm --exclude-dir=bin --exclude-dir=Vendor --exclude-dir=DerivedData --exclude-dir='*.xcodeproj' 2>/dev/null; then
  fail "源码中禁止硬编码 /Users/<name>/ 本机路径"
fi

# 4. 客户端分层红线与 try! 检查
if [[ -d "client/EasyChatCore/Sources" ]]; then
  if grep -rnE '^\s*import\s+(SwiftUI|UIKit|AppKit)\b' client/EasyChatCore/Sources 2>/dev/null; then
    fail "EasyChatCore 禁止依赖 UI 框架 (SwiftUI/UIKit/AppKit)"
  fi
  if grep -rnE '^\s*import\s+(EasyChatCrypto|EasyChatStorage|EasyChatTransport)\b' client/EasyChatCore/Sources/EasyChatDomain 2>/dev/null; then
    fail "EasyChatDomain 禁止反向依赖上层模块"
  fi
  if grep -rnE '\btry!' client/EasyChatCore/Sources 2>/dev/null; then
    fail "EasyChatCore 生产代码禁止使用 try!"
  fi
fi

# 5. 服务端分层红线检查
for pkg in config storage auth media; do
  dir="server/internal/$pkg"
  [[ ! -d "$dir" ]] && continue
  if grep -rnE '"easychat/server/internal/(httpapi|relay)"' "$dir" 2>/dev/null; then
    fail "服务端 $dir 禁止反向依赖 httpapi/relay"
  fi
done
if [[ -d "server/internal/config" ]]; then
  if grep -rnE '"easychat/server/internal/' server/internal/config 2>/dev/null; then
    fail "服务端 internal/config 必须保持零内部依赖"
  fi
fi

# 6. Go 格式化校验（仅全量或暂存含 .go）
if command -v gofmt >/dev/null 2>&1 && [[ -d "server" ]]; then
  unfmt="$(cd server && gofmt -l .)"
  if [[ -n "$unfmt" ]]; then
    fail "以下 Go 文件未执行 gofmt: $unfmt"
  fi
fi

# 7. Shell 脚本语法检查
for s in scripts/*.sh scripts/hooks/*; do
  [[ ! -f "$s" ]] && continue
  if ! bash -n "$s"; then
    fail "脚本语法错误: $s"
  fi
done

if (( FAIL != 0 )); then
  exit 1
fi
echo "✅ [static-guard] 全部静态检查通过 ($MODE)"
