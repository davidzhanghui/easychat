import AVFoundation
import AVKit
import EasyChatDomain
import os
import Photos
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum MediaPickerScope: String, CaseIterable, Identifiable, Sendable {
    case all = "照片与视频"
    case imagesOnly = "仅照片"
    case videosOnly = "仅视频"

    var id: String { rawValue }
}

/// 微信风格自定义相册多选页：
/// - 4 列网格 + 右上角序号多选（单次最多 9 项）+ 视频左下角时长；
/// - 支持点击预览大图/播放视频、勾选「原图」、以及「部分照片」授权时的底部引导条；
/// - 选好后点击底部「发送 (N)」才导出并统一发送，同时携带 `PHAsset.localIdentifier` 供防重台账记录。
struct WeChatMediaPicker: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    let initialScope: MediaPickerScope
    let onSend: ([PreparedOutgoingMedia]) -> Void

    @State private var scope: MediaPickerScope
    @State private var authStatus: PHAuthorizationStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
    @State private var assets: [PHAsset] = []
    @State private var selection = MediaSelectionState(maxCount: 9)
    @State private var sendOriginal = false
    @State private var estimatedOriginalBytes: Int64 = 0
    @State private var isExporting = false
    @State private var exportProgressText: String?
    @State private var toastMessage: String?
    @State private var errorMessage: String?
    @State private var showLimitedMenu = false
    @State private var previewSession: MediaPreviewSession?
    @State private var libraryObserver: PhotoLibraryChangeToken?

    private let imageManager = PHCachingImageManager()
    private let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 4)

    init(initialScope: MediaPickerScope, onSend: @escaping ([PreparedOutgoingMedia]) -> Void) {
        self.initialScope = initialScope
        self.onSend = onSend
        self._scope = State(initialValue: initialScope)
    }

    private var selectedAssets: [PHAsset] {
        let lookup = Dictionary(uniqueKeysWithValues: assets.map { ($0.localIdentifier, $0) })
        return selection.orderedIDs.compactMap { lookup[$0] }
    }

    private var hasSelectedImage: Bool {
        selectedAssets.contains { $0.mediaType == .image }
    }

    private var navigationTitleText: String {
        if authStatus == .limited && scope == .all {
            return "可访问的照片"
        }
        switch scope {
        case .all: return "所有照片"
        case .imagesOnly: return "照片"
        case .videosOnly: return "视频"
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                contentBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if authStatus == .limited {
                    limitedAccessBanner
                }

                if authStatus == .authorized || authStatus == .limited {
                    bottomToolbar
                }
            }
            .background(EasyChatTheme.background(scheme))
            .navigationBarTitleDisplayMode(.inline)
            .overlay(alignment: .top) {
                StatusToastOverlay(message: $toastMessage).fixedSize(horizontal: false, vertical: true)
            }
            .overlay {
                if isExporting {
                    exportingOverlay
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.body.weight(.medium))
                    }
                    .disabled(isExporting)
                    .accessibilityLabel("关闭相册")
                }
                ToolbarItem(placement: .principal) {
                    Menu {
                        ForEach(MediaPickerScope.allCases) { option in
                            Button {
                                if scope != option {
                                    scope = option
                                    reloadAssets()
                                }
                            } label: {
                                if scope == option {
                                    Label(option.rawValue, systemImage: "checkmark")
                                } else {
                                    Text(option.rawValue)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(navigationTitleText)
                                .font(.headline)
                                .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                            Image(systemName: "chevron.down.circle.fill")
                                .font(.caption)
                                .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                        }
                    }
                    .disabled(isExporting)
                }
            }
            .confirmationDialog("管理可访问的照片", isPresented: $showLimitedMenu, titleVisibility: .visible) {
                Button("选择更多照片") {
                    presentLimitedPicker()
                }
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    Button("前往系统设置") {
                        UIApplication.shared.open(url)
                    }
                }
                Button("取消", role: .cancel) {}
            }
            .alert("无法发送", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .fullScreenCover(item: $previewSession) { session in
                WeChatMediaPreviewSheet(
                    assets: session.assets,
                    initialIndex: session.initialIndex,
                    selection: $selection,
                    sendOriginal: $sendOriginal,
                    estimatedOriginalBytes: estimatedOriginalBytes,
                    onLimitExceeded: { toastMessage = "一次最多选择 \(selection.maxCount) 项" },
                    onConfirmSend: {
                        previewSession = nil
                        Task { await exportAndSend() }
                    }
                )
            }
        }
        .interactiveDismissDisabled(isExporting)
        .task {
            await requestAccessAndLoad()
        }
        .onDisappear {
            libraryObserver = nil
        }
        .onChange(of: selection.orderedIDs) { _, _ in
            refreshOriginalEstimate()
        }
        .onChange(of: sendOriginal) { _, _ in
            refreshOriginalEstimate()
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        switch authStatus {
        case .authorized, .limited:
            if assets.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: scope == .videosOnly ? "video.slash" : "photo.on.rectangle.angled")
                        .font(.system(size: 40))
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    Text(scope == .videosOnly ? "暂无可选视频" : "暂无可选照片或视频")
                        .font(.subheadline)
                        .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    if authStatus == .limited {
                        Button("选择更多照片") {
                            presentLimitedPicker()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(EasyChatTheme.primary(scheme))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: gridColumns, spacing: 2) {
                        ForEach(Array(assets.enumerated()), id: \.element.localIdentifier) { index, asset in
                            AssetGridCell(
                                asset: asset,
                                imageManager: imageManager,
                                orderIndex: selection.orderIndex(for: asset.localIdentifier),
                                onToggle: { toggleSelection(asset) },
                                onOpenPreview: {
                                    previewSession = MediaPreviewSession(assets: assets, initialIndex: index)
                                }
                            )
                        }
                    }
                    .padding(.bottom, 8)
                }
            }

        case .notDetermined:
            VStack(spacing: 12) {
                ProgressView()
                Text("正在请求相册访问权限…")
                    .font(.subheadline)
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
            }

        case .denied, .restricted:
            VStack(spacing: 14) {
                Image(systemName: "photo.badge.exclamationmark")
                    .font(.system(size: 42))
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                Text("未开启相册访问权限")
                    .font(.headline)
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                Text(authStatus == .denied
                     ? "请在系统设置中允许轻聊访问照片，以支持多选、预览和原图发送。"
                     : "当前设备限制了相册访问权限。")
                    .font(.subheadline)
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                if authStatus == .denied, let url = URL(string: UIApplication.openSettingsURLString) {
                    Button("前往系统设置") {
                        UIApplication.shared.open(url)
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(EasyChatTheme.onPrimaryContainer(scheme))
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(EasyChatTheme.primaryContainer(scheme), in: Capsule())
                }
            }

        @unknown default:
            EmptyView()
        }
    }

    private var limitedAccessBanner: some View {
        Button {
            showLimitedMenu = true
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "info.circle")
                    .font(.body)
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                Text("你已设置轻聊只能访问相册部分照片，点击可添加更多照片或前往设置")
                    .font(.caption)
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(EasyChatTheme.textSecondary(scheme))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(EasyChatTheme.surfaceHigh(scheme))
        }
        .buttonStyle(.plain)
    }

    private var bottomToolbar: some View {
        VStack(spacing: 0) {
            Divider().overlay(EasyChatTheme.outline(scheme))
            HStack(spacing: 12) {
                Button {
                    let chosen = selectedAssets
                    guard !chosen.isEmpty else { return }
                    previewSession = MediaPreviewSession(assets: chosen, initialIndex: 0)
                } label: {
                    Text(selection.isEmpty ? "预览" : "预览 (\(selection.count))")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(
                            selection.isEmpty
                                ? EasyChatTheme.textSecondary(scheme).opacity(0.5)
                                : EasyChatTheme.textPrimary(scheme)
                        )
                        .frame(minHeight: 40)
                }
                .buttonStyle(.plain)
                .disabled(selection.isEmpty || isExporting)

                Spacer()

                if scope != .videosOnly {
                    Button {
                        sendOriginal.toggle()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: sendOriginal ? "checkmark.circle.fill" : "circle")
                                .font(.body)
                                .foregroundStyle(
                                    sendOriginal
                                        ? EasyChatTheme.primary(scheme)
                                        : EasyChatTheme.textSecondary(scheme)
                                )
                            if sendOriginal && hasSelectedImage && estimatedOriginalBytes > 0 {
                                Text("原图 (\(formatByteSize(estimatedOriginalBytes)))")
                                    .font(.subheadline)
                                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                                    .monospacedDigit()
                            } else {
                                Text("原图")
                                    .font(.subheadline)
                                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
                            }
                        }
                        .frame(minHeight: 40)
                    }
                    .buttonStyle(.plain)
                    .disabled(isExporting)
                }

                Spacer()

                Button {
                    Task { await exportAndSend() }
                } label: {
                    Text(selection.isEmpty ? "发送" : "发送 (\(selection.count))")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(
                            selection.isEmpty
                                ? EasyChatTheme.textSecondary(scheme)
                                : EasyChatTheme.onPrimaryContainer(scheme)
                        )
                        .padding(.horizontal, 16)
                        .frame(minWidth: 76, minHeight: 36)
                        .background(
                            selection.isEmpty
                                ? EasyChatTheme.surfaceHigh(scheme)
                                : EasyChatTheme.primaryContainer(scheme),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                }
                .buttonStyle(.plain)
                .disabled(selection.isEmpty || isExporting)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(EasyChatTheme.surfaceLow(scheme))
        }
    }

    private var exportingOverlay: some View {
        ZStack {
            Color.black.opacity(0.32).ignoresSafeArea()
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                Text(exportProgressText ?? "正在准备媒体…")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(EasyChatTheme.textPrimary(scheme))
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 18)
            .background(EasyChatTheme.card(scheme), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func toggleSelection(_ asset: PHAsset) {
        if !selection.toggle(asset.localIdentifier) {
            toastMessage = "一次最多选择 \(selection.maxCount) 项"
        }
    }

    private func requestAccessAndLoad() async {
        let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if current == .notDetermined {
            authStatus = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        } else {
            authStatus = current
        }
        if authStatus == .authorized || authStatus == .limited {
            reloadAssets()
            installLibraryObserver()
        }
    }

    private func installLibraryObserver() {
        guard libraryObserver == nil else { return }
        libraryObserver = PhotoLibraryChangeToken {
            Task { @MainActor in
                authStatus = PHPhotoLibrary.authorizationStatus(for: .readWrite)
                reloadAssets()
            }
        }
    }

    private func reloadAssets() {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        switch scope {
        case .all:
            options.predicate = NSPredicate(
                format: "mediaType == %d OR mediaType == %d",
                PHAssetMediaType.image.rawValue,
                PHAssetMediaType.video.rawValue
            )
        case .imagesOnly:
            options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
        case .videosOnly:
            options.predicate = NSPredicate(format: "mediaType == %d", PHAssetMediaType.video.rawValue)
        }
        let fetched = PHAsset.fetchAssets(with: options)
        var list: [PHAsset] = []
        list.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in
            list.append(asset)
        }
        assets = list
        selection.prune(keeping: Set(list.map(\.localIdentifier)))
    }

    private func refreshOriginalEstimate() {
        guard sendOriginal else {
            estimatedOriginalBytes = 0
            return
        }
        let ids = selection.orderedIDs
        guard !ids.isEmpty else {
            estimatedOriginalBytes = 0
            return
        }
        Task {
            let total = await PhotoKitExporter.estimateImageOriginalBytes(localIdentifiers: ids)
            if selection.orderedIDs == ids && sendOriginal {
                estimatedOriginalBytes = total
            }
        }
    }

    private func presentLimitedPicker() {
        guard let presenter = Self.topViewController() else { return }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: presenter)
    }

    private func exportAndSend() async {
        let chosen = selectedAssets
        guard !chosen.isEmpty, !isExporting else { return }
        isExporting = true
        defer {
            isExporting = false
            exportProgressText = nil
        }

        let ids = chosen.map(\.localIdentifier)
        let original = sendOriginal
        var prepared: [PreparedOutgoingMedia] = []
        var failedReasons: [String] = []

        for (idx, id) in ids.enumerated() {
            exportProgressText = ids.count > 1
                ? "正在准备第 \(idx + 1)/\(ids.count) 项…"
                : "正在准备媒体…"
            do {
                let item = try await PhotoKitExporter.exportAsset(
                    localIdentifier: id,
                    sendOriginalImage: original
                )
                prepared.append(item)
            } catch MediaQuotaError.quotaExceeded(let kind, _, let limit) {
                let label = kind == .video ? "视频" : "图片"
                failedReasons.append("第 \(idx + 1) 项\(label)超出上限（最大 \(formatByteSize(limit))）")
            } catch {
                failedReasons.append("第 \(idx + 1) 项导出失败：\(error.localizedDescription)")
            }
        }

        guard !prepared.isEmpty else {
            errorMessage = failedReasons.joined(separator: "\n")
            return
        }

        onSend(prepared)
        dismiss()
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let root = scenes
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)?
            .rootViewController
        var current = root
        while let presented = current?.presentedViewController {
            current = presented
        }
        return current
    }
}

