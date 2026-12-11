import Foundation
import CoreWLAN
import CoreLocation

/// "Sync only on these Wi-Fi networks." Auto-pauses when the current SSID isn't
/// in the allowlist.
///
/// Caveat: on macOS 14+, reading the SSID requires Location authorization. If we
/// can't read it (no permission, or wired/VPN), sync **pauses** (fails closed)
/// unless the user turned on "allow when the network can't be read"
/// (`wifiFailOpen`). The Settings window surfaces that Location is needed.
enum NetworkGuard {
    /// The SSID read is cached briefly: it's consulted on every inbound
    /// message and menu rebuild, and the fallback spawns `ipconfig`, which
    /// must not run synchronously on the main thread each time.
    static let ssidCacheTTL: Double = 5
    nonisolated(unsafe) private static var ssidCache: (value: String?, at: Double)?
    private static let ssidCacheLock = NSLock()

    static func currentSSID() -> String? {
        cachedSSID(now: Date().timeIntervalSince1970, read: readSSID)
    }

    /// Return the cached SSID if it's younger than `ssidCacheTTL`, else call
    /// `read` and cache the result (nil included).
    static func cachedSSID(now: Double, read: () -> String?) -> String? {
        ssidCacheLock.lock()
        if let c = ssidCache, now - c.at < ssidCacheTTL, now >= c.at {
            ssidCacheLock.unlock()
            return c.value
        }
        ssidCacheLock.unlock()
        let value = read()
        ssidCacheLock.lock()
        ssidCache = (value, now)
        ssidCacheLock.unlock()
        return value
    }

    /// Forget the cached SSID (network path changed, or a test).
    static func invalidateSSIDCache() {
        ssidCacheLock.lock(); ssidCache = nil; ssidCacheLock.unlock()
    }

    private static func readSSID() -> String? {
        // Primary: CoreWLAN (needs Location auth on modern macOS).
        if let s = CWWiFiClient.shared().interface()?.ssid(), !s.isEmpty { return s }
        // Fallback that does NOT need Location: parse `ipconfig getsummary`.
        return ssidFromIpconfig()
    }

    /// Read the Wi-Fi SSID via `/usr/sbin/ipconfig getsummary <iface>` — works
    /// without Location permission (which CoreWLAN's ssid() requires and which
    /// re-signing the app resets). Returns nil off Wi-Fi.
    private static func ssidFromIpconfig() -> String? {
        let iface = CWWiFiClient.shared().interface()?.interfaceName ?? "en0"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/ipconfig")
        proc.arguments = ["getsummary", iface]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard let out = String(data: data, encoding: .utf8) else { return nil }
        for raw in out.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("SSID : ") {
                let name = String(line.dropFirst("SSID : ".count)).trimmingCharacters(in: .whitespaces)
                return name.isEmpty ? nil : name
            }
        }
        return nil
    }

    /// Whether we currently hold Location authorization (required to read SSID).
    static var locationAuthorized: Bool {
        switch LocationAuthorizer.shared.status {
        case .authorizedAlways, .authorized: return true
        default: return false
        }
    }

    /// True for the placeholder macOS returns in place of a network's name
    /// when the app has no Location permission. Every such network looks the
    /// same, so it identifies none of them.
    static func isHiddenName(_ ssid: String) -> Bool { ssid == "<redacted>" }

    static func syncAllowed(_ config: Config) -> Bool {
        guard config.networkAllowlistEnabled else { return true }
        let allowed = syncAllowed(ssid: currentSSID(), allowed: config.allowedSSIDs,
                                  failOpen: config.wifiFailOpen)
        if !allowed { Log.trace("net", "Wi-Fi not allowed or not verifiable — sync paused") }
        return allowed
    }

    /// The allowlist's verdict on a network. An empty list allows nothing. A
    /// name we can't read (or that macOS hides) is unverifiable, so sync pauses
    /// unless the user opted to allow that; a readable name must be on the list.
    ///
    /// Versions up to 0.25.7 let "Add current network" put the hidden-name
    /// placeholder itself on the list. Those entries still admit hidden
    /// networks, as they always have, until the user removes them.
    static func syncAllowed(ssid: String?, allowed: [String], failOpen: Bool) -> Bool {
        guard !allowed.isEmpty else { return false }
        guard let ssid, !ssid.isEmpty else { return failOpen }
        return allowed.contains(ssid) || (failOpen && isHiddenName(ssid))
    }
}

/// Requests + tracks Location authorization so CoreWLAN can return the SSID.
/// macOS gates `ssid()` behind Location; without this the name reads as nil and
/// "Add current network" silently does nothing.
final class LocationAuthorizer: NSObject, CLLocationManagerDelegate, @unchecked Sendable {
    static let shared = LocationAuthorizer()
    private let manager = CLLocationManager()
    private let lock = NSLock()
    private var pending: [@Sendable (Bool) -> Void] = []

    override init() {
        super.init()
        manager.delegate = self
    }

    var status: CLAuthorizationStatus { manager.authorizationStatus }

    /// Ensure we're authorized, prompting once if undetermined, then call back on
    /// the main thread with the result.
    func ensureAuthorized(_ completion: @escaping @Sendable (Bool) -> Void) {
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorized:
            completion(true)
        case .notDetermined:
            lock.lock()
            pending.append(completion)
            lock.unlock()
            manager.requestWhenInUseAuthorization()
        default:
            completion(false)
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard manager.authorizationStatus != .notDetermined else { return }
        let ok = manager.authorizationStatus == .authorizedAlways
            || manager.authorizationStatus == .authorized
        lock.lock()
        let waiters = pending
        pending = []
        lock.unlock()
        DispatchQueue.main.async { waiters.forEach { $0(ok) } }
    }
}
