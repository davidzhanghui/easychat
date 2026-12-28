import EasyChatDomain
import SwiftUI

#if os(iOS)
import PhotosUI
import UIKit
#else
import AppKit
import UniformTypeIdentifiers
#endif

/// Stitch「添加联系人」（单方扫码/输码自动完成双向配对 + 摄像头扫码 + 图片识别 + 手动输入 + 安全指纹）。
public struct AddContactView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore

    @State private var peerCodeInput: String = ""
    @State private var copied = false
    @State private var showScanner = false
    @State private var scannerHint: String?
    @State private var isPairing = false
    #if os(iOS)
    @State private var selectedPhotoItem: PhotosPickerItem?
    #endif

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    LocalStatusPill("一方扫码或输码 · 自动完成双向加密配对")

                    // 我的连接码
                    VStack(spacing: 14) {
                        HStack {
                            Text("我的临时连接码")
                                .font(.headline)
                                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                            Spacer()
                            Button {
                                copied = false
                                Task { await store.generatePairingCode() }
                            } label: {
                                Label("刷新", systemImage: "arrow.clockwise")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(EasyChatTheme.primary(scheme))
                            }
                            .buttonStyle(.plain)
                        }

                        if let code = store.lastPairCode {
                            if let qr = QRCodeRenderer.makeImage(from: code) {
                                qr
                                    .interpolation(.none)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(width: 148, height: 148)
                                    .padding(10)
                                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                            }

                            HStack(spacing: 10) {
                                Text(code)
                                    .font(.title3.weight(.bold).monospaced())
                                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                                Button {
                                    copyToPasteboard(code)
                                    copied = true
                                } label: {
                                    Text(copied ? "已复制" : "复制")
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .foregroundStyle(.white)
                                        .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        } else {
                            ProgressView("正在生成临时连接码…")
                                .padding(.vertical, 20)
                        }

                        Text("对方扫码或输入此连接码后，双方会自动完成加密握手，无需二次互加。")
                            .font(.caption2)
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                            .multilineTextAlignment(.center)
                    }
                    .padding(18)
                    .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
                    .overlay(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))

                    // 输入对方连接码 + 扫码 + 图片识别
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
                                    .padding(.vertical, 9)
                                    .foregroundStyle(EasyChatTheme.primary(scheme))
                                    .background(EasyChatTheme.surfaceLow(scheme), in: Capsule())
                                    .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
                            }
                            .buttonStyle(.plain)

                            #if os(iOS)
                            PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                                Label("从图片识别", systemImage: "photo")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .foregroundStyle(EasyChatTheme.primary(scheme))
                                    .background(EasyChatTheme.surfaceLow(scheme), in: Capsule())
                                    .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            #else
                            Button {
                                pickImageAndDecodeMacOS()
                            } label: {
                                Label("从图片识别", systemImage: "photo")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 9)
                                    .foregroundStyle(EasyChatTheme.primary(scheme))
                                    .background(EasyChatTheme.surfaceLow(scheme), in: Capsule())
                                    .overlay(Capsule().stroke(EasyChatTheme.outline(scheme), lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            #endif
                        }

                        TextField("例如：EC-8942-K7M3", text: $peerCodeInput)
                            .textFieldStyle(.plain)
                            .font(.system(.body, design: .monospaced))
                            .padding(12)
                            .background(EasyChatTheme.surfaceLow(scheme), in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))

                        if let scannerHint {
                            Text(scannerHint)
                                .font(.caption2)
                                .foregroundStyle(EasyChatTheme.primary(scheme))
                        }

                        Button {
                            guard !isPairing else { return }
                            isPairing = true
                            Task {
                                await store.claimPairingCode(peerCodeInput)
                                isPairing = false
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if isPairing {
                                    ProgressView()
                                        .controlSize(.small)
                                        .tint(.white)
                                }
                                Text(isPairing ? "正在完成双向加密配对…" : "发起双向加密配对并保存至本机")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .foregroundStyle(.white)
                            .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(peerCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isPairing)
                    }
                    .padding(18)
                    .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius))
                    .overlay(RoundedRectangle(cornerRadius: EasyChatTheme.cardRadius).stroke(EasyChatTheme.outline(scheme), lineWidth: 1))

                    // 本机公钥安全指纹
                    VStack(alignment: .leading, spacing: 6) {
                        Text("本机公钥安全指纹")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(EasyChatTheme.sage(scheme))
                        Text(store.localFingerprintDisplay())
                            .font(.callout.weight(.semibold).monospaced())
                            .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                        Text("配对后联系人密钥仅存于本机，核对指纹可防止服务端中间人替换公钥。")
                            .font(.caption2)
                            .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(EasyChatTheme.sageContainer(scheme).opacity(0.45), in: RoundedRectangle(cornerRadius: 12))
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
        .frame(minWidth: 430, minHeight: 580)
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
            if store.lastPairCode == nil {
                await store.generatePairingCode()
            }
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
