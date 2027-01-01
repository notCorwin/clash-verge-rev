import AppKit
import SwiftUI
import ClashVergeCore
import ClashVergeTunnelShared

// MARK: - Localized formatting

enum SettingsFormatting {
    static func number(_ value: Int, locale: Locale) -> String {
        let formatter = NumberFormatter()
        formatter.locale = locale
        formatter.numberStyle = .decimal
        return formatter.string(from: NSNumber(value: value)) ?? String(value)
    }

    static func dateTime(_ date: Date?, locale: Locale) -> String {
        guard let date else { return "—" }
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func relative(_ date: Date?, locale: Locale) -> String {
        guard let date else { return "—" }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = locale
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }

    static func bytes(_ value: Int64, locale: Locale) -> String {
        value.formatted(.byteCount(style: .binary).locale(locale))
    }

    static func bytes(_ value: Int, locale: Locale) -> String {
        bytes(Int64(value), locale: locale)
    }
}

// MARK: - Shared field

struct SettingsField<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.vergeTextSecondary)
            content()
        }
    }
}

// MARK: - Ports

struct PortSettingsSheet: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var l10n: Localization
    @Environment(\.dismiss) private var dismiss
    @State private var mixed = ""
    @State private var socks = ""
    @State private var http = ""
    @State private var socksEnabled = false
    @State private var httpEnabled = false
    @State private var saving = false
    @State private var localError: String?
    @State private var loaded = false

    var body: some View {
        SheetChrome(title: l10n.t("native.settings.clash.portConfig"), subtitle: l10n.t("native.settings.verge.portsHint"), width: 460) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .bottom, spacing: 10) {
                    SettingsField(l10n.t("native.settings.verge.portMixed")) {
                        TextField("7897", text: $mixed)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 95)
                            .accessibilityLabel(Text(l10n.t("native.settings.verge.portMixed")))
                    }
                    SettingsField(l10n.t("native.settings.verge.portSocks")) {
                        TextField("7898", text: $socks)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 95)
                            .accessibilityLabel(Text(l10n.t("native.settings.verge.portSocks")))
                    }
                    SettingsField(l10n.t("native.settings.verge.portHTTP")) {
                        TextField("7899", text: $http)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 95)
                            .accessibilityLabel(Text(l10n.t("native.settings.verge.portHTTP")))
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    Toggle(l10n.t("native.settings.verge.portSocks") + " · " + l10n.t("native.settings.verge.enabled"), isOn: $socksEnabled)
                    Toggle(l10n.t("native.settings.verge.portHTTP") + " · " + l10n.t("native.settings.verge.enabled"), isOn: $httpEnabled)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 12.5))
                Button(l10n.t("settings.modals.clashPort.actions.random")) {
                    var used = Set<Int>()
                    func next() -> Int {
                        var value = Int.random(in: 15000...45000)
                        while used.contains(value) { value = Int.random(in: 15000...45000) }
                        used.insert(value)
                        return value
                    }
                    mixed = String(next())
                    socks = String(next())
                    http = String(next())
                }
                .buttonStyle(.verge())
                if let localError { ErrorBanner(message: localError) }
            }
            .padding(22)
            SheetFooter(
                primaryTitle: saving ? l10n.t("native.common.working") : l10n.t("shared.actions.save"),
                primaryDisabled: saving || model.isApplyingConfig,
                onCancel: { dismiss() },
                onPrimary: {
                    guard !saving else { return }
                    guard let m = Int(mixed), let s = Int(socks), let h = Int(http) else {
                        localError = l10n.t("settings.modals.clashPort.messages.invalidPort")
                        return
                    }
                    saving = true
                    localError = nil
                    Task {
                        let ok = await model.applyPortSettings(mixed: m, socks: s, http: h, socksEnabled: socksEnabled, httpEnabled: httpEnabled)
                        saving = false
                        if ok { dismiss() } else { localError = model.lastErrorMessage ?? l10n.t("settings.modals.clashPort.messages.saveFailed") }
                    }
                }
            )
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            mixed = String(model.clash.mixedPort)
            socks = String(model.verge.vergeSocksPort)
            http = String(model.verge.vergePort)
            socksEnabled = model.verge.vergeSocksEnabled
            httpEnabled = model.verge.vergeHttpEnabled
        }
    }
}

// MARK: - External controller

struct ExternalControllerSheet: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var l10n: Localization
    @Environment(\.dismiss) private var dismiss
    @State private var enabled = false
    @State private var address = ""
    @State private var secret = ""
    @State private var saving = false
    @State private var localError: String?
    @State private var loaded = false

    var body: some View {
        SheetChrome(title: l10n.t("native.settings.clash.external"), subtitle: l10n.t("native.settings.verge.controllerHint"), width: 480) {
            VStack(alignment: .leading, spacing: 14) {
                Toggle(l10n.t("native.settings.verge.controllerEnable"), isOn: $enabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.system(size: 12.5))
                SettingsField(l10n.t("native.settings.verge.controllerAddress")) {
                    TextField("127.0.0.1:9097", text: $address)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, design: .monospaced))
                        .accessibilityLabel(Text(l10n.t("native.settings.verge.controllerAddress")))
                }
                SettingsField(l10n.t("native.settings.verge.controllerSecret")) {
                    HStack(spacing: 7) {
                        TextField("", text: $secret)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5, design: .monospaced))
                            .accessibilityLabel(Text(l10n.t("native.settings.verge.controllerSecret")))
                        Button {
                            model.copyToClipboard(secret, toast: l10n.t("native.common.copied"))
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 11.5))
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(.verge())
                        .help(l10n.t("native.common.copy"))
                        .accessibilityLabel(Text(l10n.t("native.common.copy")))
                    }
                }
                if let localError { ErrorBanner(message: localError) }
            }
            .padding(22)
            SheetFooter(
                primaryTitle: saving ? l10n.t("native.common.working") : l10n.t("shared.actions.save"),
                primaryDisabled: saving || model.isApplyingConfig,
                onCancel: { dismiss() },
                onPrimary: {
                    guard !saving else { return }
                    saving = true
                    localError = nil
                    Task {
                        let ok = await model.applyExternalController(enabled: enabled, address: address, secret: secret)
                        saving = false
                        if ok { dismiss() } else { localError = model.lastErrorMessage ?? l10n.t("shared.feedback.errors.unexpected") }
                    }
                }
            )
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            enabled = model.verge.enableExternalController
            address = model.clash.externalController
            secret = model.clash.secret
        }
    }
}

