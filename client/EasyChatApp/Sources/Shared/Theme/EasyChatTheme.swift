import SwiftUI

/// Stitch `DESIGN.md` 设计系统（暖亚麻 Warm Linen / 赤陶橙 Terracotta / 鼠尾草绿 Sage，明暗双主题）。
public enum EasyChatTheme {
    // MARK: - 语义颜色（自动跟随系统明暗或 App 内切换）

    public static func background(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x131411) : Color(hex: 0xFCF9F4)
    }

    public static func surfaceLowest(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x0E0E0C) : Color(hex: 0xFFFFFF)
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

    public static func surfaceHighest(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x353532) : Color(hex: 0xE5E2DD)
    }

    public static func card(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x1C1C19) : Color(hex: 0xFFFFFF)
    }

    public static func primary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xFFB59D) : Color(hex: 0x9B2F00)
    }

    public static func onPrimary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x5D1800) : Color(hex: 0xFFFFFF)
    }

    public static func primaryContainer(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xFFB59D) : Color(hex: 0xA83300)
    }

    public static func onPrimaryContainer(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x5D1800) : Color(hex: 0xFFFFFF)
    }

    /// 品牌强调赤陶色（用于品牌徽章、未读角标等稳定识别元素）。
    public static func brandTerracotta(_ scheme: ColorScheme) -> Color {
        Color(hex: 0xC2410C)
    }

    public static func sage(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xA0D663) : Color(hex: 0x3E6A00)
    }

    public static func sageContainer(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x2F4C0C) : Color(hex: 0xCBEF9A)
    }

    public static func onSageContainer(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xBDF57D) : Color(hex: 0x2D4F00)
    }

    public static func tertiary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xADC6FF) : Color(hex: 0x0051AF)
    }

    public static func textPrimary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xE5E2DD) : Color(hex: 0x1C1C19)
    }

    public static func textSecondary(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xC9B5AE) : Color(hex: 0x59413A)
    }

    public static func outline(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(hex: 0x59413A).opacity(0.55)
            : Color(hex: 0xE1BFB5).opacity(0.65)
    }

    public static func danger(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xFFB4AB) : Color(hex: 0xBA1A1A)
    }

    public static func dangerContainer(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x541216) : Color(hex: 0xFFDAD6)
    }

    public static func onDangerContainer(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xFFDAD6) : Color(hex: 0x93000A)
    }

    // MARK: - 圆角与尺寸

    public static let bubbleRadius: CGFloat = 16
    public static let bubbleTailRadius: CGFloat = 4
    public static let cardRadius: CGFloat = 16
    public static let sheetRadius: CGFloat = 24
    public static let settingsContentMaxWidth: CGFloat = 640

    public static func bubbleShape(isOutgoing: Bool) -> UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: bubbleRadius,
            bottomLeadingRadius: isOutgoing ? bubbleRadius : bubbleTailRadius,
            bottomTrailingRadius: isOutgoing ? bubbleTailRadius : bubbleRadius,
            topTrailingRadius: bubbleRadius,
            style: .continuous
        )
    }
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
    let content: Text
    var icon: String = "checkmark.shield.fill"
    var compact: Bool = false

    public init(_ text: LocalizedStringKey, icon: String = "checkmark.shield.fill", compact: Bool = false) {
        self.content = Text(text)
        self.icon = icon
        self.compact = compact
    }

    public init(verbatim text: String, icon: String = "checkmark.shield.fill", compact: Bool = false) {
        self.content = Text(verbatim: text)
        self.icon = icon
        self.compact = compact
    }

    public var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption2.weight(.semibold))
            content
                .font((compact ? Font.caption2 : Font.caption).weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(EasyChatTheme.onSageContainer(scheme))
        .padding(.horizontal, compact ? 9 : 11)
        .padding(.vertical, compact ? 4 : 5)
        .background(EasyChatTheme.sageContainer(scheme), in: Capsule())
        .fixedSize(horizontal: true, vertical: true)
    }
}

/// 满足平台触摸热区与无障碍规范的圆形图标按钮。
public struct CircleIconButton: View {
    @Environment(\.colorScheme) private var scheme
    let systemImage: String
    let label: LocalizedStringKey
    var foreground: Color? = nil
    var background: Color? = nil
    let action: () -> Void

    public init(
        systemImage: String,
        label: LocalizedStringKey,
        foreground: Color? = nil,
        background: Color? = nil,
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.label = label
        self.foreground = foreground
        self.background = background
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(foreground ?? EasyChatTheme.textSecondary(scheme))
                #if os(iOS)
                .frame(width: 36, height: 36)
                .background(background ?? EasyChatTheme.surface(scheme), in: Circle())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                #else
                .frame(width: 32, height: 32)
                .background(background ?? EasyChatTheme.surface(scheme), in: Circle())
                .contentShape(Circle())
                #endif
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label))
        .help(Text(label))
    }
}

