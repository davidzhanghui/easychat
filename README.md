<div align="center">
  <img src="docs/assets/app-icon.svg" width="112" height="112" alt="EasyChat App Icon" />
  <h1>EasyChat · 轻聊</h1>
  <p><strong>End-to-end encrypted, zero-retention 1-on-1 private chat for iOS &amp; macOS — powered by Signal Protocol and a self-hostable Go + SQLite WAL blind relay.</strong></p>

  <p>
    <a href="README.md"><strong>English</strong></a> &nbsp;·&nbsp;
    <a href="README_ZH.md">简体中文</a> &nbsp;·&nbsp;
    <a href="https://davidzhanghui.github.io/easychat/">Landing Page (with 46s Promo Film)</a> &nbsp;·&nbsp;
    <a href="https://davidzhanghui.github.io/easy-series/">Easy Series</a>
  </p>

  <p>
    <img src="https://img.shields.io/badge/Platform-iOS%2017%2B%20%7C%20macOS%2014%2B-C2410C?style=flat-square&logo=apple" alt="iOS 17+ & macOS 14+" />
    <img src="https://img.shields.io/badge/Crypto-Signal%20libsignal%20v0.110.0-3E6A00?style=flat-square" alt="Signal Protocol" />
    <img src="https://img.shields.io/badge/Relay-Go%20%2B%20SQLite%20WAL%20(%E2%89%A448h%20TTL)-A83300?style=flat-square&logo=go&logoColor=white" alt="Go Relay" />
    <img src="https://img.shields.io/badge/Media-R2%2010MB%20Chunked%20AEAD-59413A?style=flat-square" alt="Chunked AEAD" />
    <img src="https://img.shields.io/badge/Tests-83%20Automated%20(57%20Swift%20%2B%2026%20Go)-2D4F00?style=flat-square" alt="83 Automated Tests" />
    <img src="https://img.shields.io/badge/License-MIT-555555?style=flat-square" alt="MIT License" />
  </p>
</div>

---

## Why EasyChat?

Most messaging apps bind your social graph, message history, and media to central cloud accounts. **EasyChat (轻聊)** takes the opposite stance: the server is a **blind, ephemeral mailbox**, never an archive.

- **Zero Cloud Retention (Destroy on Ack)**: The relay stores **zero** user profiles, **zero** contact lists, and **zero** plaintext messages. Encrypted envelopes live only up to a hard **48-hour TTL** and are **physically deleted** the moment the receiver persists locally and sends `ClientAck`.
- **Independent Device Identities**: iPhone and Mac each hold an isolated Ed25519 identity and Signal ratchet state (single-device, single-ratchet). Move devices via encrypted LAN nearby migration or `.ecbk` passphrase archives — never via a cloud sync server.
- **No-Loss Delivery Loop**: Sender-side idempotent Outbox retries, SQLite WAL monotonic `inbox_seq`, reconnect `PullSince` catch-up, and strict "persist locally before sending `ClientAck`" ensure messages survive flaky networks.
- **Single-Binary Self-Hosting + R2 Direct Upload**: Deploy one static Go binary (`CGO_ENABLED=0`) behind Caddy TLS 1.3 on a modest Linux VPS. Videos (up to **200 MB**) and files (up to **50 MB**) stream directly to Cloudflare R2 in **10 MB** encrypted chunks, keeping relay RAM usage flat.

---

## Screenshots & 46s Promo Film

<div align="center">
  <table>
    <tr>
      <td align="center" width="50%">
        <img src="docs/screenshots/mac-chat-light.png" alt="EasyChat macOS Warm Linen Workspace" /><br />
        <sub><strong>macOS Light (Warm Linen)</strong> — 3-column layout, PDF card, voice waveform &amp; delivery status</sub>
      </td>
      <td align="center" width="50%">
        <img src="docs/screenshots/mac-chat-dark.png" alt="EasyChat macOS Dark Mode" /><br />
        <sub><strong>macOS Dark</strong> — Adaptive terracotta &amp; sage semantic palette</sub>
      </td>
    </tr>
    <tr>
      <td align="center" width="50%">
        <img src="docs/screenshots/mac-pairing.png" alt="EasyChat Mutual QR Pairing" /><br />
        <sub><strong>Mutual QR Pairing</strong> — One-time 10-minute code with camera &amp; image scan</sub>
      </td>
      <td align="center" width="50%">
        <img src="docs/screenshots/mac-storage.png" alt="EasyChat Storage & Cache Manager" /><br />
        <sub><strong>Local Vault Storage</strong> — Category breakdown, per-chat purge &amp; wipe</sub>
      </td>
    </tr>
  </table>
  <br />
  <table>
    <tr>
      <td align="center" width="25%">
        <img src="docs/screenshots/ios-chats.png" width="220" alt="EasyChat iOS Chats Tab" /><br />
        <sub><strong>3-Tab Chats</strong></sub>
      </td>
      <td align="center" width="25%">
        <img src="docs/screenshots/ios-chat-room.png" width="220" alt="EasyChat iOS Chat Room" /><br />
        <sub><strong>Chat &amp; Composer</strong></sub>
      </td>
      <td align="center" width="25%">
        <img src="docs/screenshots/ios-contact-safety.png" width="220" alt="EasyChat Safety Number" /><br />
        <sub><strong>16-Digit Fingerprint</strong></sub>
      </td>
      <td align="center" width="25%">
        <img src="docs/screenshots/ios-backup.png" width="220" alt="EasyChat Backup & Migration" /><br />
        <sub><strong>LAN &amp; .ecbk Backup</strong></sub>
      </td>
    </tr>
  </table>
