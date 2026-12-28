# ADR-0004：Go + 纯 Go SQLite WAL 服务端与 Cloudflare R2 10MB 分片直传

- **状态**：已采纳
- **日期**：2026-12-28

## 背景

服务端部署于单台 Linux VPS（Ubuntu 20.04+ x86_64，2 GiB+ 内存），定位为极简盲化中转服务，暂不引入 PostgreSQL 运维负担。

## 决策

- 服务端采用 **Go + 纯 Go SQLite（`modernc.org/sqlite`）**：开启 `WAL`、`synchronous=FULL`、`busy_timeout=5000`，确保零 CGO（`CGO_ENABLED=0`）静态交叉编译，规避 Ubuntu 20.04 旧版 glibc 兼容性问题。
- 大文件使用 **Cloudflare R2（桶名 `easychat`）** 预签名直传：固定 **10 MB** 分片，视频上限 **200 MB**、非视频上限 **50 MB**，彻底绕过 Go 网关带宽与内存；R2 桶配置 2 天自动过期生命周期作为云端兜底。
- 保留 `storage` 与 `media` 接口抽象，未来连接量或吞吐超出单机 SQLite 时可无痛迁移至 PostgreSQL。

## 后果

- 优点：部署仅需单个静态二进制与一个 SQLite 文件，内存占用极低，大文件流量零中转成本。
- 代价：SQLite 适合单实例垂直扩展，后续若需多活集群再升级至 PostgreSQL。