/// 顶部轻量非阻塞状态提示浮条（3.2 秒自动消退，可点击立即关闭）。
public struct StatusToastOverlay: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var message: String?

    public init(message: Binding<String?>) {
        self._message = message
    }

    public var body: some View {
        VStack {
            if let text = message, !text.isEmpty {
                Button {
                    dismiss()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(EasyChatTheme.onSageContainer(scheme))
                        Text(verbatim: text)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(EasyChatTheme.onSageContainer(scheme))
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(EasyChatTheme.sageContainer(scheme), in: Capsule())
                    .overlay(
                        Capsule()
                            .stroke(EasyChatTheme.sage(scheme).opacity(0.35), lineWidth: 1)
                    )
                    .shadow(color: .black.opacity(scheme == .dark ? 0.35 : 0.10), radius: 10, y: 4)
                }
                .buttonStyle(.plain)
                .padding(.top, 12)
                .padding(.horizontal, 16)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                .accessibilityLabel("状态通知：\(text)")
                .accessibilityHint("轻点可关闭")
                .task(id: text) {
                    try? await Task.sleep(for: .seconds(3.2))
                    if !Task.isCancelled, message == text {
                        dismiss()
                    }
                }
            }
            Spacer()
        }
        .allowsHitTesting(message != nil)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: message)
    }

    private func dismiss() {
        if reduceMotion {
            message = nil
        } else {
            withAnimation(.easeOut(duration: 0.15)) {
                message = nil
            }
        }
    }
}

/// 暖亚麻单字头像圆片（贴近 Stitch 柔和暖调色板）。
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
        let lightPalette: [(bg: Color, fg: Color)] = [
            (Color(hex: 0xF8DDD4), Color(hex: 0x8F2D0A)),
            (Color(hex: 0xDFECCE), Color(hex: 0x355900)),
            (Color(hex: 0xD8E8EC), Color(hex: 0x0F555C)),
            (Color(hex: 0xF2E3CE), Color(hex: 0x7A4B16)),
            (Color(hex: 0xE2E5F2), Color(hex: 0x2F4478)),
        ]
        let darkPalette: [(bg: Color, fg: Color)] = [
            (Color(hex: 0x4C261B), Color(hex: 0xFFB59D)),
            (Color(hex: 0x2B3F16), Color(hex: 0xB8E67F)),
            (Color(hex: 0x1A393D), Color(hex: 0x9CD6DC)),
            (Color(hex: 0x45321C), Color(hex: 0xF0C997)),
            (Color(hex: 0x262E47), Color(hex: 0xB8C7F0)),
        ]
        let hash = abs(name.unicodeScalars.reduce(0) { $0 + Int($1.value) })
        let pair = (scheme == .dark ? darkPalette : lightPalette)[hash % lightPalette.count]

        ZStack {
            Circle()
                .fill(pair.bg)
            Text(initial.isEmpty ? "聊" : initial)
                .font(.system(size: size * 0.42, weight: .semibold))
                .foregroundStyle(pair.fg)
        }
        .frame(width: size, height: size)
        .overlay(
            Circle()
                .stroke(EasyChatTheme.outline(scheme).opacity(0.6), lineWidth: 0.75)
        )
        .accessibilityHidden(true)
    }
}

/// 语义化日期/时间格式化器（支持简体中文与英文）。
public enum EasyChatTimeFormat {
    public static func listTimestamp(_ date: Date, now: Date = Date(), locale: Locale = .autoupdatingCurrent) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return hhmm(date)
        }
        if cal.isDateInYesterday(date) {
            return L("昨天", locale: locale)
        }
        let english = isEnglishLocale(locale)
        if let days = cal.dateComponents([.day], from: date, to: now).day, days >= 0, days < 7 {
            let zhWeekdays = ["", "周日", "周一", "周二", "周三", "周四", "周五", "周六"]
            let enWeekdays = ["", "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
            let weekdays = english ? enWeekdays : zhWeekdays
            let idx = cal.component(.weekday, from: date)
            if idx >= 1 && idx < weekdays.count {
                return weekdays[idx]
            }
        }
        let formatter = DateFormatter()
        formatter.locale = english ? Locale(identifier: "en_US_POSIX") : Locale(identifier: "zh_CN")
        if cal.component(.year, from: date) == cal.component(.year, from: now) {
            formatter.dateFormat = english ? "MMM d" : "M/d"
        } else {
            formatter.dateFormat = english ? "yy/M/d" : "yy/M/d"
        }
        return formatter.string(from: date)
    }

    public static func roomHeaderDate(_ date: Date, now: Date = Date(), locale: Locale = .autoupdatingCurrent) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) {
            return LF("今天 %@", locale: locale, hhmm(date))
        }
        if cal.isDateInYesterday(date) {
            return LF("昨天 %@", locale: locale, hhmm(date))
        }
        let english = isEnglishLocale(locale)
        let formatter = DateFormatter()
        formatter.locale = english ? Locale(identifier: "en_US_POSIX") : Locale(identifier: "zh_CN")
        if english {
            formatter.dateFormat = cal.component(.year, from: date) == cal.component(.year, from: now)
                ? "MMM d, HH:mm"
                : "MMM d, yyyy HH:mm"
        } else {
            formatter.dateFormat = cal.component(.year, from: date) == cal.component(.year, from: now)
                ? "M月d日 HH:mm"
                : "yyyy年M月d日 HH:mm"
        }
        return formatter.string(from: date)
    }

    public static func hhmm(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }
}