// MARK: - 单格缩略图

private struct AssetGridCell: View {
    @Environment(\.colorScheme) private var scheme
    let asset: PHAsset
    let imageManager: PHCachingImageManager
    let orderIndex: Int?
    let onToggle: () -> Void
    let onOpenPreview: () -> Void

    @State private var thumbnail: UIImage?
    @State private var requestID: PHImageRequestID = PHInvalidImageRequestID

    var body: some View {
        ZStack {
            Color.clear
                .aspectRatio(1, contentMode: .fill)
                .overlay {
                    if let thumbnail {
                        Image(uiImage: thumbnail)
                            .resizable()
                            .scaledToFill()
                    } else {
                        EasyChatTheme.surfaceHigh(scheme)
                    }
                }
                .clipped()
                .contentShape(Rectangle())
                .onTapGesture(perform: onOpenPreview)

            if orderIndex != nil {
                Color.black.opacity(0.24)
                    .allowsHitTesting(false)
            }

            if asset.mediaType == .video {
                VStack {
                    Spacer()
                    HStack(spacing: 4) {
                        Image(systemName: "video.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text(MediaSendPreparer.formatVideoDuration(asset.duration))
                            .font(.caption2.weight(.semibold).monospacedDigit())
                        Spacer()
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(
                        LinearGradient(
                            colors: [.clear, .black.opacity(0.62)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                }
                .allowsHitTesting(false)
            }

            VStack {
                HStack {
                    Spacer()
                    Button(action: onToggle) {
                        ZStack {
                            if let orderIndex {
                                Circle()
                                    .fill(EasyChatTheme.primary(scheme))
                                    .frame(width: 24, height: 24)
                                Text("\(orderIndex)")
                                    .font(.caption2.weight(.bold).monospacedDigit())
                                    .foregroundStyle(.white)
                            } else {
                                Circle()
                                    .fill(Color.black.opacity(0.28))
                                    .frame(width: 24, height: 24)
                                    .overlay(
                                        Circle().stroke(Color.white.opacity(0.92), lineWidth: 1.6)
                                    )
                            }
                        }
                        .frame(width: 40, height: 40, alignment: .topTrailing)
                        .padding(.top, 5)
                        .padding(.trailing, 5)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(orderIndex != nil ? "取消选择" : "选择此项")
                }
                Spacer()
            }
        }
        .clipped()
        .onAppear { loadThumbnail() }
        .onDisappear {
            if requestID != PHInvalidImageRequestID {
                imageManager.cancelImageRequest(requestID)
                requestID = PHInvalidImageRequestID
            }
        }
    }

    private func loadThumbnail() {
        let localID = asset.localIdentifier
        requestID = PhotoKitThumbnailLoader.requestThumbnail(
            manager: imageManager,
            asset: asset,
            targetSize: CGSize(width: 260, height: 260)
        ) { image in
            Task { @MainActor in
                if asset.localIdentifier == localID, let image {
                    thumbnail = image
                }
            }
        }
    }
}

// MARK: - 选图全屏预览页（左右滑看大图/播视频、勾选/取消、原图与发送）

private struct MediaPreviewSession: Identifiable {
    let id = UUID()
    let assets: [PHAsset]
    let initialIndex: Int
}

private struct WeChatMediaPreviewSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    let assets: [PHAsset]
    @State private var currentIndex: Int
    @Binding var selection: MediaSelectionState
    @Binding var sendOriginal: Bool
    let estimatedOriginalBytes: Int64
    let onLimitExceeded: () -> Void
    let onConfirmSend: () -> Void

    init(
        assets: [PHAsset],
        initialIndex: Int,
        selection: Binding<MediaSelectionState>,
        sendOriginal: Binding<Bool>,
        estimatedOriginalBytes: Int64,
        onLimitExceeded: @escaping () -> Void,
        onConfirmSend: @escaping () -> Void
    ) {
        self.assets = assets
        self._currentIndex = State(initialValue: min(max(0, initialIndex), max(0, assets.count - 1)))
        self._selection = selection
        self._sendOriginal = sendOriginal
        self.estimatedOriginalBytes = estimatedOriginalBytes
        self.onLimitExceeded = onLimitExceeded
        self.onConfirmSend = onConfirmSend
    }

    private var currentAsset: PHAsset? {
        guard assets.indices.contains(currentIndex) else { return nil }
        return assets[currentIndex]
    }

    private var currentOrder: Int? {
        currentAsset.flatMap { selection.orderIndex(for: $0.localIdentifier) }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TabView(selection: $currentIndex) {
                ForEach(Array(assets.enumerated()), id: \.element.localIdentifier) { idx, asset in
                    AssetFullPreviewItem(asset: asset, isActive: idx == currentIndex)
                        .tag(idx)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            VStack(spacing: 0) {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(Color.black.opacity(0.42), in: Circle())
                    }

                    Spacer()

                    Text("\(currentIndex + 1) / \(max(1, assets.count))")
                        .font(.subheadline.weight(.medium).monospacedDigit())
                        .foregroundStyle(.white)

                    Spacer()

                    if let asset = currentAsset {
                        Button {
                            if !selection.toggle(asset.localIdentifier) {
                                onLimitExceeded()
                            }
                        } label: {
                            HStack(spacing: 6) {
                                ZStack {
                                    if let order = currentOrder {
                                        Circle()
                                            .fill(EasyChatTheme.primary(scheme))
                                            .frame(width: 24, height: 24)
                                        Text("\(order)")
                                            .font(.caption2.weight(.bold).monospacedDigit())
                                            .foregroundStyle(.white)
                                    } else {
                                        Circle()
                                            .stroke(Color.white, lineWidth: 1.6)
                                            .frame(width: 24, height: 24)
                                    }
                                }
                                Text("选择")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.white)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.black.opacity(0.42), in: Capsule())
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)

                Spacer()

                HStack(spacing: 12) {
                    Button {
                        sendOriginal.toggle()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: sendOriginal ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(sendOriginal ? EasyChatTheme.primary(scheme) : .white.opacity(0.85))
                            if sendOriginal && estimatedOriginalBytes > 0 {
                                Text("原图 (\(formatByteSize(estimatedOriginalBytes)))")
                                    .monospacedDigit()
                            } else {
                                Text("原图")
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        if selection.isEmpty, let asset = currentAsset {
                            _ = selection.toggle(asset.localIdentifier)
                        }
                        onConfirmSend()
                    } label: {
                        Text(selection.isEmpty ? "发送" : "发送 (\(selection.count))")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(EasyChatTheme.onPrimaryContainer(scheme))
                            .padding(.horizontal, 18)
                            .frame(minHeight: 38)
                            .background(EasyChatTheme.primaryContainer(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(Color.black.opacity(0.68))
            }
        }
    }
}

private struct AssetFullPreviewItem: View {
    let asset: PHAsset
    let isActive: Bool

    @State private var fullImage: UIImage?
    @State private var player: AVPlayer?
    @State private var isLoading = true

    var body: some View {
        ZStack {
            if asset.mediaType == .video {
                if let player {
                    VideoPlayer(player: player)
                        .padding(.vertical, 68)
                } else if let fullImage {
                    Image(uiImage: fullImage)
                        .resizable()
                        .scaledToFit()
                }
            } else if let fullImage {
                Image(uiImage: fullImage)
                    .resizable()
                    .scaledToFit()
            }

            if isLoading && fullImage == nil && player == nil {
                ProgressView().tint(.white)
            }
        }
        .task(id: asset.localIdentifier) {
            await loadPreview()
        }
        .onChange(of: isActive) { _, active in
            if !active {
                player?.pause()
            }
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }

    private func loadPreview() async {
        isLoading = true
        defer { isLoading = false }
        let localID = asset.localIdentifier
        if asset.mediaType == .video {
            if let avAsset = await PhotoKitExporter.loadPreviewAVAsset(localIdentifier: localID)?.value {
                guard !Task.isCancelled else { return }
                let item = AVPlayerItem(asset: avAsset)
                player = AVPlayer(playerItem: item)
                return
            }
        }
        let img = await PhotoKitExporter.loadPreviewImage(localIdentifier: localID)
        if !Task.isCancelled {
            fullImage = img
        }
    }
}

// MARK: - PhotoKit 后台桥接（全部 nonisolated，杜绝 Swift 6 主线程隔离陷阱）

private enum PhotoKitThumbnailLoader {
    nonisolated static func requestThumbnail(
        manager: PHCachingImageManager,
        asset: PHAsset,
        targetSize: CGSize,
        onImage: @escaping @Sendable (UIImage?) -> Void
    ) -> PHImageRequestID {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        return manager.requestImage(
            for: asset,
            targetSize: targetSize,
            contentMode: .aspectFill,
            options: options
        ) { image, _ in
            onImage(image)
        }
    }
}

private final class PhotoLibraryChangeToken: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    private let onChange: @Sendable () -> Void

    init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
        super.init()
        PHPhotoLibrary.shared().register(self)
    }

    deinit {
        PHPhotoLibrary.shared().unregisterChangeObserver(self)
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        onChange()
    }
}

private enum PhotoKitExporter {
    enum ExportError: LocalizedError {
        case assetNotFound
        case unreadableImage
        case unreadableVideo

        var errorDescription: String? {
            switch self {
            case .assetNotFound: return "未在相册中找到该条目"
            case .unreadableImage: return "无法读取相册图片数据"
            case .unreadableVideo: return "无法导出相册视频文件"
            }
        }
    }

    nonisolated static func estimateImageOriginalBytes(localIdentifiers: [String]) async -> Int64 {
        await Task.detached(priority: .utility) {
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: localIdentifiers, options: nil)
            var total: Int64 = 0
            assets.enumerateObjects { asset, _, _ in
                guard asset.mediaType == .image else { return }
                let resources = PHAssetResource.assetResources(for: asset)
                let primary = resources.first(where: { $0.type == .fullSizePhoto || $0.type == .photo }) ?? resources.first
                if let size = primary?.value(forKey: "fileSize") as? NSNumber {
                    total += size.int64Value
                }
            }
            return total
        }.value
    }

    nonisolated static func loadPreviewImage(localIdentifier: String) async -> UIImage? {
        guard let asset = fetchAsset(localIdentifier: localIdentifier) else { return nil }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        let resumed = OSAllocatedUnfairLock(initialState: false)
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 1440, height: 1440),
                contentMode: .aspectFit,
                options: options
            ) { image, info in
                let isDegraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                if isDegraded { return }
                let shouldResume = resumed.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: image)
                }
            }
        }
    }

    struct UncheckedSendableBox<Value>: @unchecked Sendable {
        let value: Value
    }

    nonisolated static func loadPreviewAVAsset(localIdentifier: String) async -> UncheckedSendableBox<AVAsset>? {
        guard let asset = fetchAsset(localIdentifier: localIdentifier) else { return nil }
        let options = PHVideoRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .automatic
        let resumed = OSAllocatedUnfairLock(initialState: false)
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { avAsset, _, _ in
                let shouldResume = resumed.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: avAsset.map { UncheckedSendableBox(value: $0) })
                }
            }
        }
    }

