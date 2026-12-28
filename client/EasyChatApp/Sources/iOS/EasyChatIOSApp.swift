import EasyChatDomain
import SwiftUI

@main
struct EasyChatIOSApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store = AppStore()

    var body: some Scene {
        WindowGroup {
            RootIOSView(store: store)
                .preferredColorScheme(store.preferredColorScheme)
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
    @State private var path: [String] = []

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
                    NavigationStack(path: $path) {
                        ChatListView(store: store, isDesktopSidebar: false) { contact in
                            Task {
                                await store.selectConversation(contact.mailboxID)
                                path.append(contact.mailboxID)
                            }
                        }
                        .navigationDestination(for: String.self) { mailboxID in
                            if let contact = store.contacts.first(where: { $0.mailboxID == mailboxID }) {
                                ChatRoomView(store: store, contact: contact, showBackButton: false)
                            }
                        }
                    }
                }
            }

            StatusToastOverlay(message: $store.statusBanner)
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