// MARK: - Web UI

struct WebUISheet: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var l10n: Localization
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var saving = false
    @State private var localError: String?
    @State private var loaded = false

    var body: some View {
        SheetChrome(title: l10n.t("native.settings.clash.webUI"), subtitle: l10n.t("native.settings.verge.webUIHint"), width: 540) {
            VStack(alignment: .leading, spacing: 12) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        CodeEditor(text: $text, minHeight: 160)
                            .accessibilityLabel(Text(l10n.t("native.settings.verge.webUIList")))
                        if let localError { ErrorBanner(message: localError) }
                        if !model.verge.webUIList.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(l10n.t("native.settings.verge.webUIConfigured"))
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(Color.vergeTextSecondary)
                                ForEach(Array(model.verge.webUIList.enumerated()), id: \.offset) { _, template in
                                    HStack(spacing: 8) {
                                        Image(systemName: "safari")
                                            .font(.system(size: 11))
                                            .foregroundStyle(Color.vergeAccent)
                                        Text(template)
                                            .font(.system(size: 11.5, design: .monospaced))
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer()
                                        Button(l10n.t("settings.modals.webUI.actions.openUrl")) {
                                            if let url = model.webUIURL(template: template) {
                                                NSWorkspace.shared.open(url)
                                            } else {
                                                model.showError(l10n.t("settings.modals.webUI.errors.invalidServer", ["server": template]))
                                            }
                                        }
                                        .buttonStyle(.verge())
                                        .disabled(!model.isCoreRunning)
                                    }
                                    .padding(.vertical, 3)
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 420)
            }
            .padding(22)
            SheetFooter(
                primaryTitle: saving ? l10n.t("native.common.working") : l10n.t("shared.actions.save"),
                primaryDisabled: saving,
                onCancel: { dismiss() },
                onPrimary: {
                    guard !saving else { return }
                    saving = true
                    localError = nil
                    let urls = text.split(separator: "\n").map { String($0) }
                    Task {
                        let ok = await model.saveWebUIList(urls)
                        saving = false
                        if ok { dismiss() } else { localError = model.lastErrorMessage ?? l10n.t("shared.feedback.errors.unexpected") }
                    }
                }
            )
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            text = model.verge.webUIList.joined(separator: "\n")
        }
    }
}

// MARK: - DNS

struct DNSSettingsSheet: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var l10n: Localization
    @Environment(\.dismiss) private var dismiss
    @State private var enabled = false
    @State private var content = ""
    @State private var saving = false
    @State private var localError: String?
    @State private var loaded = false

    var body: some View {
        SheetChrome(title: l10n.t("native.settings.clash.dnsEditor"), subtitle: l10n.t("native.settings.verge.dnsHint"), width: 660) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Toggle(l10n.t("settings.sections.clash.form.fields.dnsOverwrite"), isOn: $enabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .font(.system(size: 12.5, weight: .medium))
                    Spacer()
                    if let name = model.currentProfile?.name {
                        Badge(text: name, tone: .accent, icon: "doc.text", compact: true)
                    }
                }
                CodeEditor(text: $content, minHeight: 350)
                    .accessibilityLabel(Text(l10n.t("settings.sections.clash.form.fields.dnsOverwrite")))
                if let localError { ErrorBanner(message: localError) }
                Text(l10n.t("settings.modals.dns.dialog.warning"))
                    .font(.system(size: 11))
                    .foregroundStyle(Color.vergeTextTertiary)
            }
            .padding(22)
            SheetFooter(
                primaryTitle: saving ? l10n.t("native.common.working") : l10n.t("shared.actions.save"),
                primaryDisabled: saving || model.currentProfile == nil,
                onCancel: { dismiss() },
                onPrimary: {
                    guard !saving else { return }
                    saving = true
                    localError = nil
                    Task {
                        let ok = await model.saveDNSOverride(enabled: enabled, content: content)
                        saving = false
                        if ok { dismiss() } else { localError = model.lastErrorMessage ?? l10n.t("settings.modals.dns.errors.invalid") }
                    }
                }
            )
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            enabled = model.activeDNSOverride
            let existing = model.store.loadDNSConfig()
            content = existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? AppModel.defaultDNSConfigTemplate : existing
        }
    }
}

// MARK: - TUN

