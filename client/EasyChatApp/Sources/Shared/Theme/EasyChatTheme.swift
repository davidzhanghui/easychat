import SwiftUI

/// Stitch `DESIGN.md` 设计系统（暖亚麻 Warm Linen / 赤陶橙 Terracotta / 鼠尾草绿 Sage，明暗双主题）。
public enum EasyChatTheme {
    // MARK: - 语义颜色（自动跟随系统明暗或 App 内切换）

    public static func background(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x131411) : Color(hex: 0xFCF9F4)
    }

    public static func surfaceLow(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x1C1C19) : Color(hex: 0xF6F3EE)
    }

    public static func surface(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x20201D) : Color(hex: 0xF0EDE9)
    }

    public static func surfaceHigh(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x2A2A27) : Color(hex: 0xEBE8E3)
    }

    public static func card(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x1C1C19) : Color(hex: 0xFFFFFF)
    }

    public static func primary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xFFB59D) : Color(hex: 0x9B2F00)
    }

    public static func primaryContainer(_ scheme: ColorScheme) -> Color {
        Color(hex: 0xC2410C)
    }

    public static func onPrimaryContainer(_ scheme: ColorScheme) -> Color {
        Color(hex: 0xFFECE7)
    }

    public static func sage(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xA0D663) : Color(hex: 0x3E6A00)
    }

    public static func sageContainer(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x2F4C0C) : Color(hex: 0xE7F6D2)
    }

    public static func textPrimary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xE5E2DD) : Color(hex: 0x1C1C19)
    }

    public static func textSecondary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xE1BFB5) : Color(hex: 0x59413A)
    }

    public static func outline(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x3B3833) : Color(hex: 0xE6DFD5)
    }

    public static func danger(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xFFB4AB) : Color(hex: 0xBA1A1A)
    }

    public static func dangerContainer(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x4A1111) : Color(hex: 0xFFDAD6)
    }

    // MARK: - 圆角与尺寸

    public static let bubbleRadius: CGFloat = 16
    public static let cardRadius: CGFloat = 16
    public static let sheetRadius: CGFloat = 24
}

public extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

/// 鼠尾草绿本地隐私状态胶囊（如「云端 0 B · 签收即销毁」）。
public struct LocalStatusPill: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    var icon: String = "checkmark.shield.fill"

    public init(_ text: String, icon: String = "checkmark.shield.fill") {
        self.text = text
        self.icon = icon
    }

    public var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
            Text(text)
                .font(.caption.weight(.medium))
                .monospacedDigit()
        }
        .foregroundStyle(EasyChatTheme.sage(scheme))
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(EasyChatTheme.sageContainer(scheme), in: Capsule())
    }
}

/// 暖亚麻单字头像圆片。
public struct AvatarBadge: View {
    @Environment(\.colorScheme) private var scheme
    let name: String
    var size: CGFloat = 40

    public init(name: String, size: CGFloat = 40) {
        self.name = name
        self.size = size
    }

    public var body: some View {
        let initial = String(name.prefix(1))
        let palette: [Color] = [
            Color(hex: 0xC2410C),
            Color(hex: 0x4D7C0F),
            Color(hex: 0x0F6E6E),
            Color(hex: 0x8D5524),
            Color(hex: 0x3B5998),
        ]
        let hash = abs(name.unicodeScalars.reduce(0) { $0 + Int($1.value) })
        let bg = palette[hash % palette.count]

        ZStack {
            Circle()
                .fill(bg.opacity(scheme == .dark ? 0.85 : 0.9))
            Text(initial.isEmpty ? "聊" : initial)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: size, height: size)
    }
}
