import AVFoundation
import SwiftUI

struct HoldToTalk: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var scheme
    let store: AppStore
    let send: () -> Void

    @GestureState private var touching = false
    @State private var started: Date?
    @State private var cancelling = false
    @State private var attempted = false
    @State private var showPermissionAlert = false

    private var title: String {
        if started == nil { return "按住说话" }
        return cancelling ? "松开取消" : "松开发送"
    }

    var body: some View {
        Text(title)
            .font(.body.weight(.medium))
            .frame(maxWidth: .infinity, minHeight: 40)
            .background(started == nil ? .clear : EasyChatTheme.surfaceHigh(scheme), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .overlay(alignment: .top) {
                if started != nil {
                    Label(cancelling ? "松开取消发送" : "上滑取消  \(Int(store.voiceRecorder.recordingDuration)) 秒",
                          systemImage: cancelling ? "xmark.circle.fill" : "waveform")
                        .font(.subheadline.weight(.medium).monospacedDigit())
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .foregroundStyle(cancelling ? EasyChatTheme.onDangerContainer(scheme) : EasyChatTheme.onPrimaryContainer(scheme))
                        .background(cancelling ? EasyChatTheme.dangerContainer(scheme) : EasyChatTheme.primaryContainer(scheme), in: Capsule())
                        .fixedSize()
                        .offset(y: -62)
                        .allowsHitTesting(false)
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .updating($touching) { _, state, _ in state = true }
                    .onChanged { value in
                        if !attempted {
                            attempted = true
                            begin()
                        }
                        cancelling = value.translation.height <= VoiceRelease.cancelThreshold
                    }
                    .onEnded { value in finish(translation: value.translation.height) }
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(started == nil ? "开始录音" : "停止并发送语音")
            .accessibilityAction {
                if started == nil { begin() } else { finish(translation: 0) }
            }
            .accessibilityAction(named: "取消录音") { cancel() }
            .task {
                if AVAudioApplication.shared.recordPermission == .undetermined {
                    let granted = await AVAudioApplication.requestRecordPermission()
                    if !Task.isCancelled { showPermissionAlert = !granted }
                }
            }
            .alert("无法使用麦克风", isPresented: $showPermissionAlert) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text("请在系统设置中允许轻聊使用麦克风。")
            }
            .onChange(of: touching) { _, down in
                // 系统取消手势时不会调用 onEnded，不能让录音在后台继续。
                if !down {
                    attempted = false
                    cancel()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { cancel() }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { _ in
                cancel()
            }
            .onDisappear { cancel() }
    }

    private func begin() {
        guard scenePhase == .active, !store.voiceRecorder.isRecording else { return }
        cancelling = false
        guard AVAudioApplication.shared.recordPermission == .granted else {
            showPermissionAlert = AVAudioApplication.shared.recordPermission == .denied
            return
        }
        do {
            try store.voiceRecorder.startRecording()
            started = Date()
        } catch {
            store.errorBanner = "无法启动录音：\(error.localizedDescription)"
        }
    }

    private func finish(translation: CGFloat) {
        guard let started else { return }
        switch VoiceRelease(translation: translation, duration: Date().timeIntervalSince(started)) {
        case .cancel: cancel()
        case .tooShort:
            cancel()
            store.errorBanner = "说话时间太短，请按住再试一次。"
        case .send:
            self.started = nil
            cancelling = false
            send()
        }
    }

    private func cancel() {
        guard started != nil else { return }
        started = nil
        cancelling = false
        store.voiceRecorder.cancelRecording()
    }
}