/// `NetworkExtensionError` exposes only English `errorDescription` strings from the core module.
/// Map the known messages to localised catalogue entries without changing the core API.
@MainActor
private enum NetworkExtensionErrorLocalization {
    private static let exactMessages: [(raw: String, key: String)] = [
        ("The Network Extension configuration is invalid.", "native.settings.verge.networkExtensionErrorInvalidConfiguration"),
        ("Clash Verge needs to be approved in System Settings → General → Login Items & Extensions → Network Extensions, then enable TUN Mode again.", "native.settings.verge.networkExtensionErrorNeedsApproval"),
        ("This build is not authorized to use Network Extension. Sign the app and its network extension with the Network Extension entitlement and matching provisioning profiles.", "native.settings.verge.networkExtensionErrorMissingEntitlement"),
        ("Move Clash Verge to /Applications before enabling TUN Mode so macOS can install the network extension.", "native.settings.verge.networkExtensionErrorUnsupportedBundleLocation"),
        ("The bundled network extension is missing. Rebuild the app with the network extension target.", "native.settings.verge.networkExtensionErrorExtensionNotFound"),
        ("The network extension signature is invalid or its provisioning profile does not match.", "native.settings.verge.networkExtensionErrorInvalidSignature"),
        ("macOS policy does not allow this network extension to be activated.", "native.settings.verge.networkExtensionErrorForbiddenByPolicy"),
        ("The network extension will become available after the next restart.", "native.settings.verge.networkExtensionErrorActivationRequiresReboot"),
        ("The network extension activation request timed out.", "native.settings.verge.networkExtensionErrorActivationTimedOut"),
        ("The network extension did not become active in time.", "native.settings.verge.networkExtensionErrorConnectionTimedOut"),
        ("The network extension did not stop in time.", "native.settings.verge.networkExtensionErrorDisconnectTimedOut"),
    ]

    static func localize(_ message: String, l10n: Localization) -> String {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return message }
        for entry in exactMessages where trimmed == entry.raw {
            return l10n.t(entry.key)
        }
        let activationPrefix = "Could not activate the network extension: "
        if trimmed.hasPrefix(activationPrefix) {
            let detail = String(trimmed.dropFirst(activationPrefix.count))
            return l10n.t("native.settings.verge.networkExtensionErrorActivationFailed", ["message": detail])
        }
        return message
    }
}

struct TunSettingsSheet: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var l10n: Localization

    private var statusText: String {
        switch model.networkExtensionState {
        case .inactive: return l10n.t("native.settings.verge.networkExtensionStateInactive")
        case .activating: return l10n.t("native.settings.verge.networkExtensionStateActivating")
        case .active: return l10n.t("native.settings.verge.networkExtensionStateActive")
        case .needsApproval: return l10n.t("native.settings.verge.networkExtensionStateNeedsApproval")
        case .failed: return l10n.t("native.settings.verge.networkExtensionStateFailed")
        }
    }

    private var statusTone: BadgeTone {
        switch model.networkExtensionState {
        case .inactive: return .neutral
        case .activating: return .accent
        case .active: return .success
        case .needsApproval: return .warning
        case .failed: return .danger
        }
    }

    private var dnsPort: Int {
        TunnelConstants.dnsPort(isDevelopment: model.paths.isDevelopment)
    }

    private var hintText: String {
        let base = l10n.t("native.settings.verge.networkExtensionHint")
        // DNS forwarding is only actually active when the running tunnel exposes a DNS port.
        let activeDNSPort = model.activeTUNDNSPort
        let dnsKey = activeDNSPort == nil
            ? "native.settings.verge.networkExtensionDNSInactive"
            : "native.settings.verge.networkExtensionDNSActive"
        let displayPort = activeDNSPort ?? dnsPort
        let dns = l10n.t(dnsKey, ["port": String(displayPort)])
        return base + "\n\n" + dns
    }

    var body: some View {
        SheetChrome(title: l10n.t("native.settings.system.tunSettings"), width: 520) {
            VStack(alignment: .leading, spacing: 13) {
                HStack(spacing: 10) {
                    Text(l10n.t("native.settings.verge.networkExtensionStatus"))
                        .font(.system(size: 12.5, weight: .medium))
                    Spacer()
                    Badge(text: statusText, tone: statusTone)
                }
                if case .failed(let message) = model.networkExtensionState {
                    ErrorBanner(message: NetworkExtensionErrorLocalization.localize(message, l10n: l10n))
                }
                Text(hintText)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.vergeTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                InfoRow(
                    label: l10n.t("settings.modals.sysproxy.fields.serverAddr"),
                    value: "127.0.0.1:\(model.clash.mixedPort)",
                    monospaced: true
                )
                InfoRow(
                    label: l10n.t("native.settings.verge.bypass"),
                    value: model.systemProxyBypassList.joined(separator: ", ")
                )
                Divider().opacity(0.7)
                Button(l10n.t("native.settings.verge.openNetworkExtensionSettings")) {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.verge())
            }
            .padding(22)
            .task {
                await model.refreshNetworkExtensionStatus()
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 2_000_000_000)
                    if Task.isCancelled { break }
                    // While active, controller status notifications keep the model current;
                    // poll only transient states (e.g. waiting for System Settings approval).
                    if !model.networkExtensionState.isActive {
                        await model.refreshNetworkExtensionStatus()
                    }
                }
            }
        }
    }
}

// MARK: - System proxy

