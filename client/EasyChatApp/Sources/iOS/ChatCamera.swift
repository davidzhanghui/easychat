import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 用户在系统相机确认后才交给聊天页处理，不自动写入相册。
struct ChatCamera: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    let captured: (UIImage?, URL?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier, UTType.movie.identifier]
        picker.videoQuality = .typeHigh
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let camera: ChatCamera
        init(_ camera: ChatCamera) { self.camera = camera }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            camera.dismiss()
        }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            camera.captured(info[.originalImage] as? UIImage, info[.mediaURL] as? URL)
            camera.dismiss()
        }
    }
}
