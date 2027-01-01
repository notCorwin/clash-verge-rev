import Foundation
import Darwin

/// Every location the native app reads or writes.
///
/// The layout intentionally matches the previous Clash Verge data directory on macOS
/// (`~/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev`), so an
/// existing installation keeps its profiles, settings, and core binaries.
enum SecureFileSystem {
    static func ensureDirectory(_ url: URL, permissions: Int = 0o700) throws {
        let fm = FileManager.default
        var missing: [URL] = []
        var probe = url.standardizedFileURL
        while !fm.fileExists(atPath: probe.path) {
            missing.append(probe)
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        // Tighten only directories we created plus the requested final directory;
        // never chmod existing system/user ancestors.
        for directory in missing {
            try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: directory.path)
        }
        try fm.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }

    static func isRegularExecutableFile(_ url: URL) -> Bool {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return false }
        guard (info.st_mode & 0o170000) == 0o100000 else { return false }
        return access(url.path, X_OK) == 0
    }
}

public struct AppPaths: Sendable, Equatable {
    public static let releaseBundleID = "io.github.clash-verge-rev.clash-verge-rev"
    public static let developmentBundleID = "io.github.clash-verge-rev.clash-verge-rev.dev"

    public let home: URL
    public let isDevelopment: Bool

    static func resolveDevelopment(
        environment: [String: String],
        runningInAppBundle: Bool,
        isDebugBuild: Bool
    ) -> Bool {
        if environment["CLASH_VERGE_DEV"] == "1" { return true }
        if let home = environment["CLASH_VERGE_HOME"], !home.isEmpty { return true }
        // `swift run` / `make run` execute a bare binary; debug `.app` bundles
        // built by `scripts/build-app.sh debug` are also development builds.
        if !runningInAppBundle { return true }
        return isDebugBuild
    }

    private static func environmentValue(_ key: String) -> String? {
        guard let raw = getenv(key) else { return nil }
        return String(cString: raw)
    }

