import SwiftUI

#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// Stitch「添加联系人」（临时连接码生成/刷新/复制 + 二维码 + 输入配对 + 安全指纹）。
public struct AddContactView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore

    @State private var peerCodeInput: String = ""
    @State private var copied = false

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    LocalStatusPill("仅本机保存 · 服务端不维护好友列表")

                    // 我的连接码
                    VStack(spacing: 14) {
                        HStack {
                            Text("我的临时连接码")
                                .font(.headline)
                                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                            Spacer()
                            Button {
                                Task { await store.generatePairingCode() }
                            } label: {
                                Label("刷新", systemImage: "arrow.clockwise")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(EasyChatTheme.primary(scheme))
                            }
                            .buttonStyle(.plain)
                        }

                        if let code = store.lastPairCode {
                            if let qr = QRCodeRenderer.makeImage(from: code) {
                                qr
                                    .interpolation(.none)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 148, height: 148)
                                    .padding(10)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                            }

                            HStack(spacing: 10) {
                                Text(code)
                                    .font(.title3.weight(.bold).monospaced())
                                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                                Button {
                                    copyToPasteboard(code)
                                    copied = true
                                } label: {
                                    Text(copied ? "已复制" : "复制")
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .foregroundStyle(.white)
                                        .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        } else {
                            ProgressView("正在生成临时连接码…")
                                .padding(.vertical, 20)
                        }
                    }
                    .padding(18)
                    .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
                    .overlay(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))

                    // 输入对方连接码
                    VStack(alignment: .leading, spacing: 12) {
                        Text("输入对方连接码")
                            .font(.headline)
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        TextField("例如：EC-8942-K7M3", text: $peerCodeInput)
                            .textFieldStyle(.plain)
                            .font(.system(.body, design: .monospaced))
                            .padding(12)
                            .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))

                        Button {
                            Task { await store.claimPairingCode(peerCodeInput) }
                        } label: {
                            Text("发起加密配对并保存至本机")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .foregroundStyle(.white)
                                .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(peerCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(18)
                    .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
                    .overlay(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))

                    // 本机公钥安全指纹
                    VStack(alignment: .leading, spacing: 6) {
                        Text("本机公钥安全指纹")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(EasyChatTheme.sage(scheme))
                        Text(store.localFingerprintDisplay())
                            .font(.callout.weight(.semibold).monospaced())
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        Text("配对后联系人密钥仅存于本机，核对指纹可防止服务端中间人替换公钥。")
                            .font(.caption2)
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(EasyChatTheme.sageContainer(scheme).opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                }
                .padding(20)
            }
            .background(EasyChatTheme.background(scheme))
            .navigationTitle("添加联系人")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .frame(minWidth: 420, minHeight: 540)
        .task {
            if store.lastPairCode == nil {
                await store.generatePairingCode()
            }
        }
    }

    private func copyToPasteboard(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
