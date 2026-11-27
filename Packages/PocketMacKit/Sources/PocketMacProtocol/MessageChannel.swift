import Foundation

/// A bidirectional datagram channel carrying `Message`s between one host and
/// one client: either the encrypted ICE channel or the plaintext debug UDP one.
public protocol MessageChannel: AnyObject {
    var onMessage: ((Message) -> Void)? { get set }
    /// Called at most once when the underlying path fails. Not called after `cancel()` or `close(sending:)`.
    var onClose: ((String) -> Void)? { get set }
    var remoteDescription: String { get }
    /// True when traffic is end-to-end encrypted.
    var isEncrypted: Bool { get }

    func start()
    func send(_ message: Message)
    func send(_ messages: [Message])
    func cancel()
    /// Sends a final message, then tears the channel down shortly after.
    func close(sending message: Message)
}
