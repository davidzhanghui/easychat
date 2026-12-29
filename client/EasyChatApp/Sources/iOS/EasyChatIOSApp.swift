import EasyChatDomain
import SwiftUI
import UIKit

@main
struct EasyChatIOSApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store = AppStore()

    var body: some Scene {
        WindowGroup {
            RootIOSView(store: store)
                .preferredColorScheme(store.preferredColorScheme)
                .environment(\.locale, store.locale)
                .task {
                    await store.bootstrap()
                }
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active, store.isReady, store.identitySecrets != nil {
                Task { await store.ensureRelayConnected() }
            }
        }
    }
}

private struct RootIOSView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: AppStore

    var body: some View {
        ZStack {
            Group {
                if !store.isReady {
                    ProgressView("正在解锁本机加密库…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(EasyChatTheme.background(scheme))
                } else if store.identitySecrets == nil {
                    OnboardingView(store: store)
                } else {
                    mainTabs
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
                case .previewFile(let msg):
                    FilePreviewView(store: store, message: msg)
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
    }

    private var mainTabs: some View {
        TabView(selection: $store.selectedTab) {
            chatsTab
                .tabItem { Label("聊天", systemImage: "bubble.left.and.bubble.right.fill") }
                .badge(store.totalUnreadCount)
                .tag(AppStore.MainTab.chats)

            contactsTab
                .tabItem { Label("通讯录", systemImage: "person.2.fill") }
                .tag(AppStore.MainTab.contacts)

            settingsTab
                .tabItem { Label("设置", systemImage: "gearshape.fill") }
                .tag(AppStore.MainTab.settings)
        }
        .tint(EasyChatTheme.brandTerracotta(scheme))
    }

    // MARK: - 聊天 Tab

    private var chatsTab: some View {
        NavigationStack(path: $store.chatPath) {
            ConversationListView(store: store) { contact in
                Task { await store.openChat(with: contact.mailboxID) }
            }
            .navigationTitle(chatsTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { addContactToolbarItem(systemImage: "plus.circle") }
            .navigationDestination(for: AppStore.ChatRoute.self) { route in
                switch route {
                case .conversation(let mailboxID):
                    if let contact = store.contact(for: mailboxID) {
                        ChatRoomView(
                            store: store,
                            contact: contact,
                            showBackButton: true,
                            onBack: { if !store.chatPath.isEmpty { store.chatPath.removeLast() } },
                            onShowInfo: { store.chatPath.append(.info(mailboxID)) }
                        )
                        .toolbar(.hidden, for: .navigationBar)
                        .toolbar(.hidden, for: .tabBar)
                        .background(EnableInteractivePopGesture())
                    }
                case .info(let mailboxID):
                    if let contact = store.contact(for: mailboxID) {
                        ContactDetailView(store: store, contact: contact, context: .chatInfo)
                            .toolbar(.hidden, for: .tabBar)
                    }
                }
            }
        }
        .onChange(of: store.chatPath) { _, path in
            // 退出聊天页后不再视为「正在查看」，新消息重新计入未读
            if !path.contains(where: { if case .conversation = $0 { return true } else { return false } }) {
                store.selectedConversationID = nil
            }
        }
    }

    private var chatsTitle: Text {
        let unread = store.totalUnreadCount
        return unread > 0 ? Text("轻聊(\(unread))") : Text("轻聊")
    }

    // MARK: - 通讯录 Tab

    private var contactsTab: some View {
        NavigationStack(path: $store.contactsPath) {
            ContactsListView(store: store) { contact in
                store.contactsPath.append(contact.mailboxID)
            }
            .navigationTitle("通讯录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { addContactToolbarItem(systemImage: "person.badge.plus") }
            .navigationDestination(for: String.self) { mailboxID in
                if let contact = store.contact(for: mailboxID) {
                    ContactDetailView(store: store, contact: contact, context: .contacts)
                }
            }
        }
    }

    // MARK: - 设置 Tab

    private var settingsTab: some View {
        NavigationStack(path: $store.settingsPath) {
            SettingsRootView(store: store)
                .navigationTitle("设置")
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestination(for: AppStore.SettingsPane.self) { pane in
                    SettingsPaneView(store: store, pane: pane)
                }
        }
    }

    private func addContactToolbarItem(systemImage: String) -> some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button {
                store.activeSheet = .addContact
            } label: {
                Image(systemName: systemImage)
                    .font(.body.weight(.medium))
            }
            .accessibilityLabel(Text("添加联系人"))
        }
    }
}

/// 在隐藏系统导航栏、使用自定义单行顶栏的同时，保留 iOS 原生左边缘右滑返回手势。
private struct EnableInteractivePopGesture: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> PopGestureHostController {
        PopGestureHostController()
    }

    func updateUIViewController(_ uiViewController: PopGestureHostController, context: Context) {}

    final class PopGestureHostController: UIViewController {
        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            navigationController?.interactivePopGestureRecognizer?.isEnabled = true
            navigationController?.interactivePopGestureRecognizer?.delegate = nil
        }
    }
}