struct SystemProxySettingsSheet: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var l10n: Localization
    @Environment(\.dismiss) private var dismiss
    @State private var host = "127.0.0.1"
    @State private var useDefaultBypass = true
    @State private var bypass = ""
    @State private var saving = false
    @State private var localError: String?
    @State private var loaded = false

    var body: some View {
        SheetChrome(title: l10n.t("native.settings.system.proxySettings"), width: 520) {
            VStack(alignment: .leading, spacing: 13) {
                HStack(spacing: 10) {
                    Badge(text: model.verge.enableSystemProxy ? l10n.t("shared.statuses.enabled") : l10n.t("shared.statuses.disabled"), tone: model.verge.enableSystemProxy ? .success : .neutral)
                    if let service = model.primaryNetworkService {
                        Text(service)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.vergeTextSecondary)
                    }
                    Spacer()
                    Text("\(model.verge.proxyHost):\(model.clash.mixedPort)")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.vergeTextSecondary)
                }
                SettingsField(l10n.t("native.settings.verge.proxyHost")) {
                    TextField("127.0.0.1", text: $host)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12.5, design: .monospaced))
                        .accessibilityLabel(Text(l10n.t("native.settings.verge.proxyHost")))
                }
                Toggle(l10n.t("native.settings.verge.useDefaultBypass"), isOn: $useDefaultBypass)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.system(size: 12.5))
                SettingsField(l10n.t("native.settings.verge.bypass")) {
                    TextField(l10n.t("native.common.none"), text: $bypass)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .accessibilityLabel(Text(l10n.t("native.settings.verge.bypass")))
                }
                Text(ClashDefaults.defaultBypass)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Color.vergeTextTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                if let localError { ErrorBanner(message: localError) }
            }
            .padding(22)
            SheetFooter(
                primaryTitle: saving ? l10n.t("native.common.working") : l10n.t("shared.actions.save"),
                primaryDisabled: saving,
                onCancel: { dismiss() },
                onPrimary: {
                    guard !saving else { return }
                    saving = true
                    localError = nil
                    Task {
                        let ok = await model.saveSystemProxySettings(host: host, useDefaultBypass: useDefaultBypass, bypass: bypass)
                        saving = false
                        if ok { dismiss() } else { localError = model.lastErrorMessage ?? l10n.t("shared.feedback.errors.unexpected") }
                    }
                }
            )
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            host = model.verge.proxyHost
            useDefaultBypass = model.verge.useDefaultBypass
            bypass = model.verge.systemProxyBypass
        }
    }
}

// MARK: - Theme

struct ThemeSettingsSheet: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var l10n: Localization
    @Environment(\.dismiss) private var dismiss
    @State private var hex = ""
    @State private var saving = false
    @State private var localError: String?
    @State private var loaded = false

    private let presets = ["#2E78F0", "#0E8F94", "#1E9E55", "#D97706", "#D13B3B", "#7455D6", "#DB2777", "#475569"]

    var body: some View {
        SheetChrome(title: l10n.t("native.settings.verge.theme"), width: 440) {
            VStack(alignment: .leading, spacing: 14) {
                SettingsField(l10n.t("native.settings.verge.primaryColor")) {
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(hex: hex) ?? Color.vergeAccent)
                            .frame(width: 38, height: 30)
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.vergeBorder, lineWidth: 1))
                        TextField(l10n.t("native.settings.verge.colorHex"), text: $hex)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12.5, design: .monospaced))
                            .accessibilityLabel(Text(l10n.t("native.settings.verge.primaryColor")))
                    }
                }
                HStack(spacing: 9) {
                    ForEach(presets, id: \.self) { preset in
                        Button {
                            hex = preset
                        } label: {
                            Circle()
                                .fill(Color(hex: preset) ?? .vergeAccent)
                                .frame(width: 26, height: 26)
                                .overlay(
                                    Circle()
                                        .strokeBorder(Color.white, lineWidth: hex.lowercased() == preset.lowercased() ? 2.5 : 0)
                                        .padding(2.5)
                                )
                                .overlay(Circle().strokeBorder(Color.vergeBorder, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("\(l10n.t("native.settings.verge.primaryColor")) \(preset)"))
                        .accessibilityAddTraits(hex.caseInsensitiveCompare(preset) == .orderedSame ? .isSelected : [])
                    }
                    Spacer()
                }
                Button(l10n.t("native.settings.verge.resetColors")) {
                    hex = ""
                }
                .buttonStyle(.verge())
                if let localError { ErrorBanner(message: localError) }
            }
            .padding(22)
            SheetFooter(
                primaryTitle: saving ? l10n.t("native.common.working") : l10n.t("shared.actions.save"),
                primaryDisabled: saving,
                onCancel: { dismiss() },
                onPrimary: {
                    guard !saving else { return }
                    let trimmed = hex.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, Color(hex: trimmed) == nil {
                        localError = l10n.t("native.settings.verge.colorInvalid")
                        return
                    }
                    var copy = model.verge
                    if trimmed.isEmpty {
                        copy.themeSetting.primaryColor = nil
                    } else {
                        copy.themeSetting.primaryColor = trimmed.hasPrefix("#") ? trimmed : "#\(trimmed)"
                    }
                    saving = true
                    localError = nil
                    Task {
                        let ok = await model.commitVerge(copy)
                        saving = false
                        if ok { dismiss() } else { localError = model.lastErrorMessage ?? l10n.t("shared.feedback.errors.unexpected") }
                    }
                }
            )
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            hex = model.verge.themeSetting.primaryColor ?? ""
        }
    }
}

// MARK: - Layout

