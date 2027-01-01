import AppKit
import SwiftUI
import UniformTypeIdentifiers
import ClashVergeCore

// MARK: - Headers

struct PageHeader<Actions: View>: View {
    let title: String
    var subtitle: String?
    @ViewBuilder var actions: () -> Actions

    init(_ title: String, subtitle: String? = nil, @ViewBuilder actions: @escaping () -> Actions) {
        self.title = title
        self.subtitle = subtitle
        self.actions = actions
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 25, weight: .bold, design: .rounded))
                    .accessibilityAddTraits(.isHeader)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(Color.vergeTextSecondary)
                }
            }
            Spacer(minLength: 12)
            HStack(spacing: 8) { actions() }
        }
    }
}

extension PageHeader where Actions == EmptyView {
    init(_ title: String, subtitle: String? = nil) {
        self.init(title, subtitle: subtitle) { EmptyView() }
    }
}

struct SectionLabel: View {
    let title: String
    var trailing: String?

    init(_ title: String, trailing: String? = nil) {
        self.title = title
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.primary.opacity(0.86))
                .accessibilityAddTraits(.isHeader)
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.vergeTextTertiary)
                    .monospacedDigit()
            }
        }
    }
}

// MARK: - Badges & tiles

enum BadgeTone {
    case neutral, accent, success, warning, danger, purple, teal

    var foreground: Color {
        switch self {
        case .neutral: return .secondary
        case .accent: return .vergeAccent
        case .success: return .vergeSuccess
        case .warning: return .vergeWarning
        case .danger: return .vergeDanger
        case .purple: return .vergePurple
        case .teal: return .vergeTeal
        }
    }

    var background: Color { foreground.opacity(0.13) }
}

struct Badge: View {
    let text: String
    var tone: BadgeTone = .neutral
    var icon: String?
    var compact: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: compact ? 9 : 10, weight: .semibold))
            }
            Text(text)
                .font(.system(size: compact ? 10 : 11, weight: .semibold))
                .lineLimit(1)
        }
        .foregroundStyle(tone == .neutral ? Color.vergeTextSecondary : tone.foreground)
        .padding(.horizontal, compact ? 6 : 8)
        .frame(height: compact ? 18 : 22)
        .background(Capsule().fill(tone == .neutral ? Color.vergeFillSubtle : tone.background))
    }
}

struct IconTile: View {
    let systemName: String
    var tint: Color = .vergeAccent
    var size: CGFloat = 34

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                .fill(tint.opacity(0.14))
            Image(systemName: systemName)
                .font(.system(size: size * 0.44, weight: .semibold))
                .foregroundStyle(tint)
        }
        .frame(width: size, height: size)
    }
}

struct StatTile: View {
    let title: String
    let value: String
    var icon: String?
    var tint: Color = .vergeAccent
    var footnote: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(tint)
                }
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.vergeTextSecondary)
                    .lineLimit(1)
            }
            Text(value)
                .font(.system(size: 20, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let footnote {
                Text(footnote)
                    .font(.system(size: 10.5))
                    .foregroundStyle(Color.vergeTextTertiary)
                    .lineLimit(1)
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.vergeFillSubtle))
    }
}

// MARK: - Inputs

struct SearchField: View {
    @Binding var text: String
    let placeholder: String
    var width: CGFloat? = nil
    @FocusState private var isFocused: Bool

    var body: some View {
        let resetLabel = Localization.shared.t("shared.placeholders.resetInput")
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.vergeTextTertiary)
                .accessibilityHidden(true)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .focused($isFocused)
                .accessibilityLabel(placeholder)
                .onExitCommand {
                    if text.isEmpty {
                        isFocused = false
                    } else {
                        text = ""
                    }
                }
            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.vergeTextTertiary)
                }
                .buttonStyle(.plain)
                .help(resetLabel)
                .accessibilityLabel(resetLabel)
            }
        }
        .padding(.horizontal, 9)
        .frame(height: 30)
        .frame(width: width)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.vergeFillSubtle))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(isFocused ? Color.vergeAccent : Color.vergeBorder, lineWidth: isFocused ? 2 : 1)
        )
        .background(
            Button("") { isFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .frame(width: 0, height: 0)
                .opacity(0)
                .accessibilityHidden(true)
        )
    }
}

struct CodeEditor: View {
    @Binding var text: String
    var isEditable: Bool = true
    var minHeight: CGFloat = 300

    var body: some View {
        Group {
            if isEditable {
                TextEditor(text: $text)
                    .scrollContentBackground(.hidden)
            } else {
                TextEditor(text: .constant(text))
                    .scrollContentBackground(.hidden)
                    .disabled(true)
            }
        }
        .font(.system(size: 12, design: .monospaced))
        .lineSpacing(3)
        .padding(8)
        .frame(minHeight: minHeight)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.vergeInset))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.vergeBorder, lineWidth: 1))
    }
}

