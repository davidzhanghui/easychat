import EasyChatDomain
import SwiftUI

@main
struct EasyChatMacApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store = AppStore()
    @State private var showRightInspector = true

    var body: some Scene {
        WindowGroup("EasyChat 轻聊") {
            RootMacView(store: store, showRightInspector: $showRightInspector)
                .frame(minWidth: 820, minHeight: 600)
                .preferredColorScheme(store.preferredColorScheme)
                .task {
                    await store.bootstrap()
                }
        }
        .defaultSize(width: 1280, height: 840)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("添加联系人…") {
                    guard store.identitySecrets != nil else { return }
                    store.activeSheet = .addContact
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("记录导出与换机迁移…") {
                    guard store.identitySecrets != nil else { return }
                    store.activeSheet = .backupMigration
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .appSettings) {
                Button("本机存储与中转设置…") {
                    guard store.identitySecrets != nil else { return }
                    store.activeSheet = .storageSettings
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .sidebar) {
                Button("搜索本地会话") {
                    guard store.identitySecrets != nil else { return }
                    store.searchFocusTrigger += 1
                }
                .keyboardShortcut("f", modifiers: .command)

                Button(showRightInspector ? "隐藏本机存储面板" : "显示本机存储面板") {
                    withAnimation(.easeOut(duration: 0.18)) {
                        showRightInspector.toggle()
                    }
                }
                .keyboardShortcut("\\", modifiers: .command)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active, store.isReady, store.identitySecrets != nil {
                Task { await store.ensureRelayConnected() }
            }
        }
    }
}

/// Stitch macOS 桌面端三栏工作台：左会话列表 | 中间对话区 | 右侧可折叠本机存储与批量清理面板。
private struct RootMacView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    @Binding var showRightInspector: Bool

    var body: some View {
        ZStack {
            Group {
                if !store.isReady {
                    ProgressView("正在解锁 Mac 本机加密库…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(EasyChatTheme.background(scheme))
                } else if store.identitySecrets == nil {
                    OnboardingView(store: store)
                } else {
                    GeometryReader { proxy in
                        let canFitInspector = proxy.size.width >= 1060
                        HStack(spacing: 0) {
                            // 左栏：本地会话列表
                            ChatListView(store: store, isDesktopSidebar: true) { contact in
                                Task { await store.selectConversation(contact.mailboxID) }
                            }
                            .frame(width: proxy.size.width < 940 ? 256 : 284)

                            Divider().overlay(EasyChatTheme.outline(scheme))

                            // 中栏：聊天对话区
                            Group {
                                if let contact = store.selectedContact() {
                                    ChatRoomView(store: store, contact: contact, isDesktop: true)
                                } else {
                                    emptyDesktopDetailView
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                            // 右栏：可折叠本机存储与中转设置面板（窄窗自动收起，点击顶栏按钮仍可弹窗查看）
                            if showRightInspector && canFitInspector {
                                Divider().overlay(EasyChatTheme.outline(scheme))
                                StorageSettingsView(store: store, embedded: true)
                                    .frame(width: 316)
                            }
                        }
                    }
                }
            }

            StatusToastOverlay(message: $store.statusBanner)
        }
        .toolbar {
            if store.identitySecrets != nil {
                ToolbarItem(placement: .automatic) {
                    Button {
                        store.activeSheet = .storageSettings
                    } label: {
                        LocalStatusPill(
                            store.nodeStatus.isReachable
                                ? "中转在线 \(store.nodeStatus.latencyMs ?? 1) ms · 服务端留存 0 B"
                                : "离线模式 · 服务端留存 0 B",
                            icon: store.nodeStatus.isReachable ? "checkmark.shield.fill" : "wifi.slash",
                            compact: true
                        )
                    }
                    .buttonStyle(.plain)
                    .help("打开本机存储与中转节点设置 (⌘,)")
                    .accessibilityLabel("中转节点与本机存储设置")
                }

                ToolbarItemGroup(placement: .automatic) {
                    Button {
                        store.toggleColorScheme(current: scheme)
                    } label: {
                        Image(systemName: scheme == .dark ? "sun.max.fill" : "moon.fill")
                    }
                    .help(scheme == .dark ? "切换浅色模式" : "切换深色模式")
                    .accessibilityLabel(scheme == .dark ? "切换浅色模式" : "切换深色模式")

                    Button {
                        if reduceMotion {
                            showRightInspector.toggle()
                        } else {
                            withAnimation(.easeOut(duration: 0.18)) {
                                showRightInspector.toggle()
                            }
                        }
                    } label: {
                        Image(systemName: "sidebar.right")
                    }
                    .help("展开或收起右侧本机存储面板 (⌘\\)")
                    .accessibilityLabel("展开或收起右侧本机存储面板")
                }
            }
        }
        .sheet(item: $store.activeSheet) { modal in
            switch modal {
            case .addContact:
                AddContactView(store: store)
            case .storageSettings:
                StorageSettingsView(store: store)
            case .backupMigration:
                BackupMigrationView(store: store)
            case .previewImage(let msg):
                MediaPreviewView(store: store, message: msg)
            case .previewFile(let msg):
                FilePreviewView(store: store, message: msg)
            }
        }
        .alert("提示", isPresented: Binding(
            get: { store.errorBanner != nil },
            set: { if !$0 { store.errorBanner = nil } }
        )) {
            Button("确定", role: .cancel) { store.errorBanner = nil }
        } message: {
            Text(store.errorBanner ?? "")
        }
    }

    private var emptyDesktopDetailView: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(EasyChatTheme.brandTerracotta(scheme).opacity(0.14))
                    .frame(width: 64, height: 64)
                Image(systemName: "bolt.shield.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(EasyChatTheme.brandTerracotta(scheme))
            }
            Text("轻聊 EasyChat · macOS 桌面端")
                .font(.title3.weight(.semibold))
                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
            LocalStatusPill("云端 0 B · 签收即销毁")
            Text("在左侧选择一个会话，或通过一次性连接码配对联系人。")
                .font(.subheadline)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))

            HStack(spacing: 10) {
                Button {
                    store.activeSheet = .addContact
                } label: {
                    Label("添加联系人", systemImage: "person.badge.plus")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                        .foregroundStyle(EasyChatTheme.onPrimaryContainer(scheme))
                        .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
                }
                .buttonStyle(.plain)

                if store.contacts.isEmpty {
                    Button {
                        Task { await store.seedLocalPreviewConversationsIfRequested() }
                    } label: {
                        Text("填充本地演示会话")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                            .background(EasyChatTheme.surface(scheme), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(EasyChatTheme.background(scheme))
    }
}
