import CryptoKit
import Foundation
import IOKit

/// Tells this Mac's hardware apart from another's, so settings copied by
/// Migration Assistant can be recognized (see `Config.resolveDeviceID`).
enum HardwareIdentity {
    /// A hash of the hardware UUID; nil if it can't be read. Kept in this Mac's
    /// own settings and never sent anywhere.
    static func fingerprint() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let uuid = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString,
                                                         kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String, !uuid.isEmpty else { return nil }
        return SHA256.hash(data: Data("com.tandemclip.hardware.v1|\(uuid)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
}
