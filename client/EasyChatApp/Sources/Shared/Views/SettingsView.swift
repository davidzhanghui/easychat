import EasyChatDomain
import SwiftUI

#if os(macOS)
import AppKit
import EasyChatStorage
#endif

extension AppStore.SettingsPane {
    var title: LocalizedStringKey {
        switch self {
        case .pairing: return "我的连接码与指纹"
        case .relay: return "中转节点"
        case .storage: return "存储与缓存"
        case .backup: return "导出与换机迁移"
        case .appearance: return "外观"
        case .language: return "语言"
        case .about: return "关于轻聊"
        }
    }

    var systemImage: String {
        switch self {
        case .pairing: return "qrcode"
        case .relay: return "arrow.left.arrow.right"
        case .storage: return "internaldrive"
        case .backup: return "arrow.triangle.2.circlepath"
        case .appearance: return "circle.lefthalf.filled"
        case .language: return "globe"
        case .about: return "info.circle"
        }
    }

    var tint: Color {
        switch self {
        case .pairing: return Color(red: 0.20, green: 0.62, blue: 0.38)
        case .relay: return Color(red: 0.18, green: 0.48, blue: 0.85)
        case .storage: return Color(red: 0.93, green: 0.55, blue: 0.15)
        case .backup: return Color(red: 0.36, green: 0.42, blue: 0.85)
        case .appearance: return Color(red: 0.35, green: 0.35, blue: 0.40)
        case .language: return Color(red: 0.12, green: 0.62, blue: 0.70)
        case .about: return Color(red: 0.55, green: 0.55, blue: 0.58)
        }
    }

    static let groups: [[AppStore.SettingsPane]] = [
        [.pairing],
        [.relay, .storage, .backup],
        [.appearance, .language],
        [.about],
    ]
}

extension AppearancePreference {
    var title: LocalizedStringKey {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

extension LanguagePreference {
    var title: LocalizedStringKey {
        switch self {
        case .system: return "跟随系统"
        case .simplifiedChinese: return "简体中文"
        case .english: return "English"
        }
    }

    var subtitle: LocalizedStringKey {
        switch self {
        case .system: return "自动匹配系统语言"
        case .simplifiedChinese: return "Simplified Chinese"
        case .english: return "英文"
        }
    }
}

/// 「设置」Tab 根列表：iOS 推入子页面；macOS 作为中栏分类列表（使用主题色柔和选中态，避免系统亮蓝底色压低文字对比度）。
public struct SettingsRootView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: AppStore

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            Text("设置")
                .font(.headline)
                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16)
                .padding(.top, 18)
                .padding(.bottom, 10)

