import EasyChatDomain
import SwiftUI

#if os(iOS)
import PhotosUI
import UIKit
#else
import AppKit
import UniformTypeIdentifiers
#endif

/// Stitch「添加联系人」（iOS 单列 & macOS 双栏对称卡片、自定义本地备注名、离线警示、二维码扫码与图片识别）。
public struct AddContactView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore

    @State private var peerCodeInput: String = ""
    @State private var localAliasInput: String = ""
    @State private var copiedCode = false
    @State private var copiedFingerprint = false
    @State private var showScanner = false
    @State private var scannerHint: String?
    @State private var isPairing = false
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
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    LocalStatusPill("一方扫码或输码 · 自动完成双向加密配对")

                    if store.lastPairCodeIsOfflinePreview {
                        offlineWarningBanner
                    }

                    #if os(macOS)
                    HStack(alignment: .top, spacing: 18) {
                        myPairingCodeCard
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                        peerPairingCard
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    #else
                    myPairingCodeCard
                    peerPairingCard
                    #endif

                    fingerprintCard
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            .keyboardDismissToolbar()
            .background(EasyChatTheme.background(scheme))
            .navigationTitle("添加联系人")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 740, minHeight: 520)
        #endif
        .sheet(isPresented: $showScanner) {
            CameraQRScannerSheet { code in
                peerCodeInput = code
                scannerHint = "已识别二维码并自动填充：\(code)"
            }
        }
        #if os(iOS)
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            Task {
                if let data = try? await newItem.loadTransferable(type: Data.self),
                   let code = QRImageDecoder.decodeFirstCode(from: data) {
                    peerCodeInput = code
                    scannerHint = "已从图片识别并填充：\(code)"
                } else {
                    scannerHint = "未在所选图片中识别到有效的 EasyChat 连接码"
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
                Text("请先在「本机存储与中转设置」中确认节点地址与 TLS 证书指纹，连通后再刷新生成真实连接码。")
                    .font(.caption2)
                    .foregroundStyle(EasyChatTheme.onDangerContainer(scheme).opacity(0.9))
            }
            Spacer(minLength: 6)
            Button("去设置") {
                store.activeSheet = .storageSettings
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

    // MARK: - 我的连接码卡片

    private var myPairingCodeCard: some View {
        VStack(spacing: 14) {
            HStack {
                Text("我的临时连接码")
                    .font(.headline)
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                Spacer()
                Button {
                    copiedCode = false
                    Task {
                        await store.ensureRelayConnected()
                        await store.generatePairingCode()
                    }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(EasyChatTheme.primary(scheme))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("刷新临时连接码")
            }

            if let code = store.lastPairCode {
                if let qr = QRCodeRenderer.makeImage(from: code) {
                    qr
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 156, height: 156)
                        .padding(12)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 14))
                        .opacity(store.lastPairCodeIsOfflinePreview ? 0.45 : 1.0)
                }

                HStack(spacing: 10) {
                    Text(code)
                        .font(.callout.weight(.bold).monospaced())
                        .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        copyToPasteboard(code)
                        copiedCode = true
                        Task {
                            try? await Task.sleep(for: .seconds(2))
                            copiedCode = false
                        }
                    } label: {
                        Text(copiedCode ? "已复制" : "复制连接码")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .foregroundStyle(EasyChatTheme.onPrimaryContainer(scheme))
                            .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.lastPairCodeIsOfflinePreview)
                    .opacity(store.lastPairCodeIsOfflinePreview ? 0.45 : 1.0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(EasyChatTheme.surfaceLow(scheme), in: Capsule())
                .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
            } else {
                ProgressView("正在生成临时连接码…")
                    .padding(.vertical, 32)
            }

            Text("对方扫码或输入此连接码后，双方会自动完成加密握手，无需二次互加。")
                .font(.caption2)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                .multilineTextAlignment(.center)
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
    }

    // MARK: - 添加对方连接码卡片

    private var peerPairingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("输入或扫描对方连接码")
                .font(.headline)
                .foregroundStyle(EasyChatTheme.textPrimary(scheme))

            HStack(spacing: 10) {
                Button {
                    scannerHint = nil
                    showScanner = true
                } label: {
                    Label("扫码填充", systemImage: "qrcode.viewfinder")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(EasyChatTheme.primary(scheme))
                        .background(EasyChatTheme.surfaceLow(scheme), in: Capsule())
                        .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
                }
                .buttonStyle(.plain)

                #if os(iOS)
                let pickerFg = EasyChatTheme.primary(scheme)
                let pickerBg = EasyChatTheme.surfaceLow(scheme)
                let pickerStroke = EasyChatTheme.outline(scheme)
                PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                    Label("从图片识别", systemImage: "photo")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(pickerFg)
                        .background(pickerBg, in: Capsule())
                        .overlay(Capsule().stroke(pickerStroke, lineWidth: 1))
                }
                .buttonStyle(.plain)
                #else
                Button {
                    pickImageAndDecodeMacOS()
                } label: {
                    Label("从图片识别", systemImage: "photo")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(EasyChatTheme.primary(scheme))
                        .background(EasyChatTheme.surfaceLow(scheme), in: Capsule())
                        .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
                }
                .buttonStyle(.plain)
                #endif
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("对方临时连接码")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                TextField("粘贴对方发来的 EC-XXXX-XXXX", text: $peerCodeInput)
                    .textFieldStyle(.plain)
                    .font(.system(.body, design: .monospaced))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(EasyChatTheme.surfaceLow(scheme), in: Capsule())
                    .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("本地备注名称（仅自己可见，可选）")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                TextField("例如：林夏 · 手机端", text: $localAliasInput)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(EasyChatTheme.surfaceLow(scheme), in: Capsule())
                    .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
            }

            if let scannerHint {
                Text(scannerHint)
                    .font(.caption2)
                    .foregroundStyle(EasyChatTheme.sage(scheme))
            }

            Button {
                guard canPair else { return }
                isPairing = true
                Task {
                    await store.claimPairingCode(peerCodeInput, localAlias: localAliasInput)
                    isPairing = false
                }
            } label: {
                HStack(spacing: 6) {
                    if isPairing {
                        ProgressView()
                            .controlSize(.small)
                            .tint(EasyChatTheme.onPrimaryContainer(scheme))
                    }
                    Text(isPairing ? "正在完成双向加密配对…" : "发起双向加密配对并保存至本机")
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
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

    // MARK: - 本机安全指纹卡片

    private var fingerprintCard: some View {
        let fp = store.localFingerprintDisplay()
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("本机公钥安全指纹")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(EasyChatTheme.onSageContainer(scheme))
                Spacer()
                Button {
                    copyToPasteboard(fp)
                    copiedFingerprint = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copiedFingerprint = false
                    }
                } label: {
                    Text(copiedFingerprint ? "已复制" : "复制指纹")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(EasyChatTheme.primary(scheme))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(EasyChatTheme.card(scheme), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            Text(fp)
                .font(.callout.weight(.semibold).monospaced())
                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                .textSelection(.enabled)
            Text("配对后联系人密钥仅存于本机，线下或语音核对指纹可防止服务端中间人替换公钥。")
                .font(.caption2)
                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(EasyChatTheme.sageContainer(scheme).opacity(scheme == .dark ? 0.35 : 0.45), in: RoundedRectangle(cornerRadius: 12))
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
            scannerHint = "已从图片识别并填充：\(code)"
        } else {
            scannerHint = "未在所选图片中识别到有效的 EasyChat 连接码"
        }
    }
    #endif

    private func copyToPasteboard(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