// MARK: - Rows

struct SettingRow<Trailing: View>: View {
    let title: String
    var subtitle: String? = nil
    var icon: String? = nil
    var iconTint: Color = .vergeAccent
    var showDivider: Bool = true
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 11) {
                if let icon {
                    IconTile(systemName: icon, tint: iconTint, size: 28)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(0.92))
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 11.5))
                            .foregroundStyle(Color.vergeTextSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 10)
                trailing()
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.vertical, 10)
            if showDivider { Divider().opacity(0.6) }
        }
    }
}

extension SettingRow where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil, icon: String? = nil, iconTint: Color = .vergeAccent, showDivider: Bool = true) {
        self.init(title: title, subtitle: subtitle, icon: icon, iconTint: iconTint, showDivider: showDivider) { EmptyView() }
    }
}

struct InfoRow: View {
    let label: String
    let value: String
    var monospaced: Bool = false
    var selectable: Bool = true

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(Color.vergeTextSecondary)
            Spacer(minLength: 10)
            Text(value.isEmpty ? "—" : value)
                .font(.system(size: 12, weight: .medium, design: monospaced ? .monospaced : .default))
                .multilineTextAlignment(.trailing)
                .lineLimit(3)
                .textSelection(.enabled)
        }
        .padding(.vertical, 4)
    }
}

// MARK: - Empty state

struct EmptyStateView<Action: View>: View {
    let icon: String
    let title: String
    let description: String
    @ViewBuilder var action: () -> Action

    init(icon: String, title: String, description: String, @ViewBuilder action: @escaping () -> Action) {
        self.icon = icon
        self.title = title
        self.description = description
        self.action = action
    }

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle().fill(Color.vergeFillSubtle).frame(width: 58, height: 58)
                Image(systemName: icon)
                    .font(.system(size: 23, weight: .medium))
                    .foregroundStyle(Color.vergeTextSecondary)
            }
            VStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                Text(description)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.vergeTextSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
            }
            action()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }
}

extension EmptyStateView where Action == EmptyView {
    init(icon: String, title: String, description: String) {
        self.init(icon: icon, title: title, description: description) { EmptyView() }
    }
}

// MARK: - Sheets

struct SheetChrome<Content: View>: View {
    let title: String
    var subtitle: String?
    var width: CGFloat = 520
    var onClose: (() -> Void)? = nil
    @ViewBuilder var content: () -> Content
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var chromeModel: AppModel
    @EnvironmentObject private var chromeL10n: Localization

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 17, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.vergeTextSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer()
                Button {
                    if let onClose { onClose() } else { dismiss() }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color.vergeTextSecondary)
                        .frame(width: 24, height: 24)
                        .background(Circle().fill(Color.vergeFillSubtle))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help(chromeL10n.t("native.common.close"))
                .accessibilityLabel(chromeL10n.t("native.common.close"))
            }
            .padding(.horizontal, 22)
            .padding(.top, 20)
            .padding(.bottom, 14)
            Divider().opacity(0.7)
            content()
        }
        .frame(width: width)
        .background(Color.vergeCanvas)
        // Sheets cover the root toast overlay; mirror it here so sheet actions give feedback.
        .overlay(alignment: .bottom) {
            if let toast = chromeModel.toast {
                ToastView(toast: toast)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 76)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .zIndex(100)
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.86), value: chromeModel.toast)
        .onExitCommand {
            if let onClose { onClose() } else { dismiss() }
        }
    }
}

struct SheetFooter<Leading: View>: View {
    @ViewBuilder var leading: () -> Leading
    let primaryTitle: String
    var primaryDisabled: Bool = false
    var primaryDestructive: Bool = false
    var primaryShortcut: KeyEquivalent? = nil
    var cancelTitle: String? = nil
    var showCancel: Bool = true
    let onCancel: () -> Void
    let onPrimary: () -> Void
    @EnvironmentObject private var footerL10n: Localization

