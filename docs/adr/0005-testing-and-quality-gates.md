# ADR-0005：测试金字塔、零外部依赖 Git Hooks 与双轨 CI 门禁

- **状态**：已采纳
- **日期**：2026-12-28

## 背景

安全与可靠性是加密聊天应用的生命线，需要从第一天起就把测试基建和质量门禁做扎实，同时避免引入脆弱的本地工具链依赖（如本地 Docker 或系统 Python 差异）。

## 决策

- **静态守卫零依赖**：`scripts/static-guard.sh` 使用纯 bash 与标准 UNIX 工具实现，覆盖冲突标记、秘密泄漏、分层单向依赖、`try!` 拦截、`gofmt` 与脚本语法检查。
- **三层门禁**：
  1. `pre-commit`：秒级检查暂存区；
  2. `pre-push`：全量静态检查 + 按变更目录运行 `make test-server` / `make test-client`；
  3. GitHub Actions CI：`repo-guard` + `server-ci`（`ubuntu-latest`，`-race` + Linux 交叉编译）+ `client-ci`（`macos-15`，零警告）。
- **测试基建**：
  - 服务端：单元测（config / auth / storage / media / hub）+ 端到端 HTTP/WS 集成测试（覆盖鉴权、一次性连接码、投递授权、离线补拉、幂等去重、签收物理销毁、48h TTL 清理、配额边界）。
  - 客户端：领域配额测 + 安全指纹与 10MB 流式分片篡改/乱序/截断测 + Signal 契约测 + Outbox 重试/先落盘再 ACK/补拉顺序测。

## 后果

- 优点：每次提交与迭代都能秒级/分钟级获得确定性反馈，从源头防止丢消息、加密降级与架构腐化。
