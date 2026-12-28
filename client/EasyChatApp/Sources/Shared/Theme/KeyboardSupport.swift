import SwiftUI

#if os(iOS)
import UIKit
#endif

/// 跨平台主动收起软键盘工具（macOS 为空实现）。
@MainActor
public func dismissKeyboard() {
    #if os(iOS)
    UIApplication.shared.sendAction(
        #selector(UIResponder.resignFirstResponder),
        to: nil,
        from: nil,
        for: nil
    )
    #endif
}

public extension View {
    /// 在 iOS 系统软键盘上方添加一键「收起」按钮，避免无输入内容时无法关闭键盘。
    @ViewBuilder
    func keyboardDismissToolbar() -> some View {
        #if os(iOS)
        self.toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button {
                    dismissKeyboard()
                } label: {
                    Label("收起", systemImage: "keyboard.chevron.compact.down")
                        .font(.subheadline)
                }
            }
        }
        #else
        self
        #endif
    }
}