    var body: some View {
        VStack(spacing: 0) {
            Divider().opacity(0.7)
            HStack(spacing: 10) {
                leading()
                Spacer()
                if showCancel {
                    Button(cancelTitle ?? footerL10n.t("shared.actions.cancel"), action: onCancel)
                        .buttonStyle(.verge())
                        .keyboardShortcut(.cancelAction)
                }
                if let primaryShortcut {
                    Button(primaryTitle, action: onPrimary)
                        .buttonStyle(.verge(prominent: true, tint: primaryDestructive ? .vergeDanger : .vergeAccent))
                        .disabled(primaryDisabled)
                        .keyboardShortcut(primaryShortcut, modifiers: [.command])
                } else {
                    Button(primaryTitle, action: onPrimary)
                        .buttonStyle(.verge(prominent: true, tint: primaryDestructive ? .vergeDanger : .vergeAccent))
                        .disabled(primaryDisabled)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
        }
    }
}

extension SheetFooter where Leading == EmptyView {
    init(primaryTitle: String, primaryDisabled: Bool = false, primaryDestructive: Bool = false, primaryShortcut: KeyEquivalent? = nil, cancelTitle: String? = nil, showCancel: Bool = true, onCancel: @escaping () -> Void, onPrimary: @escaping () -> Void) {
        self.init(leading: { EmptyView() }, primaryTitle: primaryTitle, primaryDisabled: primaryDisabled, primaryDestructive: primaryDestructive, primaryShortcut: primaryShortcut, cancelTitle: cancelTitle, showCancel: showCancel, onCancel: onCancel, onPrimary: onPrimary)
    }
}

struct ErrorBanner: View {
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color.vergeDanger)
                .font(.system(size: 12))
                .accessibilityHidden(true)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(Color.primary.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.vergeDanger.opacity(0.1)))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Color.vergeDanger.opacity(0.2), lineWidth: 1))
        .task(id: message) {
            AccessibilityAnnouncements.announceError(message)
        }
    }
}

// MARK: - Accessibility announcements

@MainActor
enum AccessibilityAnnouncements {
    private static var lastToastID: UUID?

    static func announceError(_ message: String) {
        announce(message, priority: .high)
    }

    static func announceToast(_ toast: ToastMessage) {
        guard toast.id != lastToastID else { return }
        lastToastID = toast.id
        let priority: NSAccessibilityPriorityLevel = (toast.style == .error || toast.style == .warning) ? .high : .medium
        announce(toast.message, priority: priority)
    }

    private static func announce(_ message: String, priority: NSAccessibilityPriorityLevel) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: trimmed,
                .priority: NSNumber(value: priority.rawValue),
            ]
        )
    }
}

// MARK: - Toast

struct ToastView: View {
    let toast: ToastMessage

    private var tint: Color {
        switch toast.style {
        case .info: return .vergeAccent
        case .success: return .vergeSuccess
        case .warning: return .vergeWarning
        case .error: return .vergeDanger
        }
    }

    private var icon: String {
        switch toast.style {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.top, 1)
                .accessibilityHidden(true)
            Text(toast.message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(Color.primary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .frame(maxWidth: 440, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(.regularMaterial)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(tint.opacity(0.26), lineWidth: 1)
        )
        .vergeShadow()
        .task(id: toast.id) {
            AccessibilityAnnouncements.announceToast(toast)
        }
    }
}

// MARK: - Delay badge

struct DelayBadgeView: View {
    let state: DelayState?
    var compact: Bool = false
    @EnvironmentObject private var l10n: Localization

    var body: some View {
        switch state {
        case .testing:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini).scaleEffect(0.72)
                Text("…")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(Color.vergeTextSecondary)
            }
            .padding(.horizontal, 7)
            .frame(height: 19)
            .background(Capsule().fill(Color.vergeFillSubtle))
        case .success(let ms):
            Badge(text: "\(ms) ms", tone: Self.tone(for: ms), icon: nil, compact: true)
        case .timeout:
            Badge(text: l10n.t("home.components.currentProxy.status.timeout"), tone: .danger, compact: true)
        case .failed:
            Badge(text: l10n.t("home.components.currentProxy.status.error"), tone: .danger, compact: true)
        case .none, .idle:
            EmptyView()
        }
    }

    static func tone(for ms: Int) -> BadgeTone {
        if ms < 120 { return .success }
        if ms < 300 { return .teal }
        if ms < 600 { return .warning }
        return .danger
    }
}

struct CoreStatusDot: View {
    let state: CoreStatusPresentation
    var size: CGFloat = 8

    var color: Color {
        switch state {
        case .running: return .vergeSuccess
        case .starting, .stopping: return .vergeWarning
        case .failed: return .vergeDanger
        case .stopped: return Color.secondary.opacity(0.55)
        }
    }

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .overlay(Circle().strokeBorder(color.opacity(0.3), lineWidth: 3).padding(-2))
            .opacity(state == .starting || state == .stopping ? 0.6 : 1)
    }
}

// MARK: - Formatting

enum Format {
    private static func scaledBytes(_ value: Double) -> (value: Double, unit: UnitInformationStorage) {
        if value < 1024 { return (value, .bytes) }
        if value < 1024 * 1024 { return (value / 1024, .kilobytes) }
        if value < 1024 * 1024 * 1024 { return (value / (1024 * 1024), .megabytes) }
        return (value / (1024 * 1024 * 1024), .gigabytes)
    }

