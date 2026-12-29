import EasyChatDomain
import SwiftUI

/// 「聊天」Tab：仅管理会话（搜索、未读、删除聊天），联系人管理见通讯录 Tab。
/// iOS 作为聊天 Tab 根视图；macOS 作为中栏会话列表。
public struct ConversationListView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @Bindable var store: AppStore
    var onSelect: (ContactRecord) -> Void
    @State private var pendingDelete: ContactRecord?

    public init(store: AppStore, onSelect: @escaping (ContactRecord) -> Void) {
        self.store = store
        self.onSelect = onSelect
    }

    public var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            SidebarSearchHeader(
                text: $store.searchQuery,
                prompt: "搜索",
                focusTrigger: store.searchFocusTrigger,
                addLabel: "添加联系人"
            ) {
                store.activeSheet = .addContact
            }
            #endif

            if !store.nodeStatus.isReachable {
                OfflineStatusRow(store: store)
            }

            if !store.hasVisibleConversations {
                emptyConversationsView
            } else if store.conversationList.isEmpty {
                EmptySearchView(query: store.searchQuery) { store.searchQuery = "" }
            } else {
                conversationList
            }
        }
        .background(listBackground)
        #if os(iOS)
        .searchable(text: $store.searchQuery, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索")
        #endif
        .confirmationDialog(
            "删除聊天",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { contact in
            Button("删除聊天", role: .destructive) {
                let id = contact.mailboxID
                pendingDelete = nil
                Task { await store.deleteConversation(id) }
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: { contact in
            Text("将清空与「\(contact.displayName)」的本机聊天记录与附件，联系人会保留在通讯录中。删除后无法恢复。")
        }
    }

    private var listBackground: Color {
        #if os(macOS)
        EasyChatTheme.surfaceLow(scheme)
        #else
        EasyChatTheme.background(scheme)
        #endif
    }

    private var conversationList: some View {
        List {
            ForEach(store.conversationList) { contact in
                conversationRow(contact)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(rowBackground(for: contact))
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button {
                            pendingDelete = contact
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        .tint(EasyChatTheme.danger(scheme))
                        if contact.unreadCount > 0 {
                            Button {
                                Task { await store.markConversationRead(contact.mailboxID) }
                            } label: {
                                Label("标为已读", systemImage: "envelope.open")
                            }
                            .tint(EasyChatTheme.tertiary(scheme))
                        }
                    }
                    .contextMenu {
                        if contact.unreadCount > 0 {
                            Button {
                                Task { await store.markConversationRead(contact.mailboxID) }
                            } label: {
                                Label("标为已读", systemImage: "envelope.open")
                            }
                        }
                        Button {
                            store.showContactDetail(contact.mailboxID)
                        } label: {
                            Label("查看联系人资料", systemImage: "person.crop.circle")
                        }
                        Divider()
                        Button(role: .destructive) {
                            pendingDelete = contact
                        } label: {
                            Label("删除聊天", systemImage: "trash")
                        }
                    }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
    }

    private func rowBackground(for contact: ContactRecord) -> Color {
        #if os(macOS)
        store.selectedConversationID == contact.mailboxID ? EasyChatTheme.surfaceHigh(scheme) : Color.clear
        #else
        Color.clear
        #endif
    }

    private func conversationRow(_ contact: ContactRecord) -> some View {
        let last = store.lastMessage(for: contact)
        return Button {
            onSelect(contact)
        } label: {
            HStack(spacing: 12) {
                AvatarBadge(name: contact.displayName, size: 46)
                    .overlay(alignment: .topTrailing) {
                        if contact.unreadCount > 0 {
                            UnreadBadge(count: contact.unreadCount)
                                .offset(x: 6, y: -6)
                        }
                    }
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(contact.displayName)
                            .font(.body.weight(.medium))
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let last {
                            Text(verbatim: EasyChatTimeFormat.listTimestamp(last.createdAt, locale: locale))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                                .fixedSize()
                        }
                    }
                    HStack(spacing: 4) {
                        if last?.state == .failed {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(EasyChatTheme.danger(scheme))
                                .accessibilityHidden(true)
                        }
                        Group {
                            if let last {
                                Text(verbatim: last.content.localizedPreviewText(locale: locale))
                            } else {
                                Text("已完成加密配对 · 开始对话")
                            }
                        }
                            .font(.subheadline)
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .bottom) {
            #if os(iOS)
            Rectangle()
                .fill(EasyChatTheme.outline(scheme).opacity(0.7))
                .frame(height: 0.5)
                .padding(.leading, 72)
            #endif
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text(verbatim: "\(contact.displayName)，\(last?.content.localizedPreviewText(locale: locale) ?? "")"))
        .accessibilityValue(contact.unreadCount > 0 ? Text("\(contact.unreadCount) 条未读") : Text(""))
    }

    private var emptyConversationsView: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "bubble.left.and.bubble.right")
                .font(.system(size: 40))
                .foregroundStyle(EasyChatTheme.brandTerracotta(scheme).opacity(0.75))
            Text("暂无聊天")
                .font(.headline)
                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
            Text(store.contacts.isEmpty
                 ? "通过一次性连接码添加联系人，即可开始端到端加密聊天。"
                 : "在通讯录中选择联系人，点「发消息」即可开始聊天。")
                .font(.caption)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            HStack(spacing: 10) {
                if store.contacts.isEmpty {
                    PillButton("添加联系人", systemImage: "person.badge.plus", prominent: true) {
                        store.activeSheet = .addContact
                    }
                    PillButton("填充演示") {
                        Task { await store.seedLocalPreviewConversationsIfRequested() }
                    }
                } else {
                    PillButton("打开通讯录", systemImage: "person.2", prominent: true) {
                        store.selectedTab = .contacts
                    }
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - 列表通用小组件

/// 红色未读角标（超过 99 显示 99+）。
struct UnreadBadge: View {
    let count: Int

    var body: some View {
        Text(count > 99 ? "99+" : "\(count)")
            .font(.caption2.weight(.bold).monospacedDigit())
            .foregroundStyle(.white)
            .padding(.horizontal, count > 9 ? 5 : 0)
            .frame(minWidth: 18, minHeight: 18)
            .background(Color(red: 0.96, green: 0.26, blue: 0.21), in: Capsule())
            .accessibilityHidden(true)
    }
}

/// 胶囊按钮（主操作 / 次操作）。
struct PillButton: View {
    @Environment(\.colorScheme) private var scheme
    let title: LocalizedStringKey
    var systemImage: String?
    var prominent = false
    var destructive = false
    let action: () -> Void

    init(_ title: LocalizedStringKey, systemImage: String? = nil, prominent: Bool = false,
         destructive: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.prominent = prominent
        self.destructive = destructive
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Group {
                if let systemImage {
                    Label(title, systemImage: systemImage)
                } else {
                    Text(title)
                }
            }
            .font(.subheadline.weight(prominent || destructive ? .semibold : .medium))
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .foregroundStyle(foreground)
            .background(background, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var foreground: Color {
        if destructive { return EasyChatTheme.onDangerContainer(scheme) }
        return prominent ? EasyChatTheme.onPrimaryContainer(scheme) : EasyChatTheme.textPrimary(scheme)
    }

    private var background: Color {
        if destructive { return EasyChatTheme.dangerContainer(scheme) }
        return prominent ? EasyChatTheme.primaryContainer(scheme) : EasyChatTheme.surface(scheme)
    }
}

/// 中转离线时的细提示条，可直达「设置 › 中转节点」。
struct OfflineStatusRow: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @Bindable var store: AppStore

    var body: some View {
        Button {
            store.openSettings(.relay)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "wifi.slash")
                    .font(.caption.weight(.semibold))
                Text("当前未连接中转节点 · 仅可浏览本机记录")
                    .font(.caption)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(EasyChatTheme.onDangerContainer(scheme))
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(EasyChatTheme.dangerContainer(scheme).opacity(0.8))
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("打开中转节点设置"))
    }
}

/// 搜索无结果。
struct EmptySearchView: View {
    @Environment(\.colorScheme) private var scheme
    let query: String
    let onClear: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: "magnifyingglass")
                .font(.system(size: 34))
                .foregroundStyle(EasyChatTheme.textSecondary(scheme).opacity(0.6))
            Text("无匹配结果")
                .font(.headline)
                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
            Text("未找到与「\(query)」相关的内容。")
                .font(.caption)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            PillButton("清除搜索", systemImage: "xmark.circle", action: onClear)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

#if os(macOS)
/// macOS 中栏顶部：搜索框 + 右侧添加按钮（对齐微信 Mac）。
struct SidebarSearchHeader: View {
    @Environment(\.colorScheme) private var scheme
    @Binding var text: String
    let prompt: LocalizedStringKey
    let focusTrigger: Int
    let addLabel: LocalizedStringKey
    let onAdd: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                TextField(prompt, text: $text)
                    .textFieldStyle(.plain)
                    .font(.callout)
                    .focused($focused)
                    .onExitCommand { text = ""; focused = false }
                if !text.isEmpty {
                    Button {
                        text = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("清除搜索"))
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(EasyChatTheme.surfaceHigh(scheme), in: RoundedRectangle(cornerRadius: 7))

            Button(action: onAdd) {
                Image(systemName: "plus")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    .frame(width: 28, height: 28)
                    .background(EasyChatTheme.surfaceHigh(scheme), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(.plain)
            .help(Text(addLabel))
            .accessibilityLabel(Text(addLabel))
        }
        .padding(.horizontal, 12)
        .padding(.top, 14)
        .padding(.bottom, 10)
        .onChange(of: focusTrigger) { _, _ in focused = true }
    }
}
#endif
