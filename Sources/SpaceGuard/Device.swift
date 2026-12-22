import Foundation
#if canImport(SystemConfiguration)
import SystemConfiguration
#endif

/// The name alerts use for this Mac.
enum Device {
    /// The short local host name, like "macmini" (System Settings › General › Sharing › Local hostname).
    /// Preferred over the computer name, which often holds the owner's name ("Terry's Mac mini").
    static var name: String {
        #if canImport(SystemConfiguration)
        if let local = SCDynamicStoreCopyLocalHostName(nil) as String?, !shortName(local).isEmpty { return shortName(local) }
        #endif
        return shortName(ProcessInfo.processInfo.hostName)
    }

    /// "macmini.local" → "macmini"
    static func shortName(_ host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasSuffix(".local") ? String(trimmed.dropLast(".local".count)) : trimmed
    }
}