    nonisolated static func exportAsset(
        localIdentifier: String,
        sendOriginalImage: Bool
    ) async throws -> PreparedOutgoingMedia {
        guard let asset = fetchAsset(localIdentifier: localIdentifier) else {
            throw ExportError.assetNotFound
        }
        switch asset.mediaType {
        case .video:
            return try await exportVideo(asset: asset)
        default:
            return try await exportImage(asset: asset, sendOriginal: sendOriginalImage)
        }
    }

    private nonisolated static func fetchAsset(localIdentifier: String) -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject
    }

    private nonisolated static func exportImage(
        asset: PHAsset,
        sendOriginal: Bool
    ) async throws -> PreparedOutgoingMedia {
        let resources = PHAssetResource.assetResources(for: asset)
        let originalFileName = resources.first(where: { $0.type == .fullSizePhoto || $0.type == .photo })?.originalFilename
            ?? resources.first?.originalFilename

        let options = PHImageRequestOptions()
        options.isNetworkAccessAllowed = true
        options.deliveryMode = .highQualityFormat
        options.version = .current

        let resumed = OSAllocatedUnfairLock(initialState: false)
        let (rawData, uti): (Data, String?) = try await withCheckedThrowingContinuation { continuation in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, dataUTI, _, info in
                let shouldResume = resumed.withLock { flag -> Bool in
                    if flag { return false }
                    flag = true
                    return true
                }
                guard shouldResume else { return }
                if let error = info?[PHImageErrorKey] as? Error {
                    continuation.resume(throwing: error)
                } else if let data, !data.isEmpty {
                    continuation.resume(returning: (data, dataUTI))
                } else {
                    continuation.resume(throwing: ExportError.unreadableImage)
                }
            }
        }

        let contentType = uti.flatMap { UTType($0) }
        let prepared = MediaSendPreparer.prepareImageData(
            rawData: rawData,
            originalFileName: originalFileName,
            contentType: contentType,
            sendOriginal: sendOriginal
        )
        let sizeBytes = Int64(prepared.data.count)
        _ = try validateMediaQuota(kind: .image, sizeBytes: sizeBytes)

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("easychat-pick-img-\(UUID().uuidString)", isDirectory: true)
        let tempURL = tempDir.appendingPathComponent(prepared.fileName)
        do {
            try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
            try prepared.data.write(to: tempURL, options: .atomic)
            let hash = LocalExportLedger.sha256Hex(for: prepared.data)
            return PreparedOutgoingMedia(
                fileURL: tempURL,
                fileName: prepared.fileName,
                mimeType: prepared.mimeType,
                kind: .image,
                sizeBytes: sizeBytes,
                contentSHA256: hash,
                assetLocalIdentifier: asset.localIdentifier,
                sourceBookmarkData: nil,
                cleanupDirectory: tempDir
            )
        } catch {
            try? fm.removeItem(at: tempDir)
            throw error
        }
    }

    private nonisolated static func exportVideo(asset: PHAsset) async throws -> PreparedOutgoingMedia {
        let resources = PHAssetResource.assetResources(for: asset)
        guard let resource = resources.first(where: { $0.type == .fullSizeVideo || $0.type == .video })
            ?? resources.first(where: { $0.type == .pairedVideo }) else {
            throw ExportError.unreadableVideo
        }

        let rawName = (resource.originalFilename as NSString).lastPathComponent
        let extFromName = (rawName as NSString).pathExtension.lowercased()
        let extFromUTI = UTType(resource.uniformTypeIdentifier)?.preferredFilenameExtension?.lowercased()
        let finalExt = !extFromName.isEmpty ? extFromName : (extFromUTI ?? "mp4")
        let finalName = !rawName.isEmpty
            ? (extFromName.isEmpty ? "\(rawName).\(finalExt)" : rawName)
            : "VID-\(Int(Date().timeIntervalSince1970)).\(finalExt)"
        let mimeType = UTType(filenameExtension: finalExt)?.preferredMIMEType ?? "video/mp4"

        let fm = FileManager.default
        let tempDir = fm.temporaryDirectory
            .appendingPathComponent("easychat-pick-vid-\(UUID().uuidString)", isDirectory: true)
        let tempURL = tempDir.appendingPathComponent(finalName)
        try fm.createDirectory(at: tempDir, withIntermediateDirectories: true)

        do {
            let options = PHAssetResourceRequestOptions()
            options.isNetworkAccessAllowed = true
            let resumed = OSAllocatedUnfairLock(initialState: false)
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                PHAssetResourceManager.default().writeData(for: resource, toFile: tempURL, options: options) { error in
                    let shouldResume = resumed.withLock { flag -> Bool in
                        if flag { return false }
                        flag = true
                        return true
                    }
                    guard shouldResume else { return }
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }

            let attrs = try fm.attributesOfItem(atPath: tempURL.path)
            let sizeBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            _ = try validateMediaQuota(kind: .video, sizeBytes: sizeBytes)
            let hash = try LocalExportLedger.sha256Hex(forFileURL: tempURL)

            return PreparedOutgoingMedia(
                fileURL: tempURL,
                fileName: finalName,
                mimeType: mimeType,
                kind: .video,
                sizeBytes: sizeBytes,
                contentSHA256: hash,
                assetLocalIdentifier: asset.localIdentifier,
                sourceBookmarkData: nil,
                cleanupDirectory: tempDir
            )
        } catch {
            try? fm.removeItem(at: tempDir)
            throw error
        }
    }
}
