import EasyChatDomain
import SwiftUI

/// 「通讯录」Tab：全部联系人按拼音首字母分组，点击查看资料，可发消息或删除联系人。
public struct ContactsListView: View {
    @Environment(\.colorScheme) private var scheme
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
                text: $store.contactSearchQuery,
                prompt: "搜索联系人",
                focusTrigger: store.searchFocusTrigger,
                addLabel: "添加联系人"
            ) {
                store.activeSheet = .addContact
            }
            #endif

            let sections = store.contactSections
            if !store.contactSearchQuery.isEmpty && sections.isEmpty {
                EmptySearchView(query: store.contactSearchQuery) { store.contactSearchQuery = "" }
            } else {
                contactList(sections)
            }
        }
        .background(listBackground)
        #if os(iOS)
        .searchable(text: $store.contactSearchQuery, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索联系人")
        #endif
        .confirmationDialog(
            "删除联系人",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { contact in
            Button("删除联系人", role: .destructive) {
                let id = contact.mailboxID
                pendingDelete = nil
                Task { await store.deleteContact(id) }
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: { contact in
            Text("将删除「\(contact.displayName)」以及与其的全部本机聊天记录与附件。再次聊天需要重新配对。")
        }
    }

    private var listBackground: Color {
        #if os(macOS)
        EasyChatTheme.surfaceLow(scheme)
        #else
        EasyChatTheme.background(scheme)
        #endif
    }

    private func contactList(_ sections: [ContactIndex.Section]) -> some View {
        ScrollViewReader { proxy in
            List {
                if store.contactSearchQuery.isEmpty {
                    addContactRow
                        .listRowInsets(EdgeInsets())
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }

                ForEach(sections) { section in
                    Section {
                        ForEach(section.contacts) { contact in
                            contactRow(contact)
                                .id(contact.mailboxID)
                                .listRowInsets(EdgeInsets())
                                .listRowSeparator(.hidden)
                                .listRowBackground(rowBackground(for: contact))
                        }
                    } header: {
                        Text(verbatim: section.key)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    }
                }

                if !store.contacts.isEmpty && store.contactSearchQuery.isEmpty {
                    Text("\(store.contacts.count) 位联系人")
                        .font(.caption)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }

                if store.contacts.isEmpty {
                    emptyHint
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            #if os(iOS)
            .overlay(alignment: .trailing) {
                if sections.count > 1 {
                    SectionIndexBar(keys: sections.map(\.key)) { key in
                        if let first = sections.first(where: { $0.key == key })?.contacts.first {
                            proxy.scrollTo(first.mailboxID, anchor: .top)
                        }
                    }
                    .padding(.trailing, 2)
                }
            }
            #endif
        }
    }

    private func rowBackground(for contact: ContactRecord) -> Color {
        #if os(macOS)
        store.selectedContactDetailID == contact.mailboxID ? EasyChatTheme.surfaceHigh(scheme) : Color.clear
        #else
        Color.clear
        #endif
    }

    private var addContactRow: some View {
        Button {
            store.activeSheet = .addContact
        } label: {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(EasyChatTheme.brandTerracotta(scheme))
                    .frame(width: 40, height: 40)
                    .overlay(
                        Image(systemName: "person.badge.plus")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                    )
                Text("添加联系人")
                    .font(.body)
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func contactRow(_ contact: ContactRecord) -> some View {
        Button {
            onSelect(contact)
        } label: {
            HStack(spacing: 12) {
                AvatarBadge(name: contact.displayName, size: 40)
                Text(contact.displayName)
                    .font(.body)
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    .lineLimit(1)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                Task { await store.openChat(with: contact.mailboxID) }
            } label: {
                Label("发消息", systemImage: "bubble.left")
            }
            Divider()
            Button(role: .destructive) {
                pendingDelete = contact
            } label: {
                Label("删除联系人", systemImage: "person.crop.circle.badge.minus")
            }
        }
        .accessibilityLabel(Text(verbatim: contact.displayName))
    }

    private var emptyHint: some View {
        VStack(spacing: 8) {
            Image(systemName: "person.2")
                .font(.system(size: 34))
                .foregroundStyle(EasyChatTheme.textSecondary(scheme).opacity(0.6))
            Text("还没有联系人")
                .font(.headline)
                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
            Text("交换一次性连接码即可完成端到端加密配对。")
                .font(.caption)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }
}

#if os(iOS)
/// 右侧字母索引条（点击或拖动快速定位分组）。
struct SectionIndexBar: View {
    @Environment(\.colorScheme) private var scheme
    let keys: [String]
    let onSelect: (String) -> Void
    @State private var lastKey: String?

    var body: some View {
        VStack(spacing: 2) {
            ForEach(keys, id: \.self) { key in
                Text(verbatim: key)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    .frame(width: 18, height: 15)
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let idx = Int((value.location.y - 6) / 17)
                    guard keys.indices.contains(idx) else { return }
                    let key = keys[idx]
                    if key != lastKey {
                        lastKey = key
                        onSelect(key)
                    }
                }
                .onEnded { _ in lastKey = nil }
        )
        .accessibilityHidden(true)
    }
}
#endif

/// 联系人资料页（通讯录）/ 聊天信息页（从聊天右上角进入）。
public struct ContactDetailView: View {
    public enum Context: Sendable {
        case contacts
        case chatInfo
    }

    @Environment(\.colorScheme) private var scheme
    @Bindable var store: AppStore
    let contact: ContactRecord
    let context: Context
    @State private var confirmDeleteContact = false
    @State private var confirmDeleteChat = false

    public init(store: AppStore, contact: ContactRecord, context: Context) {
        self.store = store
        self.contact = contact
        self.context = context
    }

    public var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                profileCard

                SafetyFingerprintCard(
                    title: "与对方的会话安全指纹",
                    fingerprint: store.safetyFingerprint(with: contact),
                    footnote: "双方在线下或语音中核对指纹一致，即可确认通信没有被中间人替换公钥。"
                )

                HStack(spacing: 8) {
                    Image(systemName: "lock.shield")
                        .foregroundStyle(EasyChatTheme.sage(scheme))
                    Text("消息端到端加密，对方签收后服务端立即销毁密文；未签收消息最长暂存 48 小时。")
                        .font(.caption)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    Spacer(minLength: 0)
                }
                .padding(12)
                .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 12))

                actions
            }
            .padding(20)
            .frame(maxWidth: 560)
            .frame(maxWidth: .infinity)
        }
        .background(EasyChatTheme.background(scheme))
        #if os(iOS)
        .navigationTitle(context == .chatInfo ? Text("聊天信息") : Text(""))
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .confirmationDialog("删除联系人", isPresented: $confirmDeleteContact, titleVisibility: .visible) {
            Button("删除联系人", role: .destructive) {
                Task { await store.deleteContact(contact.mailboxID) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除「\(contact.displayName)」以及与其的全部本机聊天记录与附件。再次聊天需要重新配对。")
        }
        .confirmationDialog("删除聊天", isPresented: $confirmDeleteChat, titleVisibility: .visible) {
            Button("删除聊天", role: .destructive) {
                Task { await store.deleteConversation(contact.mailboxID) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将清空与「\(contact.displayName)」的本机聊天记录与附件，联系人会保留在通讯录中。删除后无法恢复。")
        }
    }

    private var profileCard: some View {
        HStack(spacing: 16) {
            AvatarBadge(name: contact.displayName, size: 64)
            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: contact.displayName)
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    .lineLimit(2)
                Text("轻聊 ID：\(String(contact.mailboxID.prefix(12)))")
                    .font(.caption.monospaced())
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    .textSelection(.enabled)
                Text("配对于 \(contact.addedAt.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
    }

    @ViewBuilder
    private var actions: some View {
        VStack(spacing: 10) {
            switch context {
            case .contacts:
                wideButton("发消息", systemImage: "bubble.left.fill", prominent: true) {
                    Task { await store.openChat(with: contact.mailboxID) }
                }
                wideButton("删除联系人", systemImage: "person.crop.circle.badge.minus", destructive: true) {
                    confirmDeleteContact = true
                }
            case .chatInfo:
                wideButton("删除聊天记录", systemImage: "trash", destructive: true) {
                    confirmDeleteChat = true
                }
            }
        }
        .padding(.top, 4)
    }

    private func wideButton(_ title: LocalizedStringKey, systemImage: String, prominent: Bool = false,
                            destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.body.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .foregroundStyle(
                    destructive ? EasyChatTheme.danger(scheme)
                        : prominent ? EasyChatTheme.onPrimaryContainer(scheme) : EasyChatTheme.textPrimary(scheme)
                )
                .background(
                    prominent ? EasyChatTheme.primaryContainer(scheme) : EasyChatTheme.card(scheme),
                    in: RoundedRectangle(cornerRadius: 12)
                )
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(EasyChatTheme.outline(scheme), lineWidth: prominent ? 0 : 1))
        }
        .buttonStyle(.plain)
    }
}

/// 双栏详情区的空状态。
struct DetailPlaceholderView: View {
    @Environment(\.colorScheme) private var scheme
    let systemImage: String
    let title: LocalizedStringKey
    let subtitle: LocalizedStringKey

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(EasyChatTheme.textSecondary(scheme).opacity(0.45))
            Text(title)
                .font(.headline)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme).opacity(0.85))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(EasyChatTheme.background(scheme))
    }
}
