import EasyChatDomain
import SwiftUI

#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// 复制文本到系统剪贴板（iOS / macOS 通用）。
@MainActor
func easyChatCopyToPasteboard(_ text: String) {
    #if os(iOS)
    UIPasteboard.general.string = text
    #else
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    #endif
}

/// 由用户主动点击触发时读取系统剪贴板中的文本（禁止在视图出现时自动调用）。
@MainActor
func easyChatReadPasteboardString() -> String? {
    #if os(iOS)
    return UIPasteboard.general.string
    #else
    return NSPasteboard.general.string(forType: .string)
    #endif
}

/// 「我的临时连接码」卡片：二维码 + 连接码 + 复制 / 刷新（添加联系人弹窗与设置页共用）。
public struct MyPairingCodeCard: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: AppStore
    private let qrSize: CGFloat
    @State private var copiedCode = false

    public init(store: AppStore, qrSize: CGFloat = 168) {
        self.store = store
        self.qrSize = qrSize
    }

    public var body: some View {
        VStack(spacing: 14) {
            HStack {
                Text("我的临时连接码")
                    .font(.headline)
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                Spacer()
                Button {
                    copiedCode = false
                    Task {
                        await store.ensureRelayConnected()
                        await store.generatePairingCode()
                    }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(EasyChatTheme.primary(scheme))
                        #if os(iOS)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                        #endif
                }
                .buttonStyle(.plain)
                .accessibilityLabel("刷新临时连接码")
            }

            if let code = store.lastPairCode {
                if let qr = QRCodeRenderer.makeImage(from: code) {
                    qr
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: qrSize, height: qrSize)
                        .padding(12)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(EasyChatTheme.outline(scheme).opacity(0.5), lineWidth: 1)
                        )
                        .opacity(store.lastPairCodeIsOfflinePreview ? 0.45 : 1.0)
                }

                HStack(spacing: 10) {
                    Text(code)
                        .font(.callout.weight(.bold).monospaced())
                        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        easyChatCopyToPasteboard(code)
                        copiedCode = true
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            copiedCode = false
                        }
                    } label: {
                        Text(copiedCode ? "已复制" : "复制连接码")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .foregroundStyle(EasyChatTheme.onPrimaryContainer(scheme))
                            .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.lastPairCodeIsOfflinePreview)
                    .opacity(store.lastPairCodeIsOfflinePreview ? 0.45 : 1.0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(EasyChatTheme.surfaceLow(scheme), in: Capsule())
                .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
            } else {
                ProgressView("正在生成临时连接码…")
                    .padding(.vertical, 32)
            }

            Spacer(minLength: 0)

            Text("连接码 10 分钟内有效且仅可使用一次，对方扫码或输码后将自动完成双向配对。")
                .font(.caption2)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                .multilineTextAlignment(.center)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
    }
}

/// 安全指纹卡片：本机公钥指纹，或与某位联系人之间的会话安全指纹。
public struct SafetyFingerprintCard: View {
    @Environment(\.colorScheme) private var scheme
    let title: LocalizedStringKey
    let fingerprint: String
    let footnote: LocalizedStringKey
    @State private var copied = false

    public init(title: LocalizedStringKey, fingerprint: String, footnote: LocalizedStringKey) {
        self.title = title
        self.fingerprint = fingerprint
        self.footnote = footnote
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(EasyChatTheme.onSageContainer(scheme))
                Spacer()
                Button {
                    easyChatCopyToPasteboard(fingerprint)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                } label: {
                    Text(copied ? "已复制" : "复制指纹")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(EasyChatTheme.primary(scheme))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(EasyChatTheme.card(scheme), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            Text(fingerprint)
                .font(.callout.weight(.semibold).monospaced())
                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                .textSelection(.enabled)
            Text(footnote)
                .font(.caption2)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(EasyChatTheme.sageContainer(scheme).opacity(scheme == .dark ? 0.35 : 0.45), in: RoundedRectangle(cornerRadius: 12))
    }
}

extension SafetyFingerprintCard {
    /// 本机公钥安全指纹。
    @MainActor
    static func local(_ store: AppStore) -> SafetyFingerprintCard {
        SafetyFingerprintCard(
            title: "本机公钥安全指纹",
            fingerprint: store.localFingerprintDisplay(),
            footnote: "配对后联系人密钥仅存于本机，线下或语音核对指纹可防止服务端中间人替换公钥。"
        )
    }
}
