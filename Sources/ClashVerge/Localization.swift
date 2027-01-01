import Foundation
import SwiftUI

/// Loads the JSON translation catalogues that ship inside the app bundle.
@MainActor
public final class Localization: ObservableObject {
    public static let shared = Localization()

    public struct Language: Identifiable, Equatable, Sendable {
        public let code: String
        public let label: String
        public var id: String { code }
    }

    public static let supportedLanguages: [Language] = [
        .init(code: "en", label: "English"),
        .init(code: "zh", label: "简体中文"),
        .init(code: "zhtw", label: "繁體中文"),
        .init(code: "jp", label: "日本語"),
        .init(code: "ko", label: "한국어"),
        .init(code: "de", label: "Deutsch"),
        .init(code: "es", label: "Español"),
        .init(code: "pt", label: "Português"),
        .init(code: "ru", label: "Русский"),
        .init(code: "fa", label: "فارسی"),
        .init(code: "ar", label: "العربية"),
        .init(code: "tr", label: "Türkçe"),
        .init(code: "id", label: "Bahasa Indonesia"),
        .init(code: "vi", label: "Tiếng Việt"),
        .init(code: "tt", label: "Татар"),
    ]

    @Published public private(set) var language: String = "en"
    /// Flattened `"page.title"` -> text tables per `"language/file"`.
    private var cache: [String: [String: String]] = [:]

    private init() {}

    public static var systemLanguage: String {
        for preferred in Locale.preferredLanguages {
            if let supported = supportedCode(for: preferred) { return supported }
        }
        return "en"
    }

    public static func normalize(_ code: String) -> String {
        supportedCode(for: code) ?? "en"
    }

    private static func supportedCode(for code: String) -> String? {
        let lower = code.lowercased().replacingOccurrences(of: "_", with: "-")
        if lower == "zhtw"
            || lower.hasPrefix("zh-hant")
            || lower.hasPrefix("zh-tw")
            || lower.hasPrefix("zh-hk")
            || lower.hasPrefix("zh-mo")
            || lower.hasPrefix("zh-cht") {
            return "zhtw"
        }
        if lower.hasPrefix("zh") { return "zh" }
        if lower.hasPrefix("ja") || lower == "jp" { return "jp" }
        let base = lower.split(separator: "-").first.map(String.init) ?? lower
        return supportedLanguages.contains { $0.code == base } ? base : nil
    }

    /// Locale identifier used for date, number and byte formatting.
    public var localeIdentifier: String {
        switch language {
        case "zh": return "zh-Hans"
        case "zhtw": return "zh-Hant"
        case "jp": return "ja"
        case "ko": return "ko"
        case "de": return "de"
        case "es": return "es"
        case "pt": return "pt"
        case "ru": return "ru"
        case "fa": return "fa"
        case "ar": return "ar"
        case "tr": return "tr"
        case "id": return "id"
        case "vi": return "vi"
        case "tt": return "tt"
        default: return "en"
        }
    }

    /// Locale corresponding to the currently selected interface language.
    public var locale: Locale {
        Locale(identifier: localeIdentifier)
    }

    /// Reading direction for the currently selected interface language.
    public var layoutDirection: LayoutDirection {
        switch language {
        case "ar", "fa": return .rightToLeft
        default: return .leftToRight
        }
    }

    public func setLanguage(_ code: String) {
        let normalized = Self.normalize(code)
        guard normalized != language || cache.isEmpty else { return }
        language = normalized
    }

    public func t(_ key: String, _ replacements: [String: String] = [:]) -> String {
        var value: String?
        for candidate in Self.fallbackChain(for: language) {
            guard let found = lookup(key, language: candidate),
                  !found.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            value = found
            break
        }
        guard var result = value else { return key.split(separator: ".").last.map(String.init) ?? key }
        for (name, replacement) in replacements {
            result = result.replacingOccurrences(of: "{{\(name)}}", with: replacement)
        }
        return result
    }

    private static func fallbackChain(for language: String) -> [String] {
        switch language {
        case "en": return ["en"]
        case "zhtw": return ["zhtw", "zh", "en"]
        default: return [language, "en"]
        }
    }

    private func lookup(_ key: String, language: String) -> String? {
        let parts = key.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let file = String(parts[0])
        let flatKey = String(parts[1])
        return load(file: file, language: language)[flatKey]
    }

    private func load(file: String, language: String) -> [String: String] {
        let cacheKey = "\(language)/\(file)"
        if let cached = cache[cacheKey] { return cached }
        let resources = AppResources.bundle
        guard let url = resources.url(forResource: file, withExtension: "json", subdirectory: "locales/\(language)"),
              let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            cache[cacheKey] = [:]
            return [:]
        }
        var flat: [String: String] = [:]
        flatten(object, prefix: "", into: &flat)
        cache[cacheKey] = flat
        return flat
    }

    private func flatten(_ object: [String: Any], prefix: String, into result: inout [String: String]) {
        for (key, value) in object {
            let path = prefix.isEmpty ? key : "\(prefix).\(key)"
            if let text = value as? String {
                result[path] = text
            } else if let nested = value as? [String: Any] {
                flatten(nested, prefix: path, into: &result)
            }
        }
    }
}

private struct LocalizationEnvironmentKey: EnvironmentKey {
    static let defaultValue: Localization? = nil
}

public extension EnvironmentValues {
    var l10n: Localization? {
        get { self[LocalizationEnvironmentKey.self] }
        set { self[LocalizationEnvironmentKey.self] = newValue }
    }
}
