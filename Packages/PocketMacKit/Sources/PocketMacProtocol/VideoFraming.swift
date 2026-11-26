import Foundation

/// One encoded video access unit: 4-byte length-prefixed HEVC NAL units.
/// Keyframes carry VPS/SPS/PPS in front of their slices.
public struct EncodedFrame: Equatable {
    public var frameID: UInt32
    public var isKeyframe: Bool
    public var timestampMicros: UInt64
    public var data: Data

    public init(frameID: UInt32, isKeyframe: Bool, timestampMicros: UInt64, data: Data) {
        self.frameID = frameID
        self.isKeyframe = isKeyframe
        self.timestampMicros = timestampMicros
        self.data = data
    }
}

public enum VideoFragmenter {
    public static let maxPayloadSize = PocketMacWire.maxDatagramSize - PocketMacWire.headerSize - VideoFragment.headerSize

    public static func fragment(_ frame: EncodedFrame, maxPayloadSize: Int = maxPayloadSize) -> [VideoFragment] {
        precondition(maxPayloadSize > 0)
        let total = frame.data.count
        let count = max(1, (total + maxPayloadSize - 1) / maxPayloadSize)
        precondition(count <= Int(UInt16.max), "frame too large to fragment")
        let base = frame.data.startIndex
        return (0..<count).map { i in
            let start = base + i * maxPayloadSize
            let end = min(start + maxPayloadSize, base + total)
            return VideoFragment(
                frameID: frame.frameID,
                index: UInt16(i),
                count: UInt16(count),
                isKeyframe: frame.isKeyframe,
                timestampMicros: frame.timestampMicros,
                payload: frame.data.subdata(in: start..<end)
            )
        }
    }
}

/// Reassembles fragments into frames and decides when the decoder can no longer
/// continue without a fresh keyframe. Host frame IDs are contiguous, so any gap
/// between delivered frames means a frame was lost.
public final class FrameReassembler {
    public enum Result: Equatable {
        /// Fragment stored; the frame is not complete yet.
        case pending
        case frame(EncodedFrame)
        /// A frame was discarded because the reference chain is broken.
        case needsKeyframe
        /// Duplicate or stale fragment.
        case ignored
    }

    private struct Partial {
        var fragments: [Data?]
        var received: Int
        var isKeyframe: Bool
        var timestampMicros: UInt64
        var firstArrivalMicros: UInt64
    }

    public let maxPendingFrames: Int
    public private(set) var framesCompleted: UInt64 = 0
    public private(set) var framesDropped: UInt64 = 0
    public private(set) var awaitingKeyframe = true

    private var pending: [UInt32: Partial] = [:]
    private var lastDelivered: UInt32?

    public init(maxPendingFrames: Int = 16) {
        self.maxPendingFrames = maxPendingFrames
    }

    public func reset() {
        pending.removeAll()
        lastDelivered = nil
        awaitingKeyframe = true
    }

    public func insert(_ fragment: VideoFragment, arrivalMicros: UInt64) -> Result {
        if let last = lastDelivered, !SequenceNumber.isNewer(fragment.frameID, than: last) {
            return .ignored
        }

        var partial = pending[fragment.frameID] ?? Partial(
            fragments: Array(repeating: nil, count: Int(fragment.count)),
            received: 0,
            isKeyframe: fragment.isKeyframe,
            timestampMicros: fragment.timestampMicros,
            firstArrivalMicros: arrivalMicros
        )
        let index = Int(fragment.index)
        guard partial.fragments.count == Int(fragment.count), index < partial.fragments.count else {
            return .ignored
        }
        guard partial.fragments[index] == nil else { return .ignored }
        partial.fragments[index] = fragment.payload
        partial.received += 1

        guard partial.received == partial.fragments.count else {
            pending[fragment.frameID] = partial
            evictOverflow()
            return .pending
        }

        pending[fragment.frameID] = nil
        let frameID = fragment.frameID

        let olderPending = pending.keys.filter { SequenceNumber.isNewer(frameID, than: $0) }
        for id in olderPending { pending[id] = nil }
        framesDropped += UInt64(olderPending.count)

        let isContiguous = lastDelivered.map { frameID == $0 &+ 1 } ?? false
        if !isContiguous && !partial.isKeyframe {
            awaitingKeyframe = true
        }
        if awaitingKeyframe && !partial.isKeyframe {
            framesDropped += 1
            lastDelivered = frameID
            return .needsKeyframe
        }

        var data = Data()
        data.reserveCapacity(partial.fragments.reduce(0) { $0 + ($1?.count ?? 0) })
        for piece in partial.fragments { data.append(piece!) }

        awaitingKeyframe = false
        lastDelivered = frameID
        framesCompleted += 1
        return .frame(EncodedFrame(
            frameID: frameID,
            isKeyframe: partial.isKeyframe,
            timestampMicros: partial.timestampMicros,
            data: data
        ))
    }

    /// Drops incomplete frames older than `timeoutMicros`. Returns true when
    /// anything was dropped, meaning the caller should request a keyframe.
    /// Needed because a static screen produces no later frame to reveal the loss.
    public func expireStale(nowMicros: UInt64, timeoutMicros: UInt64) -> Bool {
        let stale = pending.filter { nowMicros &- $0.value.firstArrivalMicros > timeoutMicros }.map(\.key)
        guard !stale.isEmpty else { return false }
        for id in stale { pending[id] = nil }
        framesDropped += UInt64(stale.count)
        awaitingKeyframe = true
        return true
    }

    private func evictOverflow() {
        while pending.count > maxPendingFrames {
            guard let oldest = pending.keys.min(by: { SequenceNumber.isNewer($1, than: $0) }) else { return }
            pending[oldest] = nil
            framesDropped += 1
            awaitingKeyframe = true
        }
    }
}
