import Foundation
import NetworkExtension
import ClashVergeTunnelShared

// Entry point for the macOS system extension (CFBundlePackageType = SYSX). It hands control
// to NetworkExtension, which instantiates ClashVergeTransparentProxyProvider from Info.plist.
autoreleasepool {
    ExtensionLog.info("Clash Verge network extension process starting.")
    NEProvider.startSystemExtensionMode()
}
dispatchMain()