struct LayoutSettingsSheet: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var l10n: Localization
    @Environment(\.dismiss) private var dismiss
    @State private var trafficGraph = true
    @State private var memoryUsage = true
    @State private var collapseNavbar = false
    @State private var traySpeed = false
    @State private var layoutColumn = 0
    @State private var saving = false
    @State private var localError: String?
    @State private var loaded = false

    var body: some View {
        SheetChrome(title: l10n.t("native.settings.verge.layout"), width: 480) {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 9) {
                    Toggle(l10n.t("native.settings.verge.layoutTrafficGraph"), isOn: $trafficGraph)
                    Toggle(l10n.t("native.settings.verge.layoutMemory"), isOn: $memoryUsage)
                    Toggle(l10n.t("native.settings.verge.layoutCollapse"), isOn: $collapseNavbar)
                    Toggle(l10n.t("native.settings.verge.layoutTraySpeed"), isOn: $traySpeed)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .font(.system(size: 12.5))
                Divider().opacity(0.6)
                Stepper(value: $layoutColumn, in: 0...5) {
                    HStack {
                        Text(l10n.t("native.settings.verge.layoutColumns"))
                            .font(.system(size: 12.5))
                        Spacer()
                        Text(layoutColumn == 0 ? l10n.t("settings.modals.misc.options.proxyLayoutColumns.auto") : SettingsFormatting.number(layoutColumn, locale: l10n.locale))
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color.vergeTextSecondary)
                    }
                }
                if let localError { ErrorBanner(message: localError) }
            }
            .padding(22)
            SheetFooter(
                primaryTitle: saving ? l10n.t("native.common.working") : l10n.t("shared.actions.save"),
                primaryDisabled: saving,
                onCancel: { dismiss() },
                onPrimary: {
                    guard !saving else { return }
                    var copy = model.verge
                    copy.trafficGraph = trafficGraph
                    copy.enableMemoryUsage = memoryUsage
                    copy.collapseNavbar = collapseNavbar
                    copy.enableTraySpeed = traySpeed
                    copy.proxyLayoutColumn = layoutColumn
                    saving = true
                    localError = nil
                    Task {
                        let ok = await model.commitVerge(copy)
                        saving = false
                        if ok { dismiss() } else { localError = model.lastErrorMessage ?? l10n.t("shared.feedback.errors.unexpected") }
                    }
                }
            )
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            trafficGraph = model.verge.trafficGraph
            memoryUsage = model.verge.enableMemoryUsage
            collapseNavbar = model.verge.collapseNavbar
            traySpeed = model.verge.enableTraySpeed
            // Legacy `6` (and any out-of-range value) means adaptive layout, shown as 0 = auto.
            let storedColumns = model.verge.proxyLayoutColumn
            layoutColumn = (1...5).contains(storedColumns) ? storedColumns : 0
        }
    }
}

// MARK: - Miscellaneous

struct MiscSettingsSheet: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var l10n: Localization
    @Environment(\.dismiss) private var dismiss
    @State private var autoClose = true
    @State private var autoCheckUpdate = true
    @State private var builtinEnhanced = true
    @State private var latencyURL = ""
    @State private var latencyTimeout = "5000"
    @State private var saving = false
    @State private var localError: String?
    @State private var loaded = false

    var body: some View {
        SheetChrome(title: l10n.t("native.settings.verge.misc"), width: 540) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 9) {
                        Toggle(l10n.t("native.settings.verge.miscAutoClose"), isOn: $autoClose)
                        Toggle(l10n.t("native.settings.verge.miscAutoCheckUpdate"), isOn: $autoCheckUpdate)
                        Toggle(l10n.t("native.settings.verge.miscBuiltinEnhanced"), isOn: $builtinEnhanced)
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.system(size: 12.5))
                    Divider().opacity(0.6)
                    SettingsField(l10n.t("native.settings.verge.miscLatencyURL")) {
                        TextField(ClashDefaults.latencyTestURL, text: $latencyURL)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .accessibilityLabel(Text(l10n.t("native.settings.verge.miscLatencyURL")))
                    }
                    SettingsField(l10n.t("native.settings.verge.miscLatencyTimeout")) {
                        TextField("5000", text: $latencyTimeout)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 110)
                            .accessibilityLabel(Text(l10n.t("native.settings.verge.miscLatencyTimeout")))
                    }
                    if let localError { ErrorBanner(message: localError) }
                    Text(l10n.t("native.settings.verge.restartHint"))
                        .font(.system(size: 11))
                        .foregroundStyle(Color.vergeTextTertiary)
                }
                .padding(22)
            }
            .frame(maxHeight: 440)
            SheetFooter(
                primaryTitle: saving ? l10n.t("native.common.working") : l10n.t("shared.actions.save"),
                primaryDisabled: saving,
                onCancel: { dismiss() },
                onPrimary: {
                    guard !saving else { return }
                    let trimmedURL = latencyURL.trimmingCharacters(in: .whitespacesAndNewlines)
                    let loweredURL = trimmedURL.lowercased()
                    if !trimmedURL.isEmpty, !(loweredURL.hasPrefix("http://") || loweredURL.hasPrefix("https://")) {
                        localError = l10n.t("profiles.page.feedback.errors.invalidUrl")
                        return
                    }
                    guard let timeout = Int(latencyTimeout.trimmingCharacters(in: .whitespaces)), timeout >= 500, timeout <= 60000 else {
                        localError = l10n.t("native.settings.verge.invalidTimeoutRange")
                        return
                    }
                    let builtinChanged = builtinEnhanced != model.verge.enableBuiltinEnhanced
                    var copy = model.verge
                    copy.autoCloseConnection = autoClose
                    copy.autoCheckUpdate = autoCheckUpdate
                    copy.enableBuiltinEnhanced = builtinEnhanced
                    copy.defaultLatencyTest = trimmedURL.isEmpty ? ClashDefaults.latencyTestURL : trimmedURL
                    copy.defaultLatencyTimeout = timeout
                    saving = true
                    localError = nil
                    Task {
                        let ok = await model.commitVerge(copy)
                        guard ok else {
                            saving = false
                            localError = model.lastErrorMessage ?? l10n.t("shared.feedback.errors.unexpected")
                            return
                        }
                        if builtinChanged, model.isCoreRunning { _ = await model.applyConfiguration() }
                        saving = false
                        dismiss()
                    }
                }
            )
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            autoClose = model.verge.autoCloseConnection
            autoCheckUpdate = model.verge.autoCheckUpdate
            builtinEnhanced = model.verge.enableBuiltinEnhanced
            latencyURL = model.verge.defaultLatencyTest
            latencyTimeout = String(model.verge.defaultLatencyTimeout)
        }
    }
}

