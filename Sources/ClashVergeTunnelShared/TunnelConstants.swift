import Foundation

/// Identifiers and limits shared by the app, the network extension and configuration rendering.
public enum TunnelConstants {
    public static let extensionBundleIdentifier = "io.github.clash-verge-rev.clash-verge-rev.network-extension"
    public static let providerClass = "ClashVergeNetworkExtension.ClashVergeTransparentProxyProvider"

    /// Loopback port where mihomo exposes its DNS server while TUN mode is on.
    public static let networkExtensionDNSPort = 10_553
    public static let developmentNetworkExtensionDNSPort = 10_554

    public static func dnsPort(isDevelopment: Bool) -> Int {
        isDevelopment ? developmentNetworkExtensionDNSPort : networkExtensionDNSPort
    }
}