            ScrollView {
                VStack(spacing: 12) {
                    Button {
                        store.selectedSettingsPane = .pairing
                    } label: {
                        profileHeader
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    ForEach(Array(AppStore.SettingsPane.groups.enumerated()), id: \.offset) { idx, group in
                        if idx > 0 {
                            Divider()
                                .overlay(EasyChatTheme.outline(scheme).opacity(0.6))
                                .padding(.horizontal, 12)
                        }
                        VStack(spacing: 2) {
                            ForEach(group) { pane in
                                macSidebarItem(pane)
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 16)
            }
        }
        .background(EasyChatTheme.surfaceLow(scheme))
        #else
        List {
            Section {
                NavigationLink(value: AppStore.SettingsPane.pairing) { profileHeader }
            }
            ForEach(Array(AppStore.SettingsPane.groups.enumerated()), id: \.offset) { _, group in
                Section {
                    ForEach(group) { pane in
                        NavigationLink(value: pane) { paneRow(pane) }
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        #endif
    }

    #if os(macOS)
    private func macSidebarItem(_ pane: AppStore.SettingsPane) -> some View {
        let isSelected = (store.selectedSettingsPane ?? .pairing) == pane
        return Button {
            store.selectedSettingsPane = pane
        } label: {
            HStack(spacing: 10) {
                Image(systemName: pane.systemImage)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(pane.tint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                Text(pane.title)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    .lineLimit(1)
                Spacer(minLength: 6)
                summary(for: pane)
                    .font(.caption)
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                isSelected ? EasyChatTheme.surfaceHigh(scheme) : Color.clear,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
    #endif

    private var profileHeader: some View {
        HStack(spacing: 14) {
            AvatarBadge(name: store.identitySecrets?.identity.displayName ?? "", size: 54)
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: store.identitySecrets?.identity.displayName ?? "")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    .lineLimit(1)
                Text("轻聊 ID：\(String((store.identitySecrets?.identity.mailboxID ?? "").prefix(12)))")
                    .font(.caption.monospaced())
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    .lineLimit(1)
            }
            Spacer()
            Image(systemName: "qrcode")
                .font(.title3)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
        }
        .padding(.vertical, 8)
    }

    private func paneRow(_ pane: AppStore.SettingsPane) -> some View {
        HStack(spacing: 12) {
            Image(systemName: pane.systemImage)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .background(pane.tint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            Text(pane.title)
                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
            Spacer(minLength: 6)
            summary(for: pane)
                .font(.caption)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                .lineLimit(1)
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func summary(for pane: AppStore.SettingsPane) -> some View {
        switch pane {
        case .relay:
            if store.nodeStatus.isReachable {
                Text("在线 \(store.nodeStatus.latencyMs ?? 1) ms")
            } else {
                Text("未连接")
            }
        case .storage:
            Text(verbatim: formatByteSize(store.vaultStats.totalBytes))
        case .appearance:
            Text(store.appearance.title)
        case .language:
            Text(store.language.title)
        case .about:
            Text(verbatim: appVersionString)
        case .pairing, .backup:
            EmptyView()
        }
    }
}

var appVersionString: String {
    let info = Bundle.main.infoDictionary
    let version = info?["CFBundleShortVersionString"] as? String ?? "0.0"
    let build = info?["CFBundleVersion"] as? String ?? "0"
    return "\(version) (\(build))"
}

/// 设置详情页。
public struct SettingsPaneView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: AppStore
    let pane: AppStore.SettingsPane

    public init(store: AppStore, pane: AppStore.SettingsPane) {
        self.store = store
        self.pane = pane
    }

    public var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            HStack {
                Text(pane.title)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 12)
            Divider().overlay(EasyChatTheme.outline(scheme))
            content
        }
        .background(EasyChatTheme.background(scheme))
        #else
        content
            .navigationTitle(pane.title)
            .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    @ViewBuilder
    private var content: some View {
        switch pane {
        case .pairing:
            ScrollView {
                VStack(spacing: 16) {
                    MyPairingCodeCard(store: store)
                    SafetyFingerprintCard.local(store)
                }
                .padding(20)
                .frame(maxWidth: EasyChatTheme.settingsContentMaxWidth)
                .frame(maxWidth: .infinity)
            }
            .background(EasyChatTheme.background(scheme))
            .task {
                if store.lastPairCode == nil || store.lastPairCodeIsOfflinePreview {
                    await store.ensureRelayConnected()
                    await store.generatePairingCode()
                }
            }
        case .relay:
            StorageSettingsView(store: store, section: .relay)
        case .storage:
            StorageSettingsView(store: store, section: .storage)
        case .backup:
            BackupMigrationView(store: store)
        case .appearance:
            #if os(macOS)
            macAppearanceContent
            #else
            ChoiceList(
                options: AppearancePreference.allCases,
                selection: $store.appearance,
                title: \.title,
                footnote: "「跟随系统」会随 iOS / macOS 的深浅色设置自动切换。"
            )
            #endif
        case .language:
            #if os(macOS)
            macLanguageContent
            #else
            ChoiceList(
                options: LanguagePreference.allCases,
                selection: $store.language,
                title: \.title,
                footnote: "界面语言立即切换；系统弹窗与权限说明会在下次启动轻聊后生效。"
            )
            #endif
        case .about:
            #if os(macOS)
            macAboutContent
            #else
            aboutContent
            #endif
        }
    }

    #if os(macOS)
    // MARK: - macOS 外观设置（三列可视化主题缩略图卡片）

    private var macAppearanceContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("外观模式")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        Text("「跟随系统」会随 iOS / macOS 的深浅色设置自动切换。")
                            .font(.caption)
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    }

                    HStack(spacing: 14) {
                        ForEach(AppearancePreference.allCases) { option in
                            appearanceOptionCard(option)
                        }
                    }
                }
                .padding(20)
                .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius, style: .continuous)
                        .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                )
            }
            .padding(20)
            .frame(maxWidth: EasyChatTheme.settingsContentMaxWidth)
            .frame(maxWidth: .infinity)
        }
        .background(EasyChatTheme.background(scheme))
    }

    private func appearanceOptionCard(_ option: AppearancePreference) -> some View {
        let isSelected = (store.appearance == option)
        return Button {
            store.appearance = option
        } label: {
            VStack(spacing: 10) {
                themePreviewThumbnail(option)
                    .frame(height: 92)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(
                                isSelected ? EasyChatTheme.primary(scheme) : EasyChatTheme.outline(scheme),
                                lineWidth: isSelected ? 2 : 1
                            )
                    )

                HStack(spacing: 6) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.subheadline)
                        .foregroundStyle(isSelected ? EasyChatTheme.primary(scheme) : EasyChatTheme.textSecondary(scheme).opacity(0.6))
                    Text(option.title)
                        .font(.subheadline.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(10)
            .background(
                isSelected ? EasyChatTheme.surfaceLow(scheme) : Color.clear,
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private func themePreviewThumbnail(_ option: AppearancePreference) -> some View {
        switch option {
        case .light:
            miniWindowPreview(isDark: false)
        case .dark:
            miniWindowPreview(isDark: true)
        case .system:
            HStack(spacing: 0) {
                miniWindowPreview(isDark: false)
                    .frame(maxWidth: .infinity)
                    .clipped()
                miniWindowPreview(isDark: true)
                    .frame(maxWidth: .infinity)
                    .clipped()
            }
            .overlay(alignment: .center) {
                Rectangle()
                    .fill(EasyChatTheme.outline(scheme))
                    .frame(width: 1)
            }
        }
    }

    private func miniWindowPreview(isDark: Bool) -> some View {
        let bg = isDark ? Color(hex: 0x131411) : Color(hex: 0xFCF9F4)
        let sidebar = isDark ? Color(hex: 0x1C1C19) : Color(hex: 0xF0EDE9)
        let incomingBubble = isDark ? Color(hex: 0x2A2A27) : Color(hex: 0xEBE8E3)
        let outgoingBubble = isDark ? Color(hex: 0xFFB59D) : Color(hex: 0xA83300)
        let line = isDark ? Color(hex: 0x3A3936) : Color(hex: 0xDDD6CE)

        return HStack(spacing: 0) {
            VStack(spacing: 6) {
                Circle().fill(Color(hex: 0xC2410C).opacity(0.85)).frame(width: 8, height: 8)
                RoundedRectangle(cornerRadius: 2).fill(line).frame(width: 14, height: 3)
                RoundedRectangle(cornerRadius: 2).fill(line).frame(width: 14, height: 3)
                Spacer()
            }
            .padding(.top, 10)
            .frame(width: 28)
            .frame(maxHeight: .infinity)
            .background(sidebar)

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 3) {
                    Circle().fill(Color(hex: 0xFF5F57)).frame(width: 4, height: 4)
                    Circle().fill(Color(hex: 0xFEBC2E)).frame(width: 4, height: 4)
                    Circle().fill(Color(hex: 0x28C840)).frame(width: 4, height: 4)
                    Spacer()
                }
                RoundedRectangle(cornerRadius: 4)
                    .fill(incomingBubble)
                    .frame(maxWidth: 46, minHeight: 12, maxHeight: 12)
                HStack {
                    Spacer(minLength: 8)
                    RoundedRectangle(cornerRadius: 4)
                        .fill(outgoingBubble)
                        .frame(maxWidth: 42, minHeight: 12, maxHeight: 12)
                }
                RoundedRectangle(cornerRadius: 4)
                    .fill(incomingBubble)
                    .frame(maxWidth: 34, minHeight: 12, maxHeight: 12)
                Spacer()
            }
            .padding(8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(bg)
        }
    }

    // MARK: - macOS 语言设置（精致单选卡片）

    private var macLanguageContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(spacing: 0) {
                    let options = LanguagePreference.allCases
                    ForEach(Array(options.enumerated()), id: \.element.id) { idx, option in
                        let isSelected = (store.language == option)
                        Button {
                            store.language = option
                        } label: {
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(option.title)
                                        .font(.body.weight(isSelected ? .semibold : .regular))
                                        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                                    Text(option.subtitle)
                                        .font(.caption)
                                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                                }
                                Spacer()
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .font(.title3)
                                    .foregroundStyle(isSelected ? EasyChatTheme.primary(scheme) : EasyChatTheme.textSecondary(scheme).opacity(0.45))
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 13)
                            .background(isSelected ? EasyChatTheme.surfaceLow(scheme) : Color.clear)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])

                        if idx < options.count - 1 {
                            Divider()
                                .overlay(EasyChatTheme.outline(scheme).opacity(0.75))
                                .padding(.horizontal, 16)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius, style: .continuous))
                .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius, style: .continuous)
                        .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                )

                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle")
                        .font(.caption)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        .padding(.top, 1)
                    Text("界面语言立即切换；系统弹窗与权限说明会在下次启动轻聊后生效。")
                        .font(.caption)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                }
                .padding(.horizontal, 6)
            }
            .padding(20)
            .frame(maxWidth: EasyChatTheme.settingsContentMaxWidth)
            .frame(maxWidth: .infinity)
        }
        .background(EasyChatTheme.background(scheme))
    }

    // MARK: - macOS 关于轻聊（品牌 Hero + 规格与数据卡片 + 隐私承诺）

    private var macAboutContent: some View {
        ScrollView {
            VStack(spacing: 16) {
                // Hero 卡片
                VStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(EasyChatTheme.brandTerracotta(scheme))
                            .frame(width: 56, height: 56)
                        Image(systemName: "bolt.shield.fill")
                            .font(.system(size: 28, weight: .semibold))
                            .foregroundStyle(.white)
                    }

                    VStack(spacing: 6) {
                        Text("轻聊 EasyChat")
                            .font(.title2.weight(.bold))
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        HStack(spacing: 8) {
                            Text(verbatim: "v\(appVersionString)")
                                .font(.caption.weight(.semibold).monospacedDigit())
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 3)
                                .background(EasyChatTheme.surface(scheme), in: Capsule())
                            LocalStatusPill("云端 0 KB · 签收即销毁", compact: true)
                        }
                    }

                    Text("端到端加密 · 服务端零长期留存")
                        .font(.subheadline)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 26)
                .padding(.horizontal, 20)
                .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius, style: .continuous)
                        .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                )

                // 规格与本机数据卡片
                VStack(spacing: 0) {
                    macInfoRow(
                        icon: "lock.shield",
                        title: "加密协议",
                        value: Text(verbatim: "Signal Protocol · libsignal \(EasyChatLimits.libsignalVersion)")
                    )
                    macRowDivider
                    macInfoRow(
                        icon: "flame",
                        title: "服务端留存",
                        value: Text("签收即销毁 · 离线最长 48 小时")
                    )
                    macRowDivider
                    macInfoRow(
                        icon: "doc.badge.arrow.up",
                        title: "附件上限",
                        value: Text("视频 200 MB · 其他文件 50 MB")
                    )
                    macRowDivider
                    macInfoRow(
                        icon: "folder",
                        title: "本机数据",
                        value: Text(verbatim: store.vaultStats.vaultPathDisplay)
                    ) {
                        Button {
                            let path = EncryptedVaultStore.defaultVaultURL().path
                            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
                        } label: {
                            Image(systemName: "arrow.up.forward.app")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(EasyChatTheme.primary(scheme))
                                .frame(width: 26, height: 26)
                                .background(EasyChatTheme.surface(scheme), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .help("在 Finder 显示")
                        .accessibilityLabel("在 Finder 显示")
                    }
                }
                .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius, style: .continuous)
                        .stroke(EasyChatTheme.outline(scheme), lineWidth: 1)
                )

                // 隐私承诺提示条
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "checkmark.shield.fill")
                        .font(.subheadline)
                        .foregroundStyle(EasyChatTheme.sage(scheme))
                        .padding(.top, 1)
                    Text("服务端不储存用户档案、好友列表、明文消息或历史记录；聊天记录只保存在本机加密库中。")
                        .font(.caption)
                        .lineSpacing(3)
                        .foregroundStyle(EasyChatTheme.onSageContainer(scheme))
                    Spacer(minLength: 0)
                }
                .padding(14)
                .background(
                    EasyChatTheme.sageContainer(scheme).opacity(scheme == .dark ? 0.35 : 0.45),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
            }
            .padding(20)
            .frame(maxWidth: EasyChatTheme.settingsContentMaxWidth)
            .frame(maxWidth: .infinity)
        }
        .background(EasyChatTheme.background(scheme))
    }

    private var macRowDivider: some View {
        Divider()
            .overlay(EasyChatTheme.outline(scheme).opacity(0.7))
            .padding(.horizontal, 16)
    }

    private func macInfoRow<Trailing: View>(
        icon: String,
        title: LocalizedStringKey,
        value: Text,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.subheadline)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                .frame(width: 20)
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
            Spacer(minLength: 12)
            value
                .font(.caption)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                .multilineTextAlignment(.trailing)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            trailing()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }
    #endif

    private var aboutContent: some View {
        List {
            Section {
                VStack(spacing: 8) {
                    Image(systemName: "bolt.shield.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(EasyChatTheme.brandTerracotta(scheme))
                    Text("轻聊 EasyChat")
                        .font(.title3.weight(.semibold))
                    Text(verbatim: appVersionString)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            Section {
                infoRow("加密协议", value: Text(verbatim: "Signal Protocol · libsignal \(EasyChatLimits.libsignalVersion)"))
                infoRow("服务端留存", value: Text("签收即销毁 · 离线最长 48 小时"))
                infoRow("附件上限", value: Text("视频 200 MB · 其他文件 50 MB"))
                infoRow("本机数据", value: Text(verbatim: store.vaultStats.vaultPathDisplay))
            } footer: {
                Text("服务端不储存用户档案、好友列表、明文消息或历史记录；聊天记录只保存在本机加密库中。")
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
    }

    private func infoRow(_ title: LocalizedStringKey, value: Text) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
            Spacer(minLength: 12)
            value
                .font(.callout)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
    }
}

/// 单选列表（iOS 外观 / 语言）。
private struct ChoiceList<Option: Hashable & Identifiable>: View {
    @Environment(\.colorScheme) private var scheme
    let options: [Option]
    @Binding var selection: Option
    let title: KeyPath<Option, LocalizedStringKey>
    let footnote: LocalizedStringKey

    var body: some View {
        List {
            Section {
                ForEach(options) { option in
                    Button {
                        selection = option
                    } label: {
                        HStack {
                            Text(option[keyPath: title])
                                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                            Spacer()
                            if option == selection {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(EasyChatTheme.primary(scheme))
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(option == selection ? .isSelected : [])
                }
            } footer: {
                Text(footnote)
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
    }
}
