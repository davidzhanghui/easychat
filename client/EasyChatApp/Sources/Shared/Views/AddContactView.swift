import EasyChatDomain
import SwiftUI

#if os(iOS)
import PhotosUI
import UIKit
#else
import AppKit
import UniformTypeIdentifiers
#endif

/// 「添加联系人」弹窗（iOS 顶部双页签分流免滚动；macOS 精简双栏对称卡片，支持扫码、图片识别与剪贴板粘贴）。
public struct AddContactView: View {
    private enum Mode: Hashable {
        case addPeer
        case myCode
    }

    private enum InputField: Hashable {
        case code
        case alias
    }

    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore

    @State private var mode: Mode = .addPeer
    @State private var peerCodeInput: String = ""
    @State private var localAliasInput: String = ""
    @State private var showScanner = false
    @State private var scannerHint: String?
    @State private var scannerHintIsError = false
    @State private var isPairing = false
    @FocusState private var focusedField: InputField?
    #if os(iOS)
    @State private var selectedPhotoItem: PhotosPickerItem?
    #endif

    public init(store: AppStore) {
        self.store = store
    }

    private var canPair: Bool {
        !peerCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isPairing
    }

    public var body: some View {
        Group {
            #if os(macOS)
            macOSContent
            #else
            iOSContent
            #endif
        }
        .sheet(isPresented: $showScanner) {
            CameraQRScannerSheet { code in
                peerCodeInput = code
                scannerHintIsError = false
                scannerHint = LF("已识别二维码并自动填充：%@", locale: locale, code)
            }
            .environment(\.locale, locale)
            .preferredColorScheme(store.preferredColorScheme)
        }
        #if os(iOS)
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            Task {
                if let data = try? await newItem.loadTransferable(type: Data.self),
                   let code = QRImageDecoder.decodeFirstCode(from: data) {
                    peerCodeInput = code
                    scannerHintIsError = false
                    scannerHint = LF("已从图片识别并填充：%@", locale: locale, code)
                } else {
                    scannerHintIsError = true
                    scannerHint = L("未在所选图片中识别到有效的 EasyChat 连接码", locale: locale)
                }
                selectedPhotoItem = nil
            }
        }
        #endif
        .task {
            await store.ensureRelayConnected()
            if store.lastPairCode == nil || store.lastPairCodeIsOfflinePreview {
                await store.generatePairingCode()
            }
        }
    }

    // MARK: - iOS 双页签分流布局

    #if os(iOS)
    private var iOSContent: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("添加方式", selection: $mode) {
                    Text("添加对方").tag(Mode.addPeer)
                    Text("我的连接码").tag(Mode.myCode)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 10)
                .onChange(of: mode) { _, newMode in
                    if newMode == .myCode {
                        focusedField = nil
                    }
                }

                ScrollView {
                    VStack(spacing: 16) {
                        if store.lastPairCodeIsOfflinePreview {
                            offlineWarningBanner
                        }

                        if mode == .addPeer {
                            peerPairingCard
                            Text("只需一方扫码或输码，双方将自动完成双向端到端加密配对。")
                                .font(.caption2)
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 12)
                        } else {
                            MyPairingCodeCard(store: store, qrSize: 184)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 20)
                }
                .scrollDismissesKeyboard(.interactively)
                .keyboardDismissToolbar()
            }
            .background(EasyChatTheme.background(scheme))
            .navigationTitle("添加联系人")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
    #endif

    // MARK: - macOS 双栏桌面弹窗

    #if os(macOS)
    private var macOSContent: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("添加联系人")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    Text("一方扫码或输码，自动完成双向端到端加密配对")
                        .font(.caption)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                }
                Spacer()
                Button("关闭") { dismiss() }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(EasyChatTheme.surface(scheme), in: Capsule())
                    .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider().overlay(EasyChatTheme.outline(scheme))

            ScrollView {
                VStack(spacing: 16) {
                    if store.lastPairCodeIsOfflinePreview {
                        offlineWarningBanner
                    }

                    HStack(alignment: .top, spacing: 16) {
                        peerPairingCard
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        MyPairingCodeCard(store: store, qrSize: 164)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
                .padding(20)
            }
        }
        .background(EasyChatTheme.background(scheme))
        .frame(minWidth: 700, idealWidth: 740, minHeight: 450, idealHeight: 480)
    }
    #endif

    // MARK: - 离线警示横条

    private var offlineWarningBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(EasyChatTheme.danger(scheme))
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                Text("当前未连接中转节点，下方仅为离线示例码")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(EasyChatTheme.onDangerContainer(scheme))
                Text("请先在「设置 › 中转节点」中确认节点地址与 TLS 证书指纹，连通后再刷新生成真实连接码。")
                    .font(.caption2)
                    .foregroundStyle(EasyChatTheme.onDangerContainer(scheme).opacity(0.9))
            }
            Spacer(minLength: 6)
            Button("去设置") {
                store.openSettings(.relay)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(EasyChatTheme.onDangerContainer(scheme))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(EasyChatTheme.card(scheme).opacity(0.75), in: Capsule())
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(EasyChatTheme.dangerContainer(scheme), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - 添加对方连接码卡片

    private var peerPairingCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            #if os(macOS)
            Text("添加对方")
                .font(.headline)
                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
            #endif

            HStack(spacing: 10) {
                Button {
                    scannerHint = nil
                    scannerHintIsError = false
                    focusedField = nil
                    showScanner = true
                } label: {
                    quickActionLabel("扫一扫", systemImage: "qrcode.viewfinder")
                }
                .buttonStyle(.plain)

                #if os(iOS)
                let tileFg = EasyChatTheme.primary(scheme)
                let tileBg = EasyChatTheme.surfaceLow(scheme)
                let tileStroke = EasyChatTheme.outline(scheme)
                PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                    Label("从图片识别", systemImage: "photo")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(tileFg)
                        .background(tileBg, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(tileStroke, lineWidth: 1))
                        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)
                #else
                Button {
                    pickImageAndDecodeMacOS()
                } label: {
                    quickActionLabel("从图片识别", systemImage: "photo")
                }
                .buttonStyle(.plain)
                #endif
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("对方连接码")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))

                HStack(spacing: 8) {
                    TextField("粘贴或输入 EC-XXXX-XXXX", text: $peerCodeInput)
                        .textFieldStyle(.plain)
                        .font(.system(.body, design: .monospaced))
                        .focused($focusedField, equals: .code)
                        #if os(iOS)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .submitLabel(.next)
                        #endif
                        .onSubmit { focusedField = .alias }

                    if peerCodeInput.isEmpty {
                        Button("粘贴") {
                            pasteCodeFromClipboard()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(EasyChatTheme.primary(scheme))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(EasyChatTheme.card(scheme), in: Capsule())
                        .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
                        .buttonStyle(.plain)
                    } else {
                        Button {
                            peerCodeInput = ""
                            scannerHint = nil
                            scannerHintIsError = false
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.body)
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme).opacity(0.65))
                                .frame(minWidth: 28, minHeight: 28)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("清空连接码")
                    }
                }
                .padding(.leading, 12)
                .padding(.trailing, 8)
                .frame(minHeight: 44)
                .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(
                            focusedField == .code
                                ? EasyChatTheme.primary(scheme).opacity(0.65)
                                : EasyChatTheme.outline(scheme),
                            lineWidth: 1
                        )
                )

                if let scannerHint {
                    Text(verbatim: scannerHint)
                        .font(.caption2)
                        .foregroundStyle(scannerHintIsError ? EasyChatTheme.danger(scheme) : EasyChatTheme.sage(scheme))
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("备注名称（选填）")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                TextField("仅自己可见，如：林夏", text: $localAliasInput)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .focused($focusedField, equals: .alias)
                    #if os(iOS)
                    .submitLabel(.done)
                    #endif
                    .onSubmit { triggerPairing() }
                    .padding(.horizontal, 12)
                    .frame(minHeight: 44)
                    .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(
                                focusedField == .alias
                                    ? EasyChatTheme.primary(scheme).opacity(0.65)
                                    : EasyChatTheme.outline(scheme),
                                lineWidth: 1
                            )
                    )
            }

            Spacer(minLength: 0)

            Button {
                triggerPairing()
            } label: {
                HStack(spacing: 6) {
                    if isPairing {
                        ProgressView()
                            .controlSize(.small)
                            .tint(EasyChatTheme.onPrimaryContainer(scheme))
                    }
                    Text(isPairing ? "正在配对…" : "立即配对")
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                .foregroundStyle(canPair ? EasyChatTheme.onPrimaryContainer(scheme) : EasyChatTheme.textSecondary(scheme))
                .background(
                    canPair ? EasyChatTheme.primaryContainer(scheme) : EasyChatTheme.surfaceHigh(scheme),
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .disabled(!canPair)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
    }

    private func quickActionLabel(_ title: LocalizedStringKey, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.subheadline.weight(.semibold))
            #if os(iOS)
            .frame(maxWidth: .infinity, minHeight: 44)
            #else
            .frame(maxWidth: .infinity, minHeight: 38)
            #endif
            .foregroundStyle(EasyChatTheme.primary(scheme))
            .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func pasteCodeFromClipboard() {
        let raw = easyChatReadPasteboardString()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty else {
            scannerHintIsError = true
            scannerHint = L("剪贴板暂无文本", locale: locale)
            return
        }
        if let extracted = PairingCodeParser.extractCode(from: raw) {
            peerCodeInput = extracted
            scannerHintIsError = false
            scannerHint = LF("已从剪贴板填入：%@", locale: locale, extracted)
        } else {
            peerCodeInput = raw
            scannerHint = nil
            scannerHintIsError = false
        }
    }

    private func triggerPairing() {
        guard canPair else { return }
        focusedField = nil
        isPairing = true
        Task {
            await store.claimPairingCode(peerCodeInput, localAlias: localAliasInput)
            isPairing = false
        }
    }

    #if os(macOS)
    private func pickImageAndDecodeMacOS() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.prompt = "识别二维码"
        guard panel.runModal() == .OK, let url = panel.url, let data = try? Data(contentsOf: url) else {
            return
        }
        if let code = QRImageDecoder.decodeFirstCode(from: data) {
            peerCodeInput = code
            scannerHintIsError = false
            scannerHint = LF("已从图片识别并填充：%@", locale: locale, code)
        } else {
            scannerHintIsError = true
            scannerHint = L("未在所选图片中识别到有效的 EasyChat 连接码", locale: locale)
        }
    }
    #endif
}
