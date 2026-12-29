import EasyChatDomain
import SwiftUI

@main
struct EasyChatMacApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store = AppStore()

    var body: some Scene {
        WindowGroup("EasyChat 轻聊") {
            RootMacView(store: store)
                .frame(minWidth: 900, minHeight: 600)
                .preferredColorScheme(store.preferredColorScheme)
                .environment(\.locale, store.locale)
                .task {
                    await store.bootstrap()
                }
        }
        .windowStyle(.hiddenTitleBar)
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
                    store.openSettings(.backup)
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .appSettings) {
                Button("设置…") {
                    guard store.identitySecrets != nil else { return }
                    store.selectedTab = .settings
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .sidebar) {
                Button("聊天") {
                    guard store.identitySecrets != nil else { return }
                    store.selectedTab = .chats
                }
                .keyboardShortcut("1", modifiers: .command)

                Button("通讯录") {
                    guard store.identitySecrets != nil else { return }
                    store.selectedTab = .contacts
                }
                .keyboardShortcut("2", modifiers: .command)

                Button("搜索") {
                    guard store.identitySecrets != nil else { return }
                    if store.selectedTab == .settings { store.selectedTab = .chats }
                    store.searchFocusTrigger += 1
                }
                .keyboardShortcut("f", modifiers: .command)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active, store.isReady, store.identitySecrets != nil {
                Task { await store.ensureRelayConnected() }
            }
        }
    }
}

/// 微信 Mac 式布局：最左图标导航栏 | 中栏列表（会话 / 通讯录 / 设置分类）| 右侧详情。
private struct RootMacView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: AppStore
    @State private var showChatInfo = false

    var body: some View {
        ZStack {
            Group {
                if !store.isReady {
                    ProgressView("正在解锁 Mac 本机加密库…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(EasyChatTheme.background(scheme))
                } else if store.identitySecrets == nil {
                    OnboardingView(store: store)
                        .padding(.top, 24)
                        .background(EasyChatTheme.background(scheme))
                } else {
                    workspace
                }
            }

            StatusToastOverlay(message: $store.statusBanner)
        }
        .sheet(item: $store.activeSheet) { modal in
            Group {
                switch modal {
                case .addContact:
                    AddContactView(store: store)
                case .previewImage(let msg):
                    MediaPreviewView(store: store, message: msg)
                        .dismissPreviewSheetOnOutsideClick { store.activeSheet = nil }
                case .previewFile(let msg):
                    FilePreviewView(store: store, message: msg)
                        .dismissPreviewSheetOnOutsideClick { store.activeSheet = nil }
                }
            }
            .environment(\.locale, store.locale)
            .preferredColorScheme(store.preferredColorScheme)
        }
        .alert("提示", isPresented: Binding(
            get: { store.errorBanner != nil },
            set: { if !$0 { store.errorBanner = nil } }
        )) {
            Button("确定", role: .cancel) { store.errorBanner = nil }
        } message: {
            Text(store.errorBanner ?? "")
        }
        .onChange(of: store.selectedConversationID) { _, _ in
            showChatInfo = false
        }
    }

    private var workspace: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                MacNavigationRail(store: store)

                Divider().overlay(EasyChatTheme.outline(scheme))

                middleColumn
                    .frame(width: proxy.size.width < 1040 ? 248 : 288)

                Divider().overlay(EasyChatTheme.outline(scheme))

                detailColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    @ViewBuilder
    private var middleColumn: some View {
        Group {
            switch store.selectedTab {
            case .chats:
                ConversationListView(store: store) { contact in
                    Task { await store.selectConversation(contact.mailboxID) }
                }
            case .contacts:
                ContactsListView(store: store) { contact in
                    store.selectedContactDetailID = contact.mailboxID
                }
            case .settings:
                SettingsRootView(store: store)
            }
        }
        .padding(.top, 24)
        .background(EasyChatTheme.surfaceLow(scheme))
    }

    @ViewBuilder
    private var detailColumn: some View {
        switch store.selectedTab {
        case .chats:
            if let contact = store.selectedContact() {
                HStack(spacing: 0) {
                    ChatRoomView(store: store, contact: contact, isDesktop: true, onShowInfo: {
                        withAnimation(.easeOut(duration: 0.18)) { showChatInfo.toggle() }
                    })
                    .padding(.top, 24)
                    .background(EasyChatTheme.surfaceLow(scheme))

                    if showChatInfo {
                        Divider().overlay(EasyChatTheme.outline(scheme))
                        ContactDetailView(store: store, contact: contact, context: .chatInfo)
                            .padding(.top, 24)
                            .frame(width: 320)
                            .transition(.move(edge: .trailing))
                    }
                }
            } else {
                DetailPlaceholderView(
                    systemImage: "bubble.left.and.bubble.right",
                    title: "轻聊 EasyChat",
                    subtitle: "选择一个聊天开始对话 · 消息签收后服务端即销毁"
                )
            }
        case .contacts:
            if let id = store.selectedContactDetailID, let contact = store.contact(for: id) {
                ContactDetailView(store: store, contact: contact, context: .contacts)
                    .padding(.top, 24)
                    .background(EasyChatTheme.background(scheme))
            } else {
                DetailPlaceholderView(
                    systemImage: "person.2",
                    title: "通讯录",
                    subtitle: "选择联系人查看资料与安全指纹"
                )
            }
        case .settings:
            SettingsPaneView(store: store, pane: store.selectedSettingsPane ?? .pairing)
                .padding(.top, 24)
                .background(EasyChatTheme.background(scheme))
        }
    }
}

/// 最左侧图标导航栏（头像 / 聊天 / 通讯录 / 设置）。
private struct MacNavigationRail: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: AppStore

    var body: some View {
        VStack(spacing: 6) {
            Button {
                store.openSettings(.pairing)
            } label: {
                AvatarBadge(name: store.identitySecrets?.identity.displayName ?? "", size: 38)
            }
            .buttonStyle(.plain)
            .help(Text("我的连接码"))
            .padding(.top, 44)
            .padding(.bottom, 14)

            railButton(.chats, icon: "bubble.left.and.bubble.right", label: "聊天", badge: store.totalUnreadCount)
            railButton(.contacts, icon: "person.2", label: "通讯录")

            Spacer()

            railButton(.settings, icon: "gearshape", label: "设置")
                .padding(.bottom, 16)
        }
        .frame(width: 76)
        .frame(maxHeight: .infinity)
        .background(EasyChatTheme.surfaceHigh(scheme))
    }

    private func railButton(_ tab: AppStore.MainTab, icon: String, label: LocalizedStringKey, badge: Int = 0) -> some View {
        let selected = store.selectedTab == tab
        return Button {
            store.selectedTab = tab
        } label: {
            Image(systemName: selected ? "\(icon).fill" : icon)
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(selected ? EasyChatTheme.brandTerracotta(scheme) : EasyChatTheme.textSecondary(scheme))
                .frame(width: 44, height: 44)
                .background(
                    selected ? EasyChatTheme.surfaceHighest(scheme) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )
                .overlay(alignment: .topTrailing) {
                    if badge > 0 {
                        UnreadBadge(count: badge)
                            .offset(x: 2, y: 2)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(Text(label))
        .accessibilityLabel(Text(label))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
