import Foundation

/// Message kinds on the wire.
/// - `announce`: identity + clipboard *metadata* (no text). Sent on connect and
///   whenever the local clipboard changes. Populates the peer table / allowlist.
/// - `clip`: full clipboard content. Broadcast in Mirror mode, or sent as the
///   reply to a `request` in Manual mode.
/// - `request`: "send me your current clipboard" — addressed to one peer.
/// - `delete`: "remove the history item with this `hash` everywhere" — a signed
///   user action, broadcast and relayed like a clip. Older builds fail to decode
///   the unknown type and skip the frame, so this is forward-compatible.
/// - `pin` / `unpin`: a clip pinned (full content, label in `preview`) or
///   unpinned (hash only) — signed user actions, relayed like clips.
/// - `chunk`: one slice of a large clip message (see ClipChunker) — `hash`
///   is the transfer key, `chunkIndex`/`chunkTotal`/`chunkData` the slice.
enum MessageType: String, Codable { case announce, clip, request, delete, pin, unpin, chunk }

/// Wire format. JSON body, length-prefixed on the wire (see Transport). Every
/// message carries the sender's identity so peers can be listed, addressed, and
/// allow-listed. `hash` keys deduplication / echo-loop prevention.
struct Message: Codable {
    static let protocolVersion = 3

    var version: Int = Message.protocolVersion
    var type: MessageType

    // Sender identity (present on every message).
    var deviceID: String
    var deviceName: String
    var identityPublicKey: String?
    var identitySignature: String?
    /// TLS exporter for the identity-only first frame. The signature binds the
    /// claimed device key to this exact TLS connection, preventing replay.
    var channelBinding: String?

    // Clipboard payload (announce carries metadata; clip also carries content).
    var contentType: String = "text"   // richest kind label: "text"/"rich text"/"image"
    var timestamp: Double = 0
    var hash: String?
    var size: Int?
    var preview: String?   // included only when previewLevel == .preview
    var text: String?      // plain-text representation (preview / legacy)
    var parts: [ClipPart]? // full multi-representation payload on `clip`
    var files: [ClipFileWire]? // copied files, transferred by content

    // Chunked transfer of oversized clip messages (type == .chunk).
    var chunkIndex: Int?
    var chunkTotal: Int?
    var chunkData: String?     // base64 slice of the encoded inner message
}