    static func bytes(_ value: Int64, locale: Locale = .current) -> String {
        value.formatted(ByteCountFormatStyle(style: .binary, spellsOutZero: false, locale: locale))
    }

    static func bytes(_ value: Int, locale: Locale = .current) -> String {
        bytes(Int64(value), locale: locale)
    }

    static func speed(_ bytesPerSecond: Int, locale: Locale = .current) -> String {
        let value = Double(max(0, bytesPerSecond))
        let (scaled, unit) = scaledBytes(value)
        let digits = unit == .bytes ? 0 : (scaled >= 100 ? 0 : scaled >= 10 ? 1 : 2)
        let text = Measurement(value: scaled, unit: unit).formatted(
            .measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(digits)))
                .locale(locale)
        )
        return "\(text)/s"
    }

    static func menuBarSpeed(_ bytesPerSecond: Int, locale: Locale = .current) -> String {
        let value = Double(max(0, bytesPerSecond))
        let (scaled, unit) = scaledBytes(value)
        let digits = unit == .bytes ? 0 : (scaled >= 100 ? 0 : 1)
        return Measurement(value: scaled, unit: unit).formatted(
            .measurement(width: .narrow, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(digits)))
                .locale(locale)
        )
    }

    static func memory(_ bytes: UInt64, locale: Locale = .current) -> String {
        let mb = Double(bytes) / (1024 * 1024)
        if mb >= 1024 {
            return Measurement(value: mb / 1024, unit: UnitInformationStorage.gigabytes).formatted(
                .measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(2)))
                    .locale(locale)
            )
        }
        let digits = mb >= 10 ? 1 : 2
        return Measurement(value: mb, unit: UnitInformationStorage.megabytes).formatted(
            .measurement(width: .abbreviated, usage: .asProvided, numberFormatStyle: .number.precision(.fractionLength(digits)))
                .locale(locale)
        )
    }

    static func duration(_ seconds: TimeInterval, locale: Locale = .current) -> String {
        let total = max(0, seconds)
        if total >= 86400 {
            return Duration.seconds(total).formatted(
                .units(allowed: [.days, .hours, .minutes], width: .narrow, maximumUnitCount: 2).locale(locale)
            )
        }
        let pattern: Duration.TimeFormatStyle.Pattern = total >= 3600 ? .hourMinuteSecond : .minuteSecond
        return Duration.seconds(total).formatted(.time(pattern: pattern).locale(locale))
    }

    static func uptime(_ seconds: TimeInterval, locale: Locale = .current) -> String {
        Duration.seconds(max(0, seconds)).formatted(
            .units(allowed: [.days, .hours, .minutes], width: .abbreviated, maximumUnitCount: 2).locale(locale)
        )
    }

    static func dateTime(_ date: Date?, locale: Locale = .current) -> String {
        guard let date else { return "—" }
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale))
    }

    static func relative(_ date: Date?, locale: Locale = .current) -> String {
        guard let date else { return "—" }
        return date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated).locale(locale))
    }

    static func timestamp(_ date: Date, locale: Locale = .current) -> String {
        date.formatted(
            .dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits).locale(locale)
        )
    }

    static func logDateTime(_ date: Date, locale: Locale = .current) -> String {
        date.formatted(
            .dateTime.month(.twoDigits).day(.twoDigits)
                .hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits)
                .locale(locale)
        )
    }

    static func clock(_ date: Date, locale: Locale = .current) -> String {
        date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).locale(locale))
    }
}


// MARK: - App assets

enum AppAssets {
    static let icon: NSImage? = {
        guard let url = AppResources.bundle.url(forResource: "icon", withExtension: "png") else { return nil }
        return NSImage(contentsOf: url)
    }()

    static var iconImage: Image {
        if let icon {
            return Image(nsImage: icon)
        }
        return Image(systemName: "shield.lefthalf.filled")
    }
}

// MARK: - Native panel helpers

enum Panels {
    private static func contentTypes(for extensions: [String]) -> [UTType] {
        extensions.compactMap { UTType(filenameExtension: $0) }
    }

    @MainActor
    static func chooseFile(title: String, allowedExtensions: [String]? = nil) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let allowedExtensions {
            let types = contentTypes(for: allowedExtensions)
            if !types.isEmpty { panel.allowedContentTypes = types }
        }
        return panel.runModal() == .OK ? panel.url : nil
    }

    @MainActor
    static func saveFile(title: String, defaultName: String, allowedExtensions: [String]? = nil) -> URL? {
        let panel = NSSavePanel()
        panel.title = title
        panel.nameFieldStringValue = defaultName
        if let allowedExtensions {
            let types = contentTypes(for: allowedExtensions)
            if !types.isEmpty { panel.allowedContentTypes = types }
        }
        return panel.runModal() == .OK ? panel.url : nil
    }
}