// MARK: - Network interfaces

struct NetworkInterfacesSheet: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var l10n: Localization
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetChrome(title: l10n.t("native.settings.clash.networkInterfaces"), width: 580) {
            ScrollView {
                VStack(spacing: 0) {
                    if model.networkInterfaces.isEmpty {
                        Text(l10n.t("native.settings.verge.interfacesEmpty"))
                            .font(.system(size: 12.5))
                            .foregroundStyle(Color.vergeTextSecondary)
                            .padding(28)
                    } else {
                        ForEach(Array(model.networkInterfaces.enumerated()), id: \.element.id) { index, item in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 8) {
                                    IconTile(systemName: "network", tint: .vergeTeal, size: 26)
                                    Text(item.name)
                                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                    Spacer()
                                    if let mac = item.macAddress, !mac.isEmpty {
                                        Text(mac)
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(Color.vergeTextTertiary)
                                    }
                                }
                                ForEach(item.addresses, id: \.self) { address in
                                    Text(address)
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(Color.vergeTextSecondary)
                                        .textSelection(.enabled)
                                        .padding(.leading, 34)
                                }
                            }
                            .padding(.horizontal, 22)
                            .padding(.vertical, 11)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if index < model.networkInterfaces.count - 1 { Divider().opacity(0.55).padding(.leading, 22) }
                        }
                    }
                }
            }
            .frame(maxHeight: 480)
            SheetFooter(primaryTitle: l10n.t("native.common.done"), showCancel: false, onCancel: { dismiss() }, onPrimary: { dismiss() })
        }
        .onAppear { model.refreshSystemInfo() }
    }
}

// MARK: - Tunnels

struct TunnelsSheet: View {
    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var l10n: Localization
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var saving = false
    @State private var localError: String?
    @State private var loaded = false

    var body: some View {
        SheetChrome(title: l10n.t("native.settings.clash.tunnels"), subtitle: l10n.t("native.settings.clash.tunnelsHint"), width: 620) {
            VStack(alignment: .leading, spacing: 12) {
                CodeEditor(text: $text, minHeight: 320)
                    .accessibilityLabel(Text(l10n.t("native.settings.clash.tunnels")))
                if let localError { ErrorBanner(message: localError) }
            }
            .padding(22)
            SheetFooter(
                primaryTitle: saving ? l10n.t("native.common.working") : l10n.t("shared.actions.save"),
                primaryDisabled: saving,
                onCancel: { dismiss() },
                onPrimary: {
                    guard !saving else { return }
                    saving = true
                    localError = nil
                    Task {
                        let ok = await model.applyTunnels(yamlText: text)
                        saving = false
                        if ok { dismiss() } else { localError = model.lastErrorMessage ?? l10n.t("shared.feedback.errors.unexpected") }
                    }
                }
            )
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            text = model.clash.mapping["tunnels"]?.serialize() ?? ""
        }
    }
}

// MARK: - Backup

struct BackupSettingsSheet: View {
    enum Tab: Int, CaseIterable, Identifiable {
        case local = 0
        case webdav = 1
        var id: Int { rawValue }
        var titleKey: String { self == .local ? "settings.modals.backup.tabs.local" : "settings.modals.backup.tabs.webdav" }
    }

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var l10n: Localization
    @Environment(\.dismiss) private var dismiss
    @State private var tab: Tab = .local
    @State private var webdavURL = ""
    @State private var username = ""
    @State private var password = ""
    @State private var restoreLocal: BackupRecord?
    @State private var deleteLocal: BackupRecord?
    @State private var restoreRemote: BackupRecord?
    @State private var deleteRemote: BackupRecord?
    @State private var savingConfig = false
    @State private var loaded = false

    private var webdavDirty: Bool {
        webdavURL.trimmingCharacters(in: .whitespacesAndNewlines) != model.verge.webdavURL
            || username.trimmingCharacters(in: .whitespacesAndNewlines) != model.verge.webdavUsername
            || password != model.webDAVPassword
    }

