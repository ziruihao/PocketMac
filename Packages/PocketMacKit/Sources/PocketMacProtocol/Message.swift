import Foundation

public enum PocketMacWire {
    public static let magic: UInt16 = 0x504D // "PM"
    public static let version: UInt8 = 2
    public static let defaultPort: UInt16 = 50750
    /// Keeps every datagram under the 1280-byte IPv6 minimum MTU after UDP/IPv6
    /// headers (48), encryption (25) and a TURN Send indication (36).
    public static let maxDatagramSize = 1160
    static let headerSize = 4
}

/// The part of the client's screen that shows the desktop. The host sizes its
/// virtual display to match.
public struct Viewport: Equatable {
    /// Bumped on every change so the host can drop repeated or reordered updates.
    public var revision: UInt16
    public var widthPoints: UInt16
    public var heightPoints: UInt16
    /// Pixels per point on the client screen (3 on current iPhones).
    public var scale: Float

    public init(revision: UInt16, widthPoints: UInt16, heightPoints: UInt16, scale: Float) {
        self.revision = revision
        self.widthPoints = widthPoints
        self.heightPoints = heightPoints
        self.scale = scale
    }

    public var pixelWidth: Int { Int((Float(widthPoints) * scale).rounded()) }
    public var pixelHeight: Int { Int((Float(heightPoints) * scale).rounded()) }

    /// RFC 1982-style comparison so the 16-bit revision can wrap.
    public func isNewer(than other: Viewport) -> Bool {
        Int16(bitPattern: revision &- other.revision) > 0
    }

    public func sameGeometry(as other: Viewport) -> Bool {
        widthPoints == other.widthPoints && heightPoints == other.heightPoints && scale == other.scale
    }
}

public struct Hello: Equatable {
    /// Largest stream size the client wants, in pixels.
    public var maxStreamWidth: UInt16
    public var maxStreamHeight: UInt16
    public var deviceName: String
    public var viewport: Viewport

    public init(maxStreamWidth: UInt16, maxStreamHeight: UInt16, deviceName: String, viewport: Viewport) {
        self.maxStreamWidth = maxStreamWidth
        self.maxStreamHeight = maxStreamHeight
        self.deviceName = deviceName
        self.viewport = viewport
    }
}

public struct HelloAck: Equatable {
    public var sessionID: UInt32
    public var streamWidth: UInt16
    public var streamHeight: UInt16
    /// The latest viewport revision the host has applied (or chosen to ignore, when mirroring).
    public var viewportRevision: UInt16
    public var hostName: String

    public init(sessionID: UInt32, streamWidth: UInt16, streamHeight: UInt16, viewportRevision: UInt16, hostName: String) {
        self.sessionID = sessionID
        self.streamWidth = streamWidth
        self.streamHeight = streamHeight
        self.viewportRevision = viewportRevision
        self.hostName = hostName
    }
}

public struct VideoFragment: Equatable {
    public static let headerSize = 4 + 2 + 2 + 1 + 8

    public var frameID: UInt32
    public var index: UInt16
    public var count: UInt16
    public var isKeyframe: Bool
    public var timestampMicros: UInt64
    public var payload: Data

    public init(frameID: UInt32, index: UInt16, count: UInt16, isKeyframe: Bool, timestampMicros: UInt64, payload: Data) {
        self.frameID = frameID
        self.index = index
        self.count = count
        self.isKeyframe = isKeyframe
        self.timestampMicros = timestampMicros
        self.payload = payload
    }
}

/// Periodic receiver statistics that drive adaptive bitrate on the host.
public struct ClientReport: Equatable {
    public var framesReceived: UInt32
    public var framesDropped: UInt32
    public var roundTripMicros: UInt32

    public init(framesReceived: UInt32, framesDropped: UInt32, roundTripMicros: UInt32) {
        self.framesReceived = framesReceived
        self.framesDropped = framesDropped
        self.roundTripMicros = roundTripMicros
    }
}

public enum Message: Equatable {
    case hello(Hello)
    case helloAck(HelloAck)
    case videoFragment(VideoFragment)
    case keyframeRequest
    case input(InputEnvelope)
    /// Cumulative acknowledgement: every reliable input with a sequence before `nextExpected` arrived.
    case inputAck(nextExpected: UInt32)
    case ping(timestampMicros: UInt64)
    case pong(timestampMicros: UInt64)
    case report(ClientReport)
    case bye
    /// Client → host whenever the desktop area changes size, e.g. on rotation.
    /// Resent until a `helloAck` echoes its revision.
    case viewport(Viewport)
    /// Host → client. `focused` is true when the Accessibility focused element is a
    /// text input. `generation` increments when that element changes, including
    /// from one text field to another, so a resent copy does not look new.
    case textInputFocus(focused: Bool, generation: UInt32, tools: Bool = false, canClear: Bool = false)

    private enum TypeCode: UInt8 {
        case hello = 1, helloAck, videoFragment, keyframeRequest, input, inputAck, ping, pong, report, bye, viewport
        case textInputFocus
    }

