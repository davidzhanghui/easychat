import AVFoundation
import EasyChatDomain
import Foundation
import SwiftUI
import Vision

#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// 从本地图片字节流中识别二维码并提取 `EC-XXXX-XXXX` 配对连接码。
public enum QRImageDecoder {
    public static func decodeFirstCode(from imageData: Data) -> String? {
        #if os(iOS)
        guard let image = UIImage(data: imageData), let cgImage = image.cgImage else {
            return nil
        }
        #else
        guard let image = NSImage(data: imageData),
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return nil
        }
        #endif
        return decodeFirstCode(from: cgImage)
    }

    public static func decodeFirstCode(from cgImage: CGImage) -> String? {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        let payloads = (request.results ?? []).compactMap(\.payloadStringValue)
        for text in payloads {
            if let code = PairingCodeParser.extractCode(from: text) {
                return code
            }
        }
        return nil
    }
}

/// 跨平台实时摄像头扫描配对二维码弹窗（iOS & macOS）。
public struct CameraQRScannerSheet: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss

    let onScanned: (String) -> Void
    @State private var statusMessage: String = "将对方二维码放入取景框内"
    @State private var hasReported = false

    public init(onScanned: @escaping (String) -> Void) {
        self.onScanned = onScanned
    }

    public var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                #if os(iOS)
                IOSQRScannerRepresentable(
                    onCode: handleCode,
                    onStatus: { statusMessage = $0 }
                )
                .ignoresSafeArea()
                #else
                MacOSQRScannerRepresentable(
                    onCode: handleCode,
                    onStatus: { statusMessage = $0 }
                )
                #endif

                VStack {
                    Spacer()
                    RoundedRectangle(cornerRadius: 20)
                        .stroke(EasyChatTheme.primaryContainer(scheme), lineWidth: 3)
                        .frame(width: 240, height: 240)
                        .shadow(color: .black.opacity(0.45), radius: 12)
                        .accessibilityHidden(true)
                    Spacer()
                    Text(verbatim: L(statusMessage, locale: locale))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.68), in: Capsule())
                        .padding(.horizontal, 20)
                        .padding(.bottom, 28)
                }
            }
            .navigationTitle("扫描配对二维码")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 460)
        #endif
    }

    private func handleCode(_ raw: String) {
        guard !hasReported else { return }
        guard let code = PairingCodeParser.extractCode(from: raw) else {
            statusMessage = "未检测到有效的 EasyChat 连接码（EC-XXXX-XXXX）"
            return
        }
        hasReported = true
        onScanned(code)
        dismiss()
    }
}

#if os(iOS)
private struct IOSQRScannerRepresentable: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onStatus: (String) -> Void

    func makeUIViewController(context: Context) -> IOSQRScannerViewController {
        let vc = IOSQRScannerViewController()
        vc.onCode = onCode
        vc.onStatus = onStatus
        return vc
    }

    func updateUIViewController(_ uiViewController: IOSQRScannerViewController, context: Context) {}
}

@MainActor
private final class IOSQRScannerViewController: UIViewController, @preconcurrency AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    var onStatus: ((String) -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.easychat.qr.ios")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var configured = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        previewLayer = layer
        requestPermissionAndConfigure()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        let cap = session
        sessionQueue.async {
            if cap.isRunning {
                cap.stopRunning()
            }
        }
    }

    private func requestPermissionAndConfigure() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.configureSession()
                    } else {
                        self?.onStatus?("请在系统设置中允许轻聊访问摄像头，或改为从图片识别 / 手动输入")
                    }
                }
            }
        default:
            onStatus?("未获得摄像头权限，可点击「从图片识别」或手动输入连接码")
        }
    }

    private func configureSession() {
        guard !configured else { return }
        configured = true
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            onStatus?("当前设备无可用摄像头（如模拟器），请点击「从图片识别」或手动输入")
            return
        }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            onStatus?("无法初始化二维码识别器")
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]

        let cap = session
        sessionQueue.async {
            cap.startRunning()
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let value = readable.stringValue else {
            return
        }
        let cap = session
        sessionQueue.async {
            if cap.isRunning {
                cap.stopRunning()
            }
        }
        onCode?(value)
    }
}
#else
private struct MacOSQRScannerRepresentable: NSViewRepresentable {
    let onCode: (String) -> Void
    let onStatus: (String) -> Void

    func makeNSView(context: Context) -> MacOSQRScannerView {
        let view = MacOSQRScannerView()
        view.onCode = onCode
        view.onStatus = onStatus
        view.startIfAllowed()
        return view
    }

    func updateNSView(_ nsView: MacOSQRScannerView, context: Context) {}

    static func dismantleNSView(_ nsView: MacOSQRScannerView, coordinator: ()) {
        nsView.stop()
    }
}

private final class MacOSFrameProcessor: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let onDetected: @Sendable (String) -> Void
    private var lastScanTime: TimeInterval = 0

    init(onDetected: @Sendable @escaping (String) -> Void) {
        self.onDetected = onDetected
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let now = Date().timeIntervalSinceReferenceDate
        guard now - lastScanTime > 0.25 else { return }
        lastScanTime = now

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
        try? handler.perform([request])
        for result in request.results ?? [] {
            if let value = result.payloadStringValue,
               let code = PairingCodeParser.extractCode(from: value) {
                onDetected(code)
                return
            }
        }
    }
}

@MainActor
private final class MacOSQRScannerView: NSView {
    var onCode: ((String) -> Void)?
    var onStatus: ((String) -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.easychat.qr.macos")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var processor: MacOSFrameProcessor?
    private var configured = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = bounds
        layer?.addSublayer(preview)
        previewLayer = preview
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        previewLayer?.frame = bounds
    }

    func startIfAllowed() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    if granted {
                        self?.configureSession()
                    } else {
                        self?.onStatus?("请在系统设置中允许轻聊访问摄像头，或改为从图片识别 / 手动输入")
                    }
                }
            }
        default:
            onStatus?("未获得摄像头权限，可点击「从图片识别」或手动输入连接码")
        }
    }

    func stop() {
        let cap = session
        sessionQueue.async {
            if cap.isRunning {
                cap.stopRunning()
            }
        }
    }

    private func configureSession() {
        guard !configured else { return }
        configured = true
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            onStatus?("当前 Mac 无可用摄像头，请点击「从图片识别」或手动输入连接码")
            return
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        let proc = MacOSFrameProcessor { [weak self] code in
            DispatchQueue.main.async {
                self?.stop()
                self?.onCode?(code)
            }
        }
        self.processor = proc
        output.setSampleBufferDelegate(proc, queue: sessionQueue)
        guard session.canAddOutput(output) else {
            onStatus?("无法初始化摄像头帧识别器")
            return
        }
        session.addOutput(output)

        let cap = session
        sessionQueue.async {
            cap.startRunning()
        }
    }
}
#endif