</div>

> **46s Promo Film & Interactive Simulator**: Open the [Landing Page](https://davidzhanghui.github.io/easychat/) (or [`docs/index.html`](docs/index.html)) to watch the 1080p film ([`docs/assets/easychat-promo.mp4`](docs/assets/easychat-promo.mp4)) and interactively test the E2EE destroy-on-ack relay lifecycle and symmetric safety-number verification.

---

## Core Features

### 1. Signal Protocol E2EE & Symmetric Safety Numbers
- Built on official **`signalapp/libsignal` `v0.110.0`** (X3DH + Double Ratchet) for forward secrecy and post-compromise security.
- Mutual one-time pairing codes (10-minute expiry, single-use) via QR scan, image decode, or paste exchange Ed25519 identity keys and per-peer `DeliveryToken`s.
- Symmetric **16-digit Safety Number** (`7926 · 9734 · 8954 · 6487`) lets peers verify out-of-band that keys were never substituted.

### 2. Zero-Retention Blind Relay & Reliable Delivery
- **Go + pure Go SQLite (`modernc.org/sqlite`, WAL mode, `CGO_ENABLED=0`)** with a hard startup check refusing any offline TTL above **48 hours**.
- **Ed25519 Challenge-Response Auth**: Single-use 2-minute challenges issue short-lived HMAC Bearer tokens; stored `DeliveryToken` SHA-256 hashes block unsolicited spam.
- **No-Loss Pipeline**: Outbox retries → idempotent `msg_id` insert returning `inbox_seq` → WSS push / `PullSince` catch-up → atomic local commit → `ClientAck` → immediate physical `DELETE`.

### 3. 10 MB Chunked AEAD Media & Rich Previews
- Fixed **10 MB** `AES-256-GCM` streaming chunks with per-chunk HKDF nonces and AAD bound to `blob_id | chunk_index | is_final` (prevents tampering, reordering, truncation, and cross-file substitution).
- Hard quotas: **200 MB** videos (up to 20 chunks) and **50 MB** non-video files (up to 5 chunks) uploaded directly to Cloudflare R2 (`easychat` bucket) via presigned URLs.
- Built-in local previewers for images, videos, voice waveforms, PDF, Office/QuickLook, and syntax-highlighted source code (JSON, Markdown, HTML, code).

### 4. Native iOS & macOS 3-Tab UX (ADR-0007)
- **iOS 17+**: Independent `NavigationStack` tabs (**Chats / Contacts / Settings**) with native edge swipe-back, hold-to-talk voice recorder, photo/camera/file composer, and album saver.
- **macOS 14+**: 3-column desktop workspace (76pt icon rail, searchable list, chat/settings detail) with keyboard shortcuts (`⌘N`, `⌘1`, `⌘2`, `⌘F`, `⌘,`, `⇧⌘E`).
- **Conversation/Contact Decoupling**: Deleting a chat physically wipes local messages and encrypted attachments while keeping the contact and Signal session; deleting a contact atomically purges contact, history, attachments, and ratchet state.
- **Themes & Bilingual UI**: Warm Linen light / dark / system themes and instant **Simplified Chinese / English** switching backed by String Catalog (`Localizable.xcstrings`).

### 5. Zero-Plaintext Local Vault & Migration
- Every identity key, contact, message, cursor, and attachment blob is encrypted at rest via `AES-256-GCM` (`EncryptedVaultStore`) under a device Keychain master key (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).
- **LAN Nearby Migration** (Bonjour `_easychat-mig._tcp`) and **`.ecbk` encrypted backup archives** (salted HMAC-SHA256 KDF + `AES-256-GCM`, schema v3 with legacy v2 import compatibility).

---

## Architecture

```mermaid
flowchart LR
    subgraph ClientA["Sender (iOS / macOS SwiftUI)"]
        A_UI["SwiftUI 3-Tab / 3-Col"]
        A_Out["Outbox & Local Vault<br/>(AES-256-GCM)"]
        A_Crypto["libsignal v0.110.0<br/>+ 10MB Chunked AEAD"]
    end

    subgraph Server["Blind Relay (Go static binary)"]
        Caddy["Caddy (TLS 1.3 / WSS)"]
        GW["relayd HTTP + WS"]
        DB["SQLite WAL<br/>TTL ≤ 48h"]
        Purger["TTL Purger"]
    end

    subgraph Storage["Cloudflare R2"]
        R2["Bucket: easychat<br/>10MB Encrypted Chunks"]
    end

    subgraph ClientB["Receiver (iOS / macOS SwiftUI)"]
        B_Crypto["Decrypt & Verify AAD"]
        B_DB["Local Encrypted Vault"]
    end

    A_UI --> A_Out --> A_Crypto
    A_Crypto -->|"1. Presigned PUT (10MB chunks)"| R2
    A_Crypto -->|"2. Ciphertext Envelope"| Caddy --> GW
    GW -->|"3. Idempotent insert + inbox_seq"| DB
    GW -->|"4. Push / PullSince"| B_Crypto
    R2 -->|"5. Presigned GET"| B_Crypto
    B_Crypto -->|"6. Atomic local commit"| B_DB
    B_DB -->|"7. ClientAck"| GW
    GW -->|"8. Physical DELETE"| DB
    GW -->|"8. DeleteObject"| R2
    Purger --> DB
    Purger --> R2
```

### Strict Layer Boundaries (Enforced by `scripts/static-guard.sh`)
- **Client (`client/EasyChatCore`)**: `EasyChatDomain` (zero deps) ← `EasyChatCrypto` / `EasyChatStorage` ← `EasyChatTransport` (no UI imports, no `try!`).
- **Server (`server/`)**: `internal/config` (zero internal deps) ← `internal/storage`, `internal/auth`, `internal/media` ← `internal/relay`, `internal/httpapi`.

---

## Project Structure

```text
easychat/
├── AGENTS.md                 # Single source of truth for engineering rules
├── CLAUDE.md                 # Thin wrapper importing @AGENTS.md
├── LICENSE                   # MIT License
├── Makefile                  # Unified build, test, guard & cross-compile targets
├── README.md                 # English documentation
├── README_ZH.md              # Simplified Chinese documentation
├── wrangler.jsonc            # Cloudflare Workers Static Assets config (./docs)
├── vercel.json               # Vercel static deployment config (./docs)
├── proto/easychat.proto      # Protobuf v3 wire contract
├── docs/                     # Landing page (index.html), SEO, assets, screenshots, ADRs
│   ├── index.html            # Bilingual interactive landing page + E2EE simulator
│   ├── robots.txt            # Search crawler rules
│   ├── sitemap.xml           # Sitemap index
│   ├── screenshots/          # Real macOS & iOS demo screenshots
│   ├── assets/               # App icon, 46s promo MP4, poster & 3:4/4:3/16:9 covers
│   └── adr/                  # Architecture Decision Records (0001–0007)
├── server/                   # Go + SQLite WAL + Cloudflare R2 blind relay service
├── client/                   # Swift 6 + SwiftUI iOS/macOS app & EasyChatCore package
├── scripts/                  # static-guard, Git hooks, libsignal builder, app builders
└── .github/workflows/ci.yml  # CI: repo-guard, server-ci (-race), client-ci (zero warnings)
```

---

## Quick Start

### Prerequisites
- **Go 1.23+** (for the relay server & static Linux cross-compile)
- **Swift 6 / Xcode 16+** & **XcodeGen** (for iOS / macOS apps)
- **Rust toolchain** (only when compiling `libsignal` XCFramework from source for macOS)

```bash
# 1. Clone and enable local pre-commit / pre-push guards
git clone https://github.com/davidzhanghui/easychat.git
cd easychat
make install-hooks

# 2. Run the full quality gate (static guard, Go -race tests, Swift zero-warning tests, Linux build)
make verify

# 3. Fetch/build official libsignal v0.110.0 XCFramework
make build-libsignal        # iOS prebuilt XCFramework
# Or build both macOS arm64 + iOS slices:
# ./scripts/build-libsignal-xcframework.sh --macos-and-ios

# 4. Build native apps
make build-macos            # Outputs build/macos/EasyChat.app (CODESIGN_IDENTITY or ad-hoc)
make build-ios-sim          # Builds iOS Simulator app with Keychain entitlements
```

To self-host the relay daemon with Caddy TLS 1.3 and Cloudflare R2, follow [docs/deployment.md](docs/deployment.md).

---

## Documentation

- [Architecture Guide](docs/architecture.md)
- [Protocol Specification](docs/protocol.md)
- [Verification Scenarios (Given / When / Then)](docs/verification-scenarios.md)
- [VPS Deployment Guide](docs/deployment.md)
- [Architecture Decision Records (ADRs)](docs/adr/README.md)
- [Client Package Overview](client/README.md)

## Scope & Current Limitations

EasyChat intentionally focuses on **1-on-1 private messaging**. Group chat, voice/video calls, cloud account login, and cloud history sync are out of scope by design.

## Easy Series & License

Part of the **[Easy Series (轻系列)](https://davidzhanghui.github.io/easy-series/)** — local-first, restrained, native-speed open-source software by David (`@davidzhanghui`).

Released under the **[MIT License](LICENSE)** © 2026 David Zhang.
