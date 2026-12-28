import EasyChatDomain
import SwiftUI

/// Stitch「本地身份创建」（手机端 & macOS 端自适应）。
public struct OnboardingView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: AppStore

    @State private var displayName: String = ""
    @State private var serverURL: String = ""
    @State private var pinnedCertSHA256: String = ""
    @State private var isWorking = false
    @State private var showImportHint = false

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        ZStack {
            EasyChatTheme.background(scheme)
                .ignoresSafeArea()

            ScrollView {
                VStack(spacing: 24) {
                    // 顶部品牌与主题切换
                    HStack {
                        HStack(spacing: 8) {
                            Image(systemName: "bolt.shield.fill")
                                .font(.title2)
                                .foregroundStyle(EasyChatTheme.primaryContainer(scheme))
                            Text("轻聊 EasyChat")
                                .font(.title3.weight(.bold))
                                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        }
                        Spacer()
                        Button {
                            store.toggleColorScheme(current: scheme)
                        } label: {
                            Image(systemName: scheme == .dark ? "sun.max.fill" : "moon.fill")
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                                .padding(8)
                                .background(EasyChatTheme.surface(scheme), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }

                    // 标题卡片
                    VStack(alignment: .leading, spacing: 12) {
                        LocalStatusPill("无需注册账号 · 仅本机保存")
                        Text("创建你的本机加密身份")
                            .font(.largeTitle.weight(.bold))
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        Text("文本、语音、图片、视频及 PDF / Office / Markdown 文件仅经服务端瞬时中转（最长 48 小时），签收后全部加密保存在本机。")
                            .font(.subheadline)
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    // 表单卡片
                    VStack(alignment: .leading, spacing: 16) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("本机显示昵称")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                            TextField("例如：林夏 / Mac 工作台", text: $displayName)
                                .textFieldStyle(.plain)
                                .padding(12)
                                .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 12))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12)
                                        .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                                )
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("中转服务地址")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                            TextField("https://relay.example.com", text: $serverURL)
                                .textFieldStyle(.plain)
                                .font(.system(.subheadline, design: .monospaced))
                                .padding(12)
                                .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 12))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12)
                                        .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                                )
                            if shouldWarnPlaintextHTTP {
                                Text("远程中转节点需使用 https://，无域名自签名节点请同时填写下方 SHA-256 指纹")
                                    .font(.caption2)
                                    .foregroundStyle(EasyChatTheme.primary(scheme))
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text("TLS 证书固定 SHA-256 指纹（自签名 HTTPS 必填）")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                            TextField("64 位十六进制指纹（使用公共域名 CA 时留空）", text: $pinnedCertSHA256)
                                .textFieldStyle(.plain)
                                .font(.system(.caption, design: .monospaced))
                                .padding(12)
                                .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 12))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12)
                                        .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                                )
                        }

                        // 安全提示
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "info.circle.fill")
                                .foregroundStyle(EasyChatTheme.sage(scheme))
                                .padding(.top, 2)
                            Text("iPhone 与 Mac 各自独立身份。云端不留存历史数据，卸载或清空本机后无法从服务器找回。")
                                .font(.caption)
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        }
                        .padding(12)
                        .background(EasyChatTheme.sageContainer(scheme).opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
                    }
                    .padding(20)
                    .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
                    .overlay(
                        RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius)
                            .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                    )

                    // 主按钮
                    VStack(spacing: 12) {
                        Button {
                            Task {
                                isWorking = true
                                let targetURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
                                if !targetURL.isEmpty {
                                    store.serverURLInput = targetURL
                                }
                                store.pinnedCertSHA256Input = pinnedCertSHA256.trimmingCharacters(in: .whitespacesAndNewlines)
                                await store.createLocalIdentity(displayName: displayName)
                                isWorking = false
                            }
                        } label: {
                            HStack(spacing: 8) {
                                if isWorking {
                                    ProgressView()
                                        .controlSize(.small)
                                        .tint(.white)
                                } else {
                                    Image(systemName: "lock.shield.fill")
                                }
                                Text("生成本机身份并开始使用")
                                    .font(.headline)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .foregroundStyle(.white)
                            .background(
                                displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? EasyChatTheme.primaryContainer(scheme).opacity(0.45)
                                    : EasyChatTheme.primaryContainer(scheme),
                                in: Capsule()
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isWorking)

                        Button {
                            showImportHint = true
                        } label: {
                            Text("从已有本地备份 (.ecbk) 恢复")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(EasyChatTheme.primary(scheme))
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(24)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .keyboardDismissToolbar()
        }
        .onAppear {
            if serverURL.isEmpty {
                serverURL = store.serverURLInput
            }
            if pinnedCertSHA256.isEmpty {
                pinnedCertSHA256 = store.pinnedCertSHA256Input
            }
        }
        .alert("从备份恢复", isPresented: $showImportHint) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("创建临时本机身份后，可在「导出记录与换机迁移」页面选择 .ecbk 文件并输入口令完整恢复。")
        }
    }

    private var shouldWarnPlaintextHTTP: Bool {
        let trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.hasPrefix("http://") else { return false }
        return !trimmed.hasPrefix("http://127.0.0.1") && !trimmed.hasPrefix("http://localhost")
    }
}
