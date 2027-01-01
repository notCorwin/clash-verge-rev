import Foundation
import ServiceManagement

public struct LaunchAgentPlist {
    public struct Contents: Equatable, Sendable {
        public let label: String
        public let programArguments: [String]
        public let runAtLoad: Bool

        public init(label: String, programArguments: [String], runAtLoad: Bool) {
            self.label = label
            self.programArguments = programArguments
            self.runAtLoad = runAtLoad
        }
    }

    public static func label(bundleID: String, labelSuffix: String? = nil) -> String {
        let suffix = labelSuffix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let normalized = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        return suffix.isEmpty ? normalized : "\(normalized).\(suffix)"
    }

    /// Builds a LaunchAgent property list that runs the given executable at login.
    public static func make(bundleID: String, executablePath: String, labelSuffix: String? = nil) -> String {
        let label = label(bundleID: bundleID, labelSuffix: labelSuffix)
        let escapedLabel = xmlEscape(label)
        let escapedExecutable = xmlEscape(executablePath)

        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(escapedLabel)</string>
            <key>LimitLoadToSessionType</key>
            <string>Aqua</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(escapedExecutable)</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
        </dict>
        </plist>
        """
    }

    public static func parse(_ data: Data) -> Contents? {
        guard let object = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = object as? [String: Any],
              let label = dictionary["Label"] as? String,
              let programArguments = dictionary["ProgramArguments"] as? [String],
              let runAtLoad = dictionary["RunAtLoad"] as? Bool
        else {
            return nil
        }
        return Contents(label: label, programArguments: programArguments, runAtLoad: runAtLoad)
    }

    public static func parse(_ plist: String) -> Contents? {
        parse(Data(plist.utf8))
    }

    static func xmlEscape(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

/// Enables or disables launching Clash Verge at login.
///
/// When running from a real `.app` bundle this uses `SMAppService.mainApp` (macOS 13+)
/// and migrates/removes legacy per-user LaunchAgent plists installed by older builds.
/// Otherwise (development builds, `swift run`, tests) it manages a per-user LaunchAgent plist
/// with a development-scoped bundle identifier/label; it never bootstraps the job immediately
/// so enabling does not spawn a second application instance.
public final class LaunchAtLoginService: @unchecked Sendable {
    public static let shared = LaunchAtLoginService()

    public enum Status: String, Equatable, Sendable {
        case disabled
        case enabled
        case requiresApproval
        case unavailable

        public var isEnabled: Bool { self == .enabled }
        public var requiresApproval: Bool { self == .requiresApproval }
    }

    private struct LegacyDescriptor {
        let url: URL
        let expectedBundleID: String
        let requireExactExecutable: Bool
        let requireExactLabel: Bool
    }

    private let fileManager: FileManager
    private let homeDirectory: URL
    private let bundleID: String
    private let executablePath: String
    private let labelSuffix: String?
    private let usesServiceManagement: Bool
    private let managesLaunchctl: Bool
    private let managesRealLaunchd: Bool

    public init(
        fileManager: FileManager = .default,
        homeDirectory: URL? = nil,
        useServiceManagement: Bool? = nil,
        bundleID: String? = nil,
        executablePath: String? = nil,
        labelSuffix: String? = nil
    ) {
        self.fileManager = fileManager
        self.homeDirectory = homeDirectory ?? fileManager.homeDirectoryForCurrentUser
        let runningFromAppBundle = Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
        let defaultBundleID: String
        if runningFromAppBundle {
            defaultBundleID = Bundle.main.bundleIdentifier ?? AppPaths.releaseBundleID
        } else {
            defaultBundleID = AppPaths.developmentBundleID
        }
        self.bundleID = bundleID ?? defaultBundleID
        self.executablePath = executablePath
            ?? Bundle.main.executablePath
            ?? CommandLine.arguments.first
            ?? "/Applications/Clash Verge.app/Contents/MacOS/ClashVerge"
        self.labelSuffix = labelSuffix

        let resolvedUseSM = useServiceManagement ?? runningFromAppBundle
        self.usesServiceManagement = resolvedUseSM

        // Only poke the real launchd when we are managing the real ~/Library/LaunchAgents directory.
        let standardHome = fileManager.homeDirectoryForCurrentUser.standardizedFileURL
        let resolvedHome = (homeDirectory ?? standardHome).standardizedFileURL
        self.managesLaunchctl = !resolvedUseSM && resolvedHome == standardHome
        self.managesRealLaunchd = resolvedHome == standardHome
    }

    public var label: String {
        LaunchAgentPlist.label(bundleID: bundleID, labelSuffix: labelSuffix)
    }

    public var launchAgentURL: URL {
        homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(label).plist")
    }

    public var isEnabled: Bool {
        status == .enabled
    }

    public var requiresApproval: Bool {
        status == .requiresApproval
    }

    public var status: Status {
        if usesServiceManagement {
            let hadLegacy = (try? cleanupLegacyLaunchAgents()) ?? false
            if hadLegacy {
                let current = SMAppService.mainApp.status
                if current == .notRegistered || current == .notFound {
                    // Preserve an enabled legacy login item by moving it to SMAppService.
                    do { try SMAppService.mainApp.register() } catch {}
                }
            }
            return Self.map(SMAppService.mainApp.status)
        }

        _ = try? cleanupLegacyLaunchAgents()
        return isLaunchAgentConfigured ? .enabled : .disabled
    }

    public func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    public func setEnabled(_ enabled: Bool) throws {
        if usesServiceManagement {
            _ = try cleanupLegacyLaunchAgents()
            try setServiceManagementEnabled(enabled)
        } else {
            _ = try cleanupLegacyLaunchAgents()
            try setLaunchAgentEnabled(enabled)
        }
    }

    // MARK: SMAppService

    private static func map(_ smStatus: SMAppService.Status) -> Status {
        switch smStatus {
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        case .notRegistered:
            return .disabled
        case .notFound:
            return .unavailable
        @unknown default:
            return .disabled
        }
    }

    private func setServiceManagementEnabled(_ enabled: Bool) throws {
        let service = SMAppService.mainApp
        if enabled {
            switch service.status {
            case .enabled:
                return
            case .requiresApproval:
                SMAppService.openSystemSettingsLoginItems()
                throw AppError("Launch at login requires approval in System Settings → General → Login Items. Opening System Settings for you.")
            default:
                break
            }
            do {
                try service.register()
            } catch {
                if service.status == .requiresApproval || Self.isApprovalError(error) {
                    SMAppService.openSystemSettingsLoginItems()
                    throw AppError("Launch at login requires approval in System Settings → General → Login Items. \(error.localizedDescription)")
                }
                if service.status == .enabled || Self.isAlreadyRegisteredError(error) {
                    return
                }
                throw AppError(Self.readableError(error, action: "enable"))
            }
            if service.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
                throw AppError("Launch at login requires approval in System Settings → General → Login Items. Open System Settings and allow Clash Verge.")
            }
        } else {
            let current = service.status
            if current == .notRegistered || current == .notFound { return }
            do {
                try service.unregister()
            } catch {
                if Self.isJobNotFoundError(error) { return }
                throw AppError(Self.readableError(error, action: "disable"))
            }
        }
    }

    private static func isApprovalError(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        return text.contains("denied") || text.contains("approval") || text.contains("not approved") || text.contains("kSMErrorLaunchDeniedByUser")
    }

    private static func isAlreadyRegisteredError(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        return text.contains("already registered") || text.contains("already exists")
    }

    private static func isJobNotFoundError(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        return text.contains("not found") || text.contains("no such") || text.contains("not registered")
    }

    private static func readableError(_ error: Error, action: String) -> String {
        let detail = error.localizedDescription
        let lower = detail.lowercased()
        if lower.contains("signature") || lower.contains("code sign") {
            return "Unable to \(action) launch at login: the app must be validly signed. \(detail)"
        }
        if lower.contains("denied") || lower.contains("approval") {
            return "Unable to \(action) launch at login: approval is required in System Settings → General → Login Items. \(detail)"
        }
        return "Unable to \(action) launch at login: \(detail)"
    }

    // MARK: LaunchAgent plist

    private var isLaunchAgentConfigured: Bool {
        guard let data = try? Data(contentsOf: launchAgentURL),
              let contents = LaunchAgentPlist.parse(data),
              contents.label == label,
              contents.runAtLoad
        else {
            return false
        }
        return Self.matchesExecutable(
            contents,
            executablePath: executablePath,
            requireExact: true
        )
    }

    private func setLaunchAgentEnabled(_ enabled: Bool) throws {
        let url = launchAgentURL
        if enabled {
            do {
                let directory = url.deletingLastPathComponent()
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                let plist = LaunchAgentPlist.make(bundleID: bundleID, executablePath: executablePath, labelSuffix: labelSuffix)
                guard let data = plist.data(using: .utf8) else {
                    throw AppError("Unable to encode launch agent plist as UTF-8.")
                }
                if managesLaunchctl {
                    // Remove a stale loaded job before replacing the plist so the next login
                    // loads the new definition. Deliberately do not bootstrap: the plist has
                    // RunAtLoad and bootstrapping now would immediately launch a second copy.
                    try bootout(label: label)
                }
                try data.write(to: url, options: .atomic)
            } catch let error as AppError {
                throw error
            } catch {
                throw AppError("Unable to write launch agent: \(error.localizedDescription)")
            }
        } else {
            if managesLaunchctl {
                try bootout(label: label)
            }
            if fileManager.fileExists(atPath: url.path) {
                do {
                    try fileManager.removeItem(at: url)
                } catch {
                    throw AppError("Unable to remove launch agent: \(error.localizedDescription)")
                }
            }
        }
    }

    private func bootout(label: String) throws {
        let result: CommandResult
        do {
            result = try ProcessExecution.run(
                executable: "/bin/launchctl",
                arguments: ["bootout", "gui/\(getuid())/\(label)"]
            )
        } catch {
            throw AppError("Unable to stop launch agent \(label): \(error.localizedDescription)")
        }
        if result.status == 0 { return }
        if Self.isBenignBootoutFailure(result) { return }
        let detail = [result.stderr, result.stdout]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        if let detail {
            throw AppError("Unable to stop launch agent \(label) (exit \(result.status)): \(detail)")
        }
        throw AppError("Unable to stop launch agent \(label) with exit status \(result.status).")
    }

    static func isBenignBootoutFailure(_ result: CommandResult) -> Bool {
        guard result.status != 0 else { return true }
        let message = (result.stderr + "\n" + result.stdout).lowercased()
        let benignMarkers = [
            "could not find service",
            "no such process",
            "not loaded",
            "service not found",
            "no such file or directory",
            "not find specified service",
        ]
        return benignMarkers.contains { message.contains($0) }
    }

    // MARK: Legacy LaunchAgent migration

    static func legacyLaunchAgentBelongsToApplication(
        _ contents: LaunchAgentPlist.Contents,
        bundleID: String,
        executablePath: String,
        requireExactExecutable: Bool = false,
        requireExactLabel: Bool = false
    ) -> Bool {
        let labelMatches = requireExactLabel
            ? contents.label == bundleID
            : (contents.label == bundleID || contents.label.hasPrefix(bundleID + "."))
        guard labelMatches else { return false }
        return matchesExecutable(
            contents,
            executablePath: executablePath,
            requireExact: requireExactExecutable
        )
    }

    static func matchesExecutable(
        _ contents: LaunchAgentPlist.Contents,
        executablePath: String,
        requireExact: Bool
    ) -> Bool {
        guard let program = contents.programArguments.first, !program.isEmpty else { return false }
        let actual = URL(fileURLWithPath: program).standardizedFileURL.path
        let expected = URL(fileURLWithPath: executablePath).standardizedFileURL.path
        if actual == expected { return true }
        if requireExact { return false }
        if let actualBundle = appBundlePath(actual), let expectedBundle = appBundlePath(expected), actualBundle == expectedBundle {
            return true
        }
        // The application may have been moved/renamed; a matching executable name inside
        // an .app bundle combined with our bundle identifier is safe to migrate.
        if actual.hasSuffix("/" + URL(fileURLWithPath: expected).lastPathComponent),
           actual.contains(".app/Contents/MacOS/"),
           expected.contains(".app/Contents/MacOS/") {
            return true
        }
        return false
    }

    private static func appBundlePath(_ path: String) -> String? {
        guard let range = path.range(of: ".app/") else { return nil }
        return String(path[..<range.lowerBound]) + ".app"
    }

    private func legacyDescriptors() -> [LegacyDescriptor] {
        let launchAgents = homeDirectory
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("LaunchAgents", isDirectory: true)
        var descriptors: [LegacyDescriptor] = []
        var seen = Set<String>()

        func append(_ url: URL, expectedBundleID: String, exactExecutable: Bool, exactLabel: Bool) {
            if seen.insert(url.standardizedFileURL.path).inserted {
                descriptors.append(LegacyDescriptor(
                    url: url,
                    expectedBundleID: expectedBundleID,
                    requireExactExecutable: exactExecutable,
                    requireExactLabel: exactLabel
                ))
            }
        }

        if usesServiceManagement {
            for name in [bundleID, label] {
                append(
                    launchAgents.appendingPathComponent("\(name).plist"),
                    expectedBundleID: bundleID,
                    exactExecutable: false,
                    exactLabel: false
                )
            }
        } else if bundleID != AppPaths.releaseBundleID {
            // Earlier development builds wrote the release bundle identifier's plist.
            // Only clean it up if its program points at this exact development executable.
            append(
                launchAgents.appendingPathComponent("\(AppPaths.releaseBundleID).plist"),
                expectedBundleID: AppPaths.releaseBundleID,
                exactExecutable: true,
                exactLabel: true
            )
        }
        return descriptors
    }

    @discardableResult
    private func cleanupLegacyLaunchAgents() throws -> Bool {
        var removedAny = false
        for descriptor in legacyDescriptors() {
            guard fileManager.fileExists(atPath: descriptor.url.path) else { continue }
            guard let data = try? Data(contentsOf: descriptor.url),
                  let contents = LaunchAgentPlist.parse(data),
                  Self.legacyLaunchAgentBelongsToApplication(
                      contents,
                      bundleID: descriptor.expectedBundleID,
                      executablePath: executablePath,
                      requireExactExecutable: descriptor.requireExactExecutable,
                      requireExactLabel: descriptor.requireExactLabel
                  )
            else {
                // Not our plist (or unreadable): leave it untouched.
                continue
            }
            if managesRealLaunchd {
                try bootout(label: contents.label)
            }
            do {
                try fileManager.removeItem(at: descriptor.url)
            } catch {
                throw AppError("Unable to remove legacy launch agent: \(error.localizedDescription)")
            }
            removedAny = true
        }
        return removedAny
    }
}
