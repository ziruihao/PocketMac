import Foundation

/// Client side of the reliable, ordered input channel layered on UDP.
/// Every reliable event is retransmitted until a cumulative ack covers it.
public struct ReliableInputSender {
    public var retransmitIntervalMicros: UInt64

    private var nextSequence: UInt32 = 0
    private var pending: [(envelope: InputEnvelope, sequence: UInt32, lastSentMicros: UInt64)] = []

    public init(retransmitIntervalMicros: UInt64 = 40_000) {
        self.retransmitIntervalMicros = retransmitIntervalMicros
    }

    public var pendingCount: Int { pending.count }

    /// Wraps `event` for sending now. Unreliable events are returned untracked.
    public mutating func envelope(for event: InputEvent, nowMicros: UInt64) -> InputEnvelope {
        guard event.requiresReliableDelivery else {
            return InputEnvelope(delivery: .unreliable, event: event)
        }
        let sequence = nextSequence
        nextSequence &+= 1
        let envelope = InputEnvelope(delivery: .reliable(sequence: sequence), event: event)
        pending.append((envelope, sequence, nowMicros))
        return envelope
    }

    public mutating func acknowledge(nextExpected: UInt32) {
        pending.removeAll { SequenceNumber.isNewer(nextExpected, than: $0.sequence) }
    }

    /// Envelopes whose retransmit timer elapsed, in sequence order.
    public mutating func due(nowMicros: UInt64) -> [InputEnvelope] {
        var result: [InputEnvelope] = []
        for i in pending.indices where nowMicros &- pending[i].lastSentMicros >= retransmitIntervalMicros {
            pending[i].lastSentMicros = nowMicros
            result.append(pending[i].envelope)
        }
        return result
    }

    public mutating func reset() {
        nextSequence = 0
        pending.removeAll()
    }
}

/// Host side: delivers reliable events exactly once and in order, buffering
/// anything that arrives ahead of a gap. A lost key-down must never be
/// overtaken by its key-up, or keys would stick.
public struct OrderedReliableReceiver {
    public private(set) var nextExpected: UInt32 = 0
    private var buffered: [UInt32: InputEvent] = [:]
    public var maxBuffered: Int

    public init(maxBuffered: Int = 512) {
        self.maxBuffered = maxBuffered
    }

    public mutating func receive(sequence: UInt32, event: InputEvent) -> [InputEvent] {
        if sequence != nextExpected {
            if SequenceNumber.isNewer(sequence, than: nextExpected), buffered.count < maxBuffered {
                buffered[sequence] = event
            }
            return []
        }
        var delivered = [event]
        nextExpected &+= 1
        while let next = buffered.removeValue(forKey: nextExpected) {
            delivered.append(next)
            nextExpected &+= 1
        }
        return delivered
    }

    public mutating func reset() {
        nextExpected = 0
        buffered.removeAll()
    }
}
