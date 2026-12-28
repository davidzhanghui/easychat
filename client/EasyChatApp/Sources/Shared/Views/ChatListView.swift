import EasyChatDomain
import SwiftUI

/// Stitch「消息列表」（移动端主视图 & macOS 左栏复用）。
public struct ChatListView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var store: AppStore
    var onSelectConversation: (ContactRecord) -> Void
    @FocusState private var isSearchFocused: Bool

    public init(store: AppStore, onSelectConversation: @escaping (ContactRecord) -> Void) {
        self.store = store
        self.onSelectConversation = onSelectConversation
    }

    public var body: some View {
        VStack(spacing: 0) {
            // 顶栏
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("轻聊")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    Text(store.nodeStatus.isReachable
                         ? "中转在线 · \(store.nodeStatus.latencyMs ?? 1) ms"
                         : "离线模式 · 仅本机")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(store.nodeStatus.isReachable ? EasyChatTheme.sage(scheme) : EasyChatTheme.textSecondary(scheme))
                }
                Spacer()
                Button {
                    store.activeSheet = .storageSettings
                } label: {
                    LocalStatusPill(formatByteSize(store.vaultStats.totalBytes), icon: "internaldrive.fill")
                }
                .buttonStyle(.plain)

                Button {
                    store.toggleColorScheme(current: scheme)
                } label: {
                    Image(systemName: scheme == .dark ? "sun.max.fill" : "moon.fill")
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        .padding(7)
                        .background(EasyChatTheme.surface(scheme), in: Circle())
                }
                .buttonStyle(.plain)

                Button {
                    store.activeSheet = .addContact
                } label: {
                    Image(systemName: "square.and.pencil")
                        .foregroundStyle(EasyChatTheme.primary(scheme))
                        .padding(7)
                        .background(EasyChatTheme.surface(scheme), in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 10)

            // 搜索胶囊
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                TextField("搜索本地会话或消息…", text: $store.searchQuery)
                    .focused($isSearchFocused)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .onSubmit {
                        isSearchFocused = false
                        dismissKeyboard()
                    }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(EasyChatTheme.surfaceLow(scheme), in: Capsule())
            .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
            .padding(.horizontal, 16)
            .padding(.bottom, 10)

            // 会话列表
            if store.filteredContacts.isEmpty {
                Spacer()
                VStack(spacing: 12) {
                    Image(systemName: "lock.bubble.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(EasyChatTheme.primaryContainer(scheme).opacity(0.65))
                    Text("尚无本地加密会话")
                        .font(.headline)
                        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    Text("通过一次性连接码配对联系人，或先加载本地演示对话体验界面。")
                        .font(.caption)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    HStack(spacing: 10) {
                        Button {
                            store.activeSheet = .addContact
                        } label: {
                            Label("添加联系人", systemImage: "person.badge.plus")
                                .font(.subheadline.weight(.medium))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .foregroundStyle(.white)
                                .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
                        }
                        .buttonStyle(.plain)

                        Button {
                            Task { await store.seedLocalPreviewConversationsIfRequested() }
                        } label: {
                            Text("填充演示")
                                .font(.subheadline.weight(.medium))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                                .background(EasyChatTheme.surface(scheme), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 4) {
                        ForEach(store.filteredContacts) { contact in
                            let isSelected = (store.selectedConversationID == contact.mailboxID)
                            let last = store.lastMessage(for: contact)
                            Button {
                                isSearchFocused = false
                                dismissKeyboard()
                                onSelectConversation(contact)
                            } label: {
                                HStack(spacing: 12) {
                                    AvatarBadge(name: contact.displayName, size: 44)
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack {
                                            Text(contact.displayName)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                                            Spacer()
                                            if let last {
                                                Text(formatTime(last.createdAt))
                                                    .font(.caption2.monospacedDigit())
                                                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                                            }
                                        }
                                        HStack(spacing: 6) {
                                            Text(last?.content.previewText ?? "已完成加密配对 · 开始对话")
                                                .font(.caption)
                                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                                                .lineLimit(1)
                                            Spacer()
                                            if contact.unreadCount > 0 {
                                                Text("\(contact.unreadCount)")
                                                    .font(.caption2.weight(.bold).monospacedDigit())
                                                    .foregroundStyle(.white)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
                                            }
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(
                                    isSelected ? EasyChatTheme.surfaceHigh(scheme) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 14)
                                )
                                .contentShape(RoundedRectangle(cornerRadius: 14))
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 8)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .scrollDismissesKeyboard(.interactively)
            }

            // 底部状态条
            Divider().overlay(EasyChatTheme.outline(scheme))
            HStack {
                Image(systemName: "checkmark.seal.fill")
                    .font(.caption)
                    .foregroundStyle(EasyChatTheme.sage(scheme))
                Text("云端零留存 · \(store.contacts.count) 个本地会话")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                Spacer()
                Button {
                    store.activeSheet = .backupMigration
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.caption)
                        .foregroundStyle(EasyChatTheme.primary(scheme))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(EasyChatTheme.surfaceLow(scheme))
        }
        .background(EasyChatTheme.background(scheme))
        #if os(iOS)
        .contentShape(Rectangle())
        .onTapGesture {
            isSearchFocused = false
            dismissKeyboard()
        }
        #endif
        .keyboardDismissToolbar()
    }

    private func formatTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}