    public init(home: URL? = nil, isDevelopment: Bool? = nil) {
        var env: [String: String] = [:]
        if let value = Self.environmentValue("CLASH_VERGE_DEV") { env["CLASH_VERGE_DEV"] = value }
        if let value = Self.environmentValue("CLASH_VERGE_HOME") { env["CLASH_VERGE_HOME"] = value }
        let runningInAppBundle = Bundle.main.bundleURL.pathExtension == "app"
        #if DEBUG
        let isDebugBuild = true
        #else
        let isDebugBuild = _isDebugAssertConfiguration()
        #endif
        let dev = isDevelopment ?? Self.resolveDevelopment(
            environment: env,
            runningInAppBundle: runningInAppBundle,
            isDebugBuild: isDebugBuild
        )
        self.isDevelopment = dev

        if let home {
            self.home = home
        } else if let override = env["CLASH_VERGE_HOME"], !override.isEmpty {
            self.home = URL(fileURLWithPath: (override as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
            self.home = root.appendingPathComponent(dev ? Self.developmentBundleID : Self.releaseBundleID, isDirectory: true)
        }
    }

    public static var standard: AppPaths { AppPaths() }

    public var bundleID: String { isDevelopment ? Self.developmentBundleID : Self.releaseBundleID }

    public var configFile: URL { home.appendingPathComponent("verge.yaml") }
    public var clashFile: URL { home.appendingPathComponent("config.yaml") }
    public var profilesFile: URL { home.appendingPathComponent("profiles.yaml") }
    public var runtimeConfigFile: URL { home.appendingPathComponent("clash-verge.yaml") }
    public var dnsConfigFile: URL { home.appendingPathComponent("dns_config.yaml") }
    public var profilesDirectory: URL { home.appendingPathComponent("profiles", isDirectory: true) }
    public var logsDirectory: URL { home.appendingPathComponent("logs", isDirectory: true) }
    public var iconsDirectory: URL { home.appendingPathComponent("icons", isDirectory: true) }
    public var coreDirectory: URL { home.appendingPathComponent("cores", isDirectory: true) }
    public var latestLogFile: URL { logsDirectory.appendingPathComponent("latest.log") }
    public var coreLogFile: URL { logsDirectory.appendingPathComponent("core.log") }
    public var backupsDirectory: URL {
        home.appendingPathComponent(isDevelopment ? "clash-verge-rev-backup-dev" : "clash-verge-rev-backup", isDirectory: true)
    }
    public var downloadedCoresDirectory: URL {
        home.deletingLastPathComponent()
            .appendingPathComponent("\(bundleID)-cores", isDirectory: true)
    }

    public func profileFile(named name: String) -> URL {
        profilesDirectory.appendingPathComponent(name)
    }

    public func ensureDirectories() throws {
        for directory in [home, profilesDirectory, logsDirectory, iconsDirectory, coreDirectory, backupsDirectory] {
            try SecureFileSystem.ensureDirectory(directory, permissions: 0o700)
        }
    }

    private static func isValidCoreExecutable(_ url: URL) -> Bool {
        do {
            try CoreManager.validateExecutable(at: url)
            return true
        } catch {
            return false
        }
    }

    /// Finds a usable mihomo binary. An explicit `CLASH_VERGE_CORE` always wins and,
    /// when invalid, returns `nil` rather than silently falling back to other candidates.
    /// Other candidates that fail Mach-O/architecture/signature validation are skipped.
    public func locateCore(named name: String = "verge-mihomo") -> URL? {
        if let explicit = Self.environmentValue("CLASH_VERGE_CORE"), !explicit.isEmpty {
            let url = URL(fileURLWithPath: (explicit as NSString).expandingTildeInPath)
            guard Self.isValidCoreExecutable(url) else { return nil }
            return url.standardizedFileURL
        }

        var candidates: [URL] = []
        let executableDirectory = Bundle.main.executableURL?.deletingLastPathComponent()
        if let executableDirectory {
            candidates.append(executableDirectory.appendingPathComponent(name))
            candidates.append(executableDirectory.appendingPathComponent("mihomo"))
            candidates.append(executableDirectory.deletingLastPathComponent().appendingPathComponent("Resources").appendingPathComponent(name))
        }
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent(name))
            candidates.append(resources.appendingPathComponent("mihomo"))
            candidates.append(resources.appendingPathComponent("bin/\(name)"))
        }
        // A core explicitly chosen in the app lives in `cores/mihomo` and wins over
        // previously downloaded release/alpha builds.
        candidates.append(coreDirectory.appendingPathComponent("mihomo"))
        candidates.append(coreDirectory.appendingPathComponent(name))
        candidates.append(downloadedCoresDirectory.appendingPathComponent(name))

        if isDevelopment {
            // Development checkouts may stage a sidecar in the repository root and
            // additionally fall back to Homebrew / PATH.
            let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            candidates.append(cwd.appendingPathComponent("Resources/\(name)"))
            candidates.append(cwd.appendingPathComponent("bin/\(name)"))
            candidates.append(URL(fileURLWithPath: "/opt/homebrew/bin/mihomo"))
            candidates.append(URL(fileURLWithPath: "/usr/local/bin/mihomo"))
            candidates.append(URL(fileURLWithPath: "/usr/bin/mihomo"))
            if let path = Self.environmentValue("PATH") {
                for directory in path.split(separator: ":") {
                    candidates.append(URL(fileURLWithPath: String(directory)).appendingPathComponent(name))
                    candidates.append(URL(fileURLWithPath: String(directory)).appendingPathComponent("mihomo"))
                }
            }
        } else {
            // Release builds never search the working directory or PATH, which could
            // be influenced by whoever launched the app. Only fixed system locations
            // and bundled/app-managed cores are considered.
            candidates.append(URL(fileURLWithPath: "/opt/homebrew/bin/mihomo"))
            candidates.append(URL(fileURLWithPath: "/usr/local/bin/mihomo"))
            candidates.append(URL(fileURLWithPath: "/usr/bin/mihomo"))
        }

        var seen = Set<String>()
        for candidate in candidates where seen.insert(candidate.path).inserted {
            if Self.isValidCoreExecutable(candidate) {
                return candidate.standardizedFileURL
            }
        }
        return nil
    }
}
