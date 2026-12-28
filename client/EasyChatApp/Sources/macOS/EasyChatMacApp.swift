import EasyChatDomain
import SwiftUI

@main
struct EasyChatMacApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store = AppStore()

    var body: some Scene {
        WindowGroup("EasyChat 轻聊") {
            RootMacView(store: store)
                .frame(minWidth: 1024, minHeight: 680)
                .preferredColorScheme(store.preferredColorScheme)
                .task {
                    await store.bootstrap()
                }
        }
        .defaultSize(width: 1280, height: 840)
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active, store.isReady, store.identitySecrets != nil {
                Task { await store.ensureRelayConnected() }
            }
        }
    }
}

/// Stitch macOS 桌面端三栏工作台：左会话列表 | 中间对话区 | 右侧本机存储与批量清理面板。
private struct RootMacView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: AppStore
    @State private var showRightInspector = true

    var body: some View {
        Group {
            if !store.isReady {
                ProgressView("正在解锁 Mac 本机加密库…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(EasyChatTheme.background(scheme))
            } else if store.identitySecrets == nil {
                OnboardingView(store: store)
            } else {
                HStack(spacing: 0) {
                    // 左栏：本地会话列表
                    ChatListView(store: store) { contact in
                        Task { await store.selectConversation(contact.mailboxID) }
                    }
                    .frame(width: 290)

                    Divider().overlay(EasyChatTheme.outline(scheme))

                    // 中栏：聊天对话区
                    Group {
                        if let contact = store.selectedContact() {
                            ChatRoomView(store: store, contact: contact)
                        } else {
                            VStack(spacing: 12) {
                                Image(systemName: "bolt.shield.fill")
                                    .font(.system(size: 46))
                                    .foregroundStyle(EasyChatTheme.primaryContainer(scheme).opacity(0.65))
                                Text("轻聊 EasyChat · macOS 桌面端")
                                    .font(.title3.weight(.semibold))
                                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                                LocalStatusPill("云端 0 B · 签收即销毁")
                                Text("在左侧选择一个会话或通过一次性连接码添加联系人。")
                                    .font(.subheadline)
                                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(EasyChatTheme.background(scheme))
                        }
                    }

                    // 右栏：可折叠本机存储与中转设置面板
                    if showRightInspector {
                        Divider().overlay(EasyChatTheme.outline(scheme))
                        StorageSettingsView(store: store, embedded: true)
                            .frame(width: 310)
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .automatic) {
                Button {
                    withAnimation { showRightInspector.toggle() }
                } label: {
                    Image(systemName: "sidebar.right")
                }
                .help("展开/收起本机存储面板")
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
}