    public func encode() -> Data {
        var w = ByteWriter()
        w.write(PocketMacWire.magic)
        w.write(PocketMacWire.version)
        switch self {
        case let .hello(h):
            w.write(TypeCode.hello.rawValue)
            w.write(h.maxStreamWidth)
            w.write(h.maxStreamHeight)
            w.writeString(h.deviceName)
            h.viewport.encode(into: &w)
        case let .helloAck(a):
            w.write(TypeCode.helloAck.rawValue)
            w.write(a.sessionID)
            w.write(a.streamWidth)
            w.write(a.streamHeight)
            w.write(a.viewportRevision)
            w.writeString(a.hostName)
        case let .videoFragment(f):
            w.write(TypeCode.videoFragment.rawValue)
            w.write(f.frameID)
            w.write(f.index)
            w.write(f.count)
            w.write(f.isKeyframe)
            w.write(f.timestampMicros)
            w.writeBytes(f.payload)
        case .keyframeRequest:
            w.write(TypeCode.keyframeRequest.rawValue)
        case let .input(envelope):
            w.write(TypeCode.input.rawValue)
            switch envelope.delivery {
            case .unreliable:
                w.write(false)
                w.write(UInt32(0))
            case let .reliable(sequence):
                w.write(true)
                w.write(sequence)
            }
            envelope.event.encode(into: &w)
        case let .inputAck(nextExpected):
            w.write(TypeCode.inputAck.rawValue)
            w.write(nextExpected)
        case let .ping(t):
            w.write(TypeCode.ping.rawValue)
            w.write(t)
        case let .pong(t):
            w.write(TypeCode.pong.rawValue)
            w.write(t)
        case let .report(r):
            w.write(TypeCode.report.rawValue)
            w.write(r.framesReceived)
            w.write(r.framesDropped)
            w.write(r.roundTripMicros)
        case .bye:
            w.write(TypeCode.bye.rawValue)
        case let .viewport(v):
            w.write(TypeCode.viewport.rawValue)
            v.encode(into: &w)
        case let .textInputFocus(focused, generation, tools, canClear):
            w.write(TypeCode.textInputFocus.rawValue)
            w.write(focused)
            w.write(generation)
            // Older clients read only the prefix. Never send new reliable input
            // kinds to a host that hasn't advertised support for them.
            w.write(tools)
            w.write(canClear)
        }
        return w.data
    }

    public static func decode(_ data: Data) throws -> Message {
        var r = ByteReader(data)
        guard try r.readUInt16() == PocketMacWire.magic else { throw WireError.badMagic }
        let version = try r.readUInt8()
        guard version == PocketMacWire.version else { throw WireError.unsupportedVersion(version) }
        let rawType = try r.readUInt8()
        guard let type = TypeCode(rawValue: rawType) else { throw WireError.unknownMessageType(rawType) }

        switch type {
        case .hello:
            return .hello(Hello(
                maxStreamWidth: try r.readUInt16(),
                maxStreamHeight: try r.readUInt16(),
                deviceName: try r.readString(),
                viewport: try Viewport.decode(from: &r)
            ))
        case .helloAck:
            return .helloAck(HelloAck(
                sessionID: try r.readUInt32(),
                streamWidth: try r.readUInt16(),
                streamHeight: try r.readUInt16(),
                viewportRevision: try r.readUInt16(),
                hostName: try r.readString()
            ))
        case .videoFragment:
            let frameID = try r.readUInt32()
            let index = try r.readUInt16()
            let count = try r.readUInt16()
            guard count > 0, index < count else { throw WireError.invalidValue }
            return .videoFragment(VideoFragment(
                frameID: frameID,
                index: index,
                count: count,
                isKeyframe: try r.readBool(),
                timestampMicros: try r.readUInt64(),
                payload: r.readRemaining()
            ))
        case .keyframeRequest:
            return .keyframeRequest
        case .input:
            let reliable = try r.readBool()
            let sequence = try r.readUInt32()
            let event = try InputEvent.decode(from: &r)
            return .input(InputEnvelope(delivery: reliable ? .reliable(sequence: sequence) : .unreliable, event: event))
        case .inputAck:
            return .inputAck(nextExpected: try r.readUInt32())
        case .ping:
            return .ping(timestampMicros: try r.readUInt64())
        case .pong:
            return .pong(timestampMicros: try r.readUInt64())
        case .report:
            return .report(ClientReport(
                framesReceived: try r.readUInt32(),
                framesDropped: try r.readUInt32(),
                roundTripMicros: try r.readUInt32()
            ))
        case .bye:
            return .bye
        case .viewport:
            return .viewport(try Viewport.decode(from: &r))
        case .textInputFocus:
            let focused = try r.readBool()
            let generation = try r.readUInt32()
            let tools = r.remaining > 0 ? try r.readBool() : false
            return .textInputFocus(focused: focused, generation: generation, tools: tools,
                                   canClear: r.remaining > 0 ? try r.readBool() : false)
        }
    }
}

extension Viewport {
    func encode(into w: inout ByteWriter) {
        w.write(revision)
        w.write(widthPoints)
        w.write(heightPoints)
        w.write(scale)
    }

    static func decode(from r: inout ByteReader) throws -> Viewport {
        let viewport = Viewport(
            revision: try r.readUInt16(),
            widthPoints: try r.readUInt16(),
            heightPoints: try r.readUInt16(),
            scale: try r.readFloat()
        )
        guard viewport.widthPoints > 0, viewport.heightPoints > 0,
              viewport.scale.isFinite, viewport.scale >= 1, viewport.scale <= 8 else {
            throw WireError.invalidValue
        }
        return viewport
    }
}
