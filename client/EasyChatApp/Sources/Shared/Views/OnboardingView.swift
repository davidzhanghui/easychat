import EasyChatDomain
import EasyChatStorage
import SwiftUI
import UniformTypeIdentifiers

/// Stitch「本地身份创建」（手机端单列 & macOS 端双栏居中卡片自适应，支持首屏直接从 `.ecbk` 恢复）。
public struct OnboardingView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore

    @State private var displayName: String = ""
    @State private var serverURL: String = ""
    @State private var pinnedCertSHA256: String = ""
    @State private var showAdvancedRelay = false
    @State private var isWorking = false

    // 首屏直接导入 `.ecbk` 恢复
    @State private var showBackupImporter = false
    @State private var pendingBackupURL: URL?
    @State private var restorePassphrase: String = ""
    @State private var showRestoreSheet = false
    @State private var isRestoring = false
    @State private var restoreError: String?

    public init(store: AppStore) {
        self.store = store
    }

    private var canCreate: Bool {
        !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isWorking
    }

    public var body: some View {
        ZStack {
            EasyChatTheme.background(scheme)
                .ignoresSafeArea()

            #if os(macOS)
            macOSLayout
            #else
            mobileLayout
            #endif
        }
        .onAppear {
            if serverURL.isEmpty {
                serverURL = store.serverURLInput
            }
            if pinnedCertSHA256.isEmpty {
                pinnedCertSHA256 = store.pinnedCertSHA256Input
            }
            if !pinnedCertSHA256.isEmpty {
                showAdvancedRelay = true
            }
        }
        .fileImporter(isPresented: $showBackupImporter, allowedContentTypes: [.data]) { result in
            guard case .success(let url) = result else { return }
            pendingBackupURL = url
            restorePassphrase = ""
            restoreError = nil
            showRestoreSheet = true
        }
        .sheet(isPresented: $showRestoreSheet) {
            restorePassphraseSheet
        }
    }

    // MARK: - macOS 双栏居中卡片（对齐 Stitch OnboardingDesktop.html）

    private var macOSLayout: some View {
        VStack(spacing: 0) {
            // 顶部品牌与状态栏
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    brandMark(size: 28)
                    Text("轻聊 EasyChat · 首次启动向导")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                }
                Spacer()
                CircleIconButton(
                    systemImage: scheme == .dark ? "sun.max.fill" : "moon.fill",
                    label: scheme == .dark ? "切换浅色模式" : "切换深色模式"
                ) {
                    store.toggleColorScheme(current: scheme)
                }
                LocalStatusPill("零云端账号 · 纯本地存储")
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)

            Divider().overlay(EasyChatTheme.outline(scheme))

            ScrollView {
                HStack(alignment: .top, spacing: 32) {
                    // 左侧品牌与本地加密库说明
                    VStack(alignment: .leading, spacing: 18) {
                        brandMark(size: 54)

                        Text("欢迎使用轻聊桌面端")
                            .font(.title.weight(.bold))
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))

                        Text("无需手机号或云端账号。所有文本、语音、图片、视频及 PDF / Office / Markdown 文件经服务端瞬时中转（最长 48 小时），对方签收后立即销毁，完整保存在你的 Mac 本机加密库中。")
                            .font(.subheadline)
                            .lineSpacing(4)
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                            .fixedSize(horizontal: false, vertical: true)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Mac 本地加密库默认路径")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                            Text(store.vaultStats.vaultPathDisplay)
                                .font(.caption.monospaced())
                                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                                .textSelection(.enabled)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(EasyChatTheme.surface(scheme), in: RoundedRectangle(cornerRadius: 12))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                        )

                        Spacer(minLength: 0)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    // 右侧表单与操作卡片
                    VStack(alignment: .leading, spacing: 16) {
                        nicknameField
                        advancedRelayDisclosure
                        privacyNotice
                        actionButtons
                    }
                    .padding(24)
                    .frame(width: 400)
                    .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: 20))
                    .overlay(
                        RoundedRectangle(cornerRadius: 20)
                            .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                    )
                }
                .padding(32)
                .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 24))
                .overlay(
                    RoundedRectangle(cornerRadius: 24)
                        .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                )
                .frame(maxWidth: 860)
                .padding(.horizontal, 28)
                .padding(.vertical, 40)
                .frame(maxWidth: .infinity)
            }
        }
    }

    // MARK: - iOS 单列聚焦布局（对齐 Stitch OnboardingMobile.html）

    private var mobileLayout: some View {
        ScrollView {
            VStack(spacing: 22) {
                HStack(spacing: 10) {
                    brandMark(size: 40)
                    Spacer()
                    CircleIconButton(
                        systemImage: scheme == .dark ? "sun.max.fill" : "moon.fill",
                        label: scheme == .dark ? "切换浅色模式" : "切换深色模式"
                    ) {
                        store.toggleColorScheme(current: scheme)
                    }
                    LocalStatusPill("无需注册账号")
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("创建你的本机加密身份")
                        .font(.title.weight(.bold))
                        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    Text("轻聊不设云端账号体系。文本、语音、图片、视频及 PDF / Office / Markdown 文件仅经服务端瞬时中转（最长 48 小时），签收后全部加密保存在你的本机。")
                        .font(.subheadline)
                        .lineSpacing(3)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 16) {
                    nicknameField
                    advancedRelayDisclosure
                    privacyNotice
                }
                .padding(18)
                .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
                .overlay(
                    RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius)
                        .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                )

                actionButtons
                    .padding(.top, 4)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 20)
            .frame(maxWidth: 520)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .keyboardDismissToolbar()
    }

    // MARK: - 共享表单模块

    private func brandMark(size: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(EasyChatTheme.brandTerracotta(scheme))
            Image(systemName: "bolt.shield.fill")
                .font(.system(size: size * 0.5, weight: .bold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var nicknameField: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("本机显示昵称")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
            TextField("例如：林夏 / Mac 工作台", text: $displayName)
                .textFieldStyle(.plain)
                .font(.body)
                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(EasyChatTheme.surfaceLow(scheme), in: Capsule())
                .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
                .onSubmit {
                    if canCreate {
                        Task { await submitCreate() }
                    }
                }
        }
    }

    private var advancedRelayDisclosure: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                let toggle = { showAdvancedRelay.toggle() }
                if reduceMotion { toggle() } else { withAnimation(.easeOut(duration: 0.18), toggle) }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption.weight(.semibold))
                    Text("自定义中转节点与 TLS 证书固定")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Text(showAdvancedRelay ? "收起" : "可选配置")
                        .font(.caption2)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    Image(systemName: showAdvancedRelay ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(EasyChatTheme.primary(scheme))
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("自定义中转节点与 TLS 证书固定")
            .accessibilityValue(showAdvancedRelay ? "已展开" : "已收起")

            if showAdvancedRelay {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("中转服务地址")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        TextField("https://relay.example.com", text: $serverURL)
                            .textFieldStyle(.plain)
                            .font(.system(.subheadline, design: .monospaced))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 12))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                            )
                        if shouldWarnPlaintextHTTP {
                            Text("远程中转节点需使用 https://，无域名自签名节点请同时填写下方 SHA-256 指纹")
                                .font(.caption2)
                                .foregroundStyle(EasyChatTheme.danger(scheme))
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("TLS 证书固定 SHA-256 指纹（自签名 HTTPS 必填）")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        TextField("64 位十六进制指纹（公共域名 CA 时留空）", text: $pinnedCertSHA256)
                            .textFieldStyle(.plain)
                            .font(.system(.caption, design: .monospaced))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 12))
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                            )
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    private var privacyNotice: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill")
                .font(.caption)
                .foregroundStyle(EasyChatTheme.sage(scheme))
                .padding(.top, 2)
            Text("iPhone 与 Mac 各自独立身份。云端不留存任何历史数据，卸载应用或清空本机后无法从服务器找回。")
                .font(.caption)
                .lineSpacing(2)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 12))
    }

    private var actionButtons: some View {
        VStack(spacing: 10) {
            Button {
                Task { await submitCreate() }
            } label: {
                HStack(spacing: 8) {
                    if isWorking {
                        ProgressView()
                            .controlSize(.small)
                            .tint(EasyChatTheme.onPrimaryContainer(scheme))
                    } else {
                        Image(systemName: "lock.shield.fill")
                    }
                    Text(isWorking ? "正在生成本机密钥…" : "生成本机身份并开始使用")
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .foregroundStyle(canCreate ? EasyChatTheme.onPrimaryContainer(scheme) : EasyChatTheme.textSecondary(scheme))
                .background(
                    canCreate ? EasyChatTheme.primaryContainer(scheme) : EasyChatTheme.surfaceHigh(scheme),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .disabled(!canCreate)

            Button {
                showBackupImporter = true
            } label: {
                Label("从已有本地备份 (.ecbk) 恢复", systemImage: "shippingbox")
                    .font(.subheadline.weight(.medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    .background(EasyChatTheme.surface(scheme), in: Capsule())
                    .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .disabled(isWorking || isRestoring)
        }
    }

    private var restorePassphraseSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                LocalStatusPill("端到端加密备份恢复 · 不经云端")

                if let url = pendingBackupURL {
                    HStack(spacing: 10) {
                        Image(systemName: "doc.zipper")
                            .font(.title3)
                            .foregroundStyle(EasyChatTheme.primary(scheme))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(url.lastPathComponent)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("输入导出该备份时设置的加密口令")
                                .font(.caption)
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 12))
                }

                SecureField("输入备份加密口令", text: $restorePassphrase)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(EasyChatTheme.surfaceLow(scheme), in: Capsule())
                    .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))

                if let restoreError {
                    Text(verbatim: restoreError)
                        .font(.caption)
                        .foregroundStyle(EasyChatTheme.danger(scheme))
                }

                Button {
                    guard let url = pendingBackupURL, !restorePassphrase.isEmpty, !isRestoring else { return }
                    Task { await performDirectRestore(url: url) }
                } label: {
                    HStack(spacing: 8) {
                        if isRestoring {
                            ProgressView()
                                .controlSize(.small)
                                .tint(EasyChatTheme.onPrimaryContainer(scheme))
                        }
                        Text(isRestoring ? "正在解密并恢复本机库…" : "解密并恢复全部聊天记录")
                            .font(.subheadline.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .foregroundStyle(restorePassphrase.isEmpty ? EasyChatTheme.textSecondary(scheme) : EasyChatTheme.onPrimaryContainer(scheme))
                    .background(
                        restorePassphrase.isEmpty ? EasyChatTheme.surfaceHigh(scheme) : EasyChatTheme.primaryContainer(scheme),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .disabled(restorePassphrase.isEmpty || isRestoring)

                Spacer()
            }
            .padding(20)
            .background(EasyChatTheme.background(scheme))
            .navigationTitle("从加密备份恢复")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showRestoreSheet = false }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 320)
        #endif
    }

    private func submitCreate() async {
        isWorking = true
        defer { isWorking = false }
        let targetURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !targetURL.isEmpty {
            store.serverURLInput = targetURL
        }
        store.pinnedCertSHA256Input = pinnedCertSHA256.trimmingCharacters(in: .whitespacesAndNewlines)
        await store.createLocalIdentity(displayName: displayName)
    }

    private func performDirectRestore(url: URL) async {
        isRestoring = true
        restoreError = nil
        defer { isRestoring = false }
        let secured = url.startAccessingSecurityScopedResource()
        defer { if secured { url.stopAccessingSecurityScopedResource() } }
        do {
            let targetURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !targetURL.isEmpty {
                store.serverURLInput = targetURL
            }
            store.pinnedCertSHA256Input = pinnedCertSHA256.trimmingCharacters(in: .whitespacesAndNewlines)
            let data = try Data(contentsOf: url)
            try await store.importEncryptedBackup(data: data, passphrase: restorePassphrase)
            showRestoreSheet = false
        } catch VaultError.operationsInProgress {
            restoreError = L("正在同步消息或传输附件，请稍后重试。", locale: locale)
        } catch {
            restoreError = LF("恢复失败：请确认口令正确且 .ecbk 文件完整（%@）", locale: locale, error.localizedDescription)
        }
    }

    private var shouldWarnPlaintextHTTP: Bool {
        let trimmed = serverURL.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.hasPrefix("http://") else { return false }
        return !trimmed.hasPrefix("http://127.0.0.1") && !trimmed.hasPrefix("http://localhost")
    }
}