    var body: some View {
        SheetChrome(title: l10n.t("native.settings.verge.backup"), subtitle: l10n.t("settings.components.verge.advanced.tooltips.backupInfo"), width: 680) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        autoBackupCard
                        Picker(l10n.t("native.settings.verge.backup"), selection: $tab) {
                            ForEach(Tab.allCases) { item in
                                Text(l10n.t(item.titleKey)).tag(item)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .accessibilityLabel(Text(l10n.t("native.settings.verge.backup")))
                        .onChange(of: tab) { newValue in
                            guard newValue == .webdav,
                                  !savingConfig,
                                  !model.backupBusy,
                                  !model.verge.webdavURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                            Task {
                                guard !savingConfig, !model.backupBusy else { return }
                                await model.refreshWebDAVBackups()
                            }
                        }
                        if tab == .local { localSection } else { webDAVSection }
                    }
                    .padding(22)
                }
                .frame(maxHeight: 500)
                SheetFooter(primaryTitle: l10n.t("native.common.done"), showCancel: false, onCancel: { dismiss() }, onPrimary: {
                    dismiss()
                })
            }
        }
        .onAppear {
            guard !loaded else { return }
            loaded = true
            webdavURL = model.verge.webdavURL
            username = model.verge.webdavUsername
            password = model.webDAVPassword
            model.refreshLocalBackups()
        }
        .confirmationDialog(
            l10n.t("native.settings.verge.restoreTitle"),
            isPresented: Binding(get: { restoreLocal != nil }, set: { if !$0 { restoreLocal = nil } }),
            titleVisibility: .visible,
            presenting: restoreLocal
        ) { record in
            Button(l10n.t("native.settings.verge.restore"), role: .destructive) {
                restoreLocal = nil
                Task {
                    await model.restoreLocalBackup(named: record.filename)
                    dismiss()
                }
            }
            Button(l10n.t("shared.actions.cancel"), role: .cancel) { restoreLocal = nil }
        } message: { _ in Text(l10n.t("native.settings.verge.restoreConfirm")) }
        .confirmationDialog(
            l10n.t("native.settings.verge.deleteTitle"),
            isPresented: Binding(get: { deleteLocal != nil }, set: { if !$0 { deleteLocal = nil } }),
            titleVisibility: .visible,
            presenting: deleteLocal
        ) { record in
            Button(l10n.t("shared.actions.delete"), role: .destructive) {
                deleteLocal = nil
                Task { await model.deleteLocalBackup(named: record.filename) }
            }
            Button(l10n.t("shared.actions.cancel"), role: .cancel) { deleteLocal = nil }
        } message: { _ in Text(l10n.t("native.settings.verge.deleteConfirm")) }
        .confirmationDialog(
            l10n.t("native.settings.verge.restoreTitle"),
            isPresented: Binding(get: { restoreRemote != nil }, set: { if !$0 { restoreRemote = nil } }),
            titleVisibility: .visible,
            presenting: restoreRemote
        ) { record in
            Button(l10n.t("native.settings.verge.restore"), role: .destructive) {
                restoreRemote = nil
                Task {
                    await model.restoreWebDAVBackup(named: record.filename)
                    dismiss()
                }
            }
            Button(l10n.t("shared.actions.cancel"), role: .cancel) { restoreRemote = nil }
        } message: { _ in Text(l10n.t("native.settings.verge.restoreConfirm")) }
        .confirmationDialog(
            l10n.t("native.settings.verge.deleteTitle"),
            isPresented: Binding(get: { deleteRemote != nil }, set: { if !$0 { deleteRemote = nil } }),
            titleVisibility: .visible,
            presenting: deleteRemote
        ) { record in
            Button(l10n.t("shared.actions.delete"), role: .destructive) {
                deleteRemote = nil
                Task { await model.deleteWebDAVBackup(named: record.filename) }
            }
            Button(l10n.t("shared.actions.cancel"), role: .cancel) { deleteRemote = nil }
        } message: { _ in Text(l10n.t("native.settings.verge.deleteConfirm")) }
    }

    private var autoBackupCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                IconTile(systemName: "clock.arrow.circlepath", tint: .vergeTeal, size: 26)
                Text(l10n.t("native.settings.verge.autoBackup"))
                    .font(.system(size: 13, weight: .semibold))
            }
            Toggle(l10n.t("settings.modals.backup.auto.scheduleLabel"), isOn: Binding(
                get: { model.verge.enableAutoBackupSchedule },
                set: { value in model.setVerge(\.enableAutoBackupSchedule, value) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .font(.system(size: 12.5))
            Stepper(value: Binding(
                get: { model.verge.autoBackupIntervalHours },
                set: { value in model.setVerge(\.autoBackupIntervalHours, value) }
            ), in: 1...168) {
                HStack {
                    Text(l10n.t("native.settings.verge.intervalHours"))
                        .font(.system(size: 12.5))
                    Spacer()
                    Text("\(SettingsFormatting.number(model.verge.autoBackupIntervalHours, locale: l10n.locale)) \(l10n.t("shared.units.hours"))")
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.vergeTextSecondary)
                }
            }
            .disabled(!model.verge.enableAutoBackupSchedule)
            Toggle(l10n.t("native.settings.verge.backupOnChange"), isOn: Binding(
                get: { model.verge.autoBackupOnChange },
                set: { value in model.setVerge(\.autoBackupOnChange, value) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .font(.system(size: 12.5))
            Text(l10n.t("settings.modals.backup.auto.scheduleHelper"))
                .font(.system(size: 11))
                .foregroundStyle(Color.vergeTextTertiary)
        }
        .vergeCard(padding: 13, radius: 12)
    }

    private var localSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    Task { await model.createLocalBackup() }
                } label: {
                    if model.backupBusy {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini).scaleEffect(0.7)
                            Text(l10n.t("native.settings.verge.backupNow"))
                        }
                    } else {
                        Label(l10n.t("native.settings.verge.backupNow"), systemImage: "plus.circle")
                    }
                }
                .buttonStyle(.verge(prominent: true))
                .disabled(model.backupBusy)
                Button {
                    if let url = Panels.chooseFile(title: l10n.t("settings.modals.backup.actions.importBackup"), allowedExtensions: ["zip"]) {
                        Task { await model.importLocalBackup(from: url) }
                    }
                } label: {
                    Label(l10n.t("settings.modals.backup.actions.importBackup"), systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.verge())
                .disabled(model.backupBusy)
                Spacer()
                Button {
                    model.refreshLocalBackups()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.verge())
                .help(l10n.t("native.common.refresh"))
                .accessibilityLabel(Text(l10n.t("native.common.refresh")))
            }
            if model.localBackups.isEmpty {
                Text(l10n.t("native.settings.verge.noBackups"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.vergeTextSecondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 26)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.vergeFillSubtle))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(model.localBackups.enumerated()), id: \.element.id) { index, record in
                        backupRow(record: record, remote: false,
                            onRestore: { restoreLocal = record },
                            onExport: {
                                if let url = Panels.saveFile(title: l10n.t("settings.modals.backup.actions.exportBackup"), defaultName: record.filename, allowedExtensions: ["zip"]) {
                                    model.exportLocalBackup(named: record.filename, to: url)
                                }
                            },
                            onDelete: { deleteLocal = record }
                        )
                        if index < model.localBackups.count - 1 { Divider().opacity(0.5) }
                    }
                }
                .vergeCard(padding: 12, radius: 12)
            }
        }
    }

    private var webDAVSection: some View {
        VStack(alignment: .leading, spacing: 11) {
            SettingsField(l10n.t("native.settings.verge.webdavUrl")) {
                TextField("https://dav.example.com/backups/", text: $webdavURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .accessibilityLabel(Text(l10n.t("native.settings.verge.webdavUrl")))
            }
            HStack(alignment: .bottom, spacing: 10) {
                SettingsField(l10n.t("native.settings.verge.webdavUsername")) {
                    TextField(l10n.t("settings.modals.backup.fields.username"), text: $username)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text(l10n.t("native.settings.verge.webdavUsername")))
                }
                SettingsField(l10n.t("native.settings.verge.webdavPassword")) {
                    SecureField("••••••••", text: $password)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(Text(l10n.t("native.settings.verge.webdavPassword")))
                }
            }
            HStack(spacing: 8) {
                Button {
                    guard !savingConfig, !model.backupBusy else { return }
                    savingConfig = true
                    Task {
                        let saved = await model.saveWebDAVConfig(url: webdavURL, username: username, password: password)
                        savingConfig = false
                        if saved {
                            webdavURL = model.verge.webdavURL
                            username = model.verge.webdavUsername
                            password = model.webDAVPassword
                        }
                    }
                } label: {
                    if savingConfig {
                        ProgressView().controlSize(.mini).scaleEffect(0.7)
                    } else {
                        Label(l10n.t("shared.actions.save"), systemImage: "checkmark")
                    }
                }
                .buttonStyle(.verge(prominent: true))
                .disabled(savingConfig || model.backupBusy)
                Button {
                    guard !savingConfig, !model.backupBusy, !webdavDirty,
                          !model.verge.webdavURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                    Task {
                        guard !savingConfig, !model.backupBusy else { return }
                        await model.refreshWebDAVBackups()
                    }
                } label: {
                    Label(l10n.t("native.settings.verge.refreshWebdav"), systemImage: "arrow.clockwise")
                }
                .buttonStyle(.verge())
                .disabled(savingConfig || model.backupBusy || webdavDirty || model.verge.webdavURL.isEmpty)
                Button {
                    guard !savingConfig, !model.backupBusy, !webdavDirty,
                          !model.verge.webdavURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                    Task {
                        await model.uploadWebDAVBackup()
                        localBackupsUpdated()
                    }
                } label: {
                    if model.backupBusy {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini).scaleEffect(0.7)
                            Text(l10n.t("native.settings.verge.uploadWebdav"))
                        }
                    } else {
                        Label(l10n.t("native.settings.verge.uploadWebdav"), systemImage: "icloud.and.arrow.up")
                    }
                }
                .buttonStyle(.verge())
                .disabled(model.backupBusy || savingConfig || webdavDirty || model.verge.webdavURL.isEmpty)
                Spacer()
            }
            if webdavDirty {
                Text(l10n.t("native.settings.verge.webdavSaveFirst"))
                    .font(.system(size: 11))
                    .foregroundStyle(Color.vergeWarning)
            }
            if model.webDAVBackups.isEmpty {
                Text(l10n.t("native.settings.verge.noBackups"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(Color.vergeTextSecondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 24)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.vergeFillSubtle))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(model.webDAVBackups.enumerated()), id: \.element.id) { index, record in
                        backupRow(record: record, remote: true,
                            onRestore: { restoreRemote = record },
                            onExport: nil,
                            onDelete: { deleteRemote = record }
                        )
                        if index < model.webDAVBackups.count - 1 { Divider().opacity(0.5) }
                    }
                }
                .vergeCard(padding: 12, radius: 12)
            }
        }
    }

    private func localBackupsUpdated() {
        model.refreshLocalBackups()
    }

    private func backupRow(record: BackupRecord, remote: Bool, onRestore: @escaping () -> Void, onExport: (() -> Void)?, onDelete: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            IconTile(systemName: remote ? "icloud" : "archivebox", tint: remote ? .vergeAccent : .vergeTeal, size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.filename)
                    .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(SettingsFormatting.dateTime(record.date, locale: l10n.locale))
                    if record.size > 0 {
                        Text("·")
                        Text(SettingsFormatting.bytes(record.size, locale: l10n.locale))
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(Color.vergeTextTertiary)
            }
            Spacer(minLength: 8)
            Button(l10n.t("native.settings.verge.restore"), action: onRestore)
                .buttonStyle(.verge())
                .disabled(model.backupBusy)
            if let onExport {
                Button(l10n.t("native.common.export"), action: onExport)
                    .buttonStyle(.verge())
            }
            Button(l10n.t("native.settings.verge.deleteBackup"), action: onDelete)
                .buttonStyle(.verge(tint: .vergeDanger))
                .disabled(model.backupBusy)
        }
        .padding(.vertical, 6)
    }
}
