import XCTest
import AppKit
import CryptoKit
@testable import tandemclip

/// Everything a test needs to run without touching the user's own settings,
/// Keychain, clipboard, saved pins or received files. The Keychain half is
/// automatic: `KeychainStore` is in memory whenever XCTest is loaded.

/// Settings that live only in this object. A real `UserDefaults(suiteName:)`
/// would leave a plist in ~/Library/Preferences for every test.
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Any] = [:]

    init() { super.init(suiteName: nil)! }

    override func object(forKey key: String) -> Any? {
        lock.lock(); defer { lock.unlock() }
        return values[key]
    }
    override func set(_ value: Any?, forKey key: String) {
        lock.lock(); values[key] = value; lock.unlock()
    }
    override func removeObject(forKey key: String) { set(nil as Any?, forKey: key) }
    override func set(_ value: Bool, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Int, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Double, forKey key: String) { set(value as Any?, forKey: key) }
    override func string(forKey key: String) -> String? { object(forKey: key) as? String }
    override func bool(forKey key: String) -> Bool { object(forKey: key) as? Bool ?? false }
    override func integer(forKey key: String) -> Int { object(forKey: key) as? Int ?? 0 }
    override func double(forKey key: String) -> Double { object(forKey: key) as? Double ?? 0 }
    override func data(forKey key: String) -> Data? { object(forKey: key) as? Data }
    override func array(forKey key: String) -> [Any]? { object(forKey: key) as? [Any] }
    override func stringArray(forKey key: String) -> [String]? { object(forKey: key) as? [String] }
    override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
}

extension Config {
    /// A Config with factory-default settings that nothing else shares.
    static func isolated(defaults: UserDefaults = MemoryDefaults(), environment: [String: String] = [:],
                         bootstrapFile: URL? = nil, hardwareFingerprint: String? = "test-hardware") -> Config {
        Config(defaults: defaults, environment: environment, bootstrapFile: bootstrapFile,
               hardwareFingerprint: hardwareFingerprint)
    }
}

extension DeviceIdentity {
    /// A peer Mac: its own key, different from this Mac's.
    static func peer() -> DeviceIdentity { DeviceIdentity(privateKey: Curve25519.Signing.PrivateKey()) }
}

@MainActor
extension ClipboardWatcher {
    static func isolated() -> ClipboardWatcher {
        let watcher = ClipboardWatcher(pasteboard: .withUniqueName())
        watcher.receivedRoot = TestFiles.directory("Received")
        return watcher
    }
}

@MainActor
extension SyncEngine {
    /// An engine on its own pasteboard, pins file and received-files folder.
    static func isolated(config: Config = .isolated()) -> SyncEngine {
        SyncEngine(config: config, watcher: .isolated(),
                   pinsURL: TestFiles.directory("pins").appendingPathComponent("pins.json"))
    }

    var pasteboard: NSPasteboard { watcher.pasteboard }

    /// Deliver a message the way Transport does, with its verified key.
    func receive(_ msg: Message) {
        transport.onMessage?(msg, DeviceIdentity.verifiedPublicKey(for: msg))
    }

    /// Copy text on this Mac, as the watcher would report it. Returns its hash.
    @discardableResult
    func copyLocally(_ text: String) -> String {
        let snap = ClipSnapshot(parts: [.text: Data(text.utf8)])
        watcher.onLocalCopy?(snap, snap.hash)
        return snap.hash
    }
}

/// Every outgoing message an engine tried to send, whether or not any Mac is
/// connected. `to` is nil for a broadcast.
@MainActor
final class SendSpy {
    private(set) var sent: [(msg: Message, to: String?)] = []
    init(_ engine: SyncEngine) {
        engine.transport.sendObserver = { [weak self] msg, to in self?.sent.append((msg, to)) }
    }
    var types: [MessageType] { sent.map(\.msg.type) }
    /// Frames that carry clipboard content.
    var content: [Message] { sent.map(\.msg).filter { [.clip, .chunk, .pin].contains($0.type) } }
    var announces: [Message] { sent.map(\.msg).filter { $0.type == .announce } }
    func clear() { sent.removeAll() }
}

/// A trusted Mac on the other end: signs what it sends with its own key.
@MainActor
struct TestPeer {
    let id: String
    let name: String
    let identity: DeviceIdentity

    init(id: String = "d-test-peer", name: String = "TestPeer", trustedBy engine: SyncEngine? = nil) {
        self.id = id; self.name = name; identity = .peer()
        if let engine { engine.config.trustedDevices[id] = identity.publicKeyBase64 }
    }

    func message(_ type: MessageType, at time: Double = Date().timeIntervalSince1970,
                 _ fill: (inout Message) -> Void = { _ in }) -> Message {
        var m = Message(type: type, deviceID: id, deviceName: name)
        m.timestamp = time
        fill(&m)
        identity.sign(&m)
        return m
    }

    func clip(_ snap: ClipSnapshot, at time: Double = Date().timeIntervalSince1970) -> Message {
        message(.clip, at: time) {
            $0.hash = snap.hash
            $0.parts = snap.wireParts
            $0.files = snap.wireFiles.isEmpty ? nil : snap.wireFiles
        }
    }

    func clip(_ text: String, at time: Double = Date().timeIntervalSince1970) -> Message {
        clip(ClipSnapshot(parts: [.text: Data(text.utf8)]), at: time)
    }
}

/// Temporary folders, all under one root that is removed when the run ends.
enum TestFiles {
    private static let root: URL = {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tandemclip-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        atexit { try? FileManager.default.removeItem(at: TestFiles.root) }
        return url
    }()

    /// A fresh folder path (its parent exists; the folder itself doesn't yet).
    static func directory(_ name: String) -> URL {
        let parent = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let dir = parent.appendingPathComponent(name, isDirectory: true)
        if name == "pins" { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        return dir
    }
}
