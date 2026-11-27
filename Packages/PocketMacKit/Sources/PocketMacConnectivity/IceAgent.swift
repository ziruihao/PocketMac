import Dispatch
import Foundation

/// A compact ICE (RFC 8445) agent for exactly two PocketMac peers.
///
/// - Gathers host candidates, server-reflexive candidates via STUN and a
///   relay candidate via TURN, all from one UDP socket per address family.
/// - Runs authenticated STUN connectivity checks from both sides at once, so
///   NAT bindings open in both directions (hole punching).
/// - The controlling side (the phone) nominates the best working pair with
///   USE-CANDIDATE, preferring direct paths and falling back to the relay.
///
/// Candidates are exchanged in one offer and one answer (no trickle), because
/// signaling runs through CloudKit and each extra round trip costs seconds.
/// All methods must be called on `queue`; callbacks are delivered on it.
public final class IceAgent {
    public enum Role {
        case controlling
        case controlled
    }

    public enum State: Equatable {
        case new
        case gathering
        case checking
        case connected
        case failed(String)
        case closed
    }

    public struct Options {
        public var candidateKinds: Set<IceCandidate.Kind> = [.host, .serverReflexive, .relay]
        public var families: Set<SocketAddress.Family> = [.ipv4, .ipv6]
        public var includeLoopback = false
        public var gatherTimeout: TimeInterval = 2.5
        public var connectTimeout: TimeInterval = 15
        /// After the first working pair, how long to wait for a better direct one.
        public var directNominationDelay: TimeInterval = 0.2
        /// How long a relayed pair must wait for any direct pair to succeed.
        public var relayNominationDelay: TimeInterval = 1.0

        public init() {}

        /// Debug option that forces traffic through the TURN relay.
        public static var relayOnly: Options {
            var options = Options()
            options.candidateKinds = [.relay]
            return options
        }
    }

    public struct SelectedPath: Equatable, CustomStringConvertible {
        public let remote: SocketAddress
        public let viaLocalRelay: Bool
        public let remoteKind: IceCandidate.Kind?

        public var isRelayed: Bool { viaLocalRelay || remoteKind == .relay }

        public var description: String {
            isRelayed ? "relayed (\(remote))" : "direct (\(remote))"
        }
    }

    enum Endpoint: Hashable {
        case socket(SocketAddress.Family)
        case relay
    }

    struct PairKey: Hashable {
        let endpoint: Endpoint
        let remote: SocketAddress
    }

    private struct Pair {
        let key: PairKey
        let priority: UInt64
        var succeeded = false
        var failed = false
        var lastSent: TimeInterval = -.infinity
    }

    private enum Transaction {
        case check(PairKey, nominate: Bool)
    }

    private struct ServerRequest {
        let family: SocketAddress.Family
        let server: SocketAddress
        let message: StunMessage
        var attempts: Int
        var nextSend: TimeInterval
    }

    public let role: Role
    public let localParameters = IceParameters.random()
    public private(set) var state: State = .new
    public private(set) var localCandidates: [IceCandidate] = []
    public private(set) var selectedPath: SelectedPath?
    public var onStateChange: ((State) -> Void)?
    /// Non-STUN datagrams from an authenticated remote address.
    public var onData: ((Data) -> Void)?

    private let options: Options
    private let servers: IceServers
    private let queue: DispatchQueue
    private let tieBreaker = UInt64.random(in: 0...UInt64.max)
    private var sockets: [SocketAddress.Family: UDPSocket] = [:]
    private var turn: TurnAllocation?
    private var timer: DispatchSourceTimer?

    private var gatherCompletion: (([IceCandidate]) -> Void)?
    private var gatherDeadline: TimeInterval = 0
    private var pendingGatherTasks = 0
    private var serverRequests: [Data: ServerRequest] = [:]

    private var remoteParameters: IceParameters?
    private var remoteKinds: [SocketAddress: IceCandidate.Kind] = [:]
    private var remotePriorities: [SocketAddress: UInt32] = [:]
    private var pairs: [PairKey: Pair] = [:]
    private var transactions: [Data: Transaction] = [:]
    private var authenticated: Set<PairKey> = []
    private var triggered: [PairKey] = []
    private var checkDeadline: TimeInterval = .infinity
    private var firstSuccessAt: TimeInterval?
    private var nominating: PairKey?
    private var nominationAttempts = 0
    private var lastNominationSent: TimeInterval = -.infinity
    private var selected: PairKey?

    static let tick: TimeInterval = 0.02
    static let checkInterval: TimeInterval = 0.1

    public init(role: Role, servers: IceServers, options: Options = Options(), queue: DispatchQueue) throws {
        self.role = role
        self.servers = servers
        self.options = options
        self.queue = queue
        for family in SocketAddress.Family.allCases where options.families.contains(family) {
            guard let socket = try? UDPSocket(family: family, queue: queue) else { continue }
            socket.onPacket = { [weak self] data, from in self?.receive(data, from: from, family: family) }
            sockets[family] = socket
        }
        guard !sockets.isEmpty else { throw SocketError.posix("socket", 0) }
    }

    deinit {
        timer?.cancel()
    }

    private var directAllowed: Bool {
        !options.candidateKinds.isDisjoint(with: [.host, .serverReflexive])
    }

    private static func now() -> TimeInterval {
        TimeInterval(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    // MARK: - Gathering

    public func gather(completion: @escaping ([IceCandidate]) -> Void) {
        guard state == .new else { return }
        setState(.gathering)
        gatherCompletion = completion
        gatherDeadline = Self.now() + options.gatherTimeout
        startTimer()

        if options.candidateKinds.contains(.host) {
            for address in LocalInterfaces.addresses(includeLoopback: options.includeLoopback) {
                guard let socket = sockets[address.family] else { continue }
                addLocal(IceCandidate(kind: .host, address: address.with(port: socket.localPort)))
            }
        }

        let wantsReflexive = options.candidateKinds.contains(.serverReflexive)
        let turnServer = options.candidateKinds.contains(.relay) ? servers.turn.first : nil
        let stunServers = wantsReflexive ? Array(servers.stun.prefix(2)) : []
        guard turnServer != nil || !stunServers.isEmpty else {
            finishGatheringIfDone()
            return
        }
        pendingGatherTasks += 1
        let queue = self.queue
        DispatchQueue.global(qos: .userInitiated).async {
            let stun = stunServers.map { SocketAddress.resolve(host: $0.host, port: $0.port) }
            let turnAddresses = turnServer.map { SocketAddress.resolve(host: $0.endpoint.host, port: $0.endpoint.port) } ?? []
            queue.async { [weak self] in
                guard let self else { return }
                self.pendingGatherTasks -= 1
                self.startServerGathering(stun: stun, turnServer: turnServer, turnAddresses: turnAddresses)
                self.finishGatheringIfDone()
            }
        }
    }

    private func startServerGathering(stun: [[SocketAddress]], turnServer: TurnServer?, turnAddresses: [SocketAddress]) {
        guard state != .closed else { return }
        let now = Self.now()
        for addresses in stun {
            for family in SocketAddress.Family.allCases {
                guard sockets[family] != nil, let server = addresses.first(where: { $0.family == family }) else { continue }
                let request = StunMessage(type: StunMessage.MessageType.bindingRequest)
                serverRequests[request.transactionID] = ServerRequest(family: family, server: server, message: request, attempts: 0, nextSend: now)
                pendingGatherTasks += 1
            }
        }
        if let turnServer, let address = turnAddresses.first(where: { $0.family == .ipv4 && sockets[.ipv4] != nil })
            ?? turnAddresses.first(where: { sockets[$0.family] != nil }) {
            startTurn(turnServer, address: address, now: now)
        }
        sendServerRequests(now: now)
    }

    private func startTurn(_ server: TurnServer, address: SocketAddress, now: TimeInterval) {
        let socket = sockets[address.family]
        let allocation = TurnAllocation(server: address, username: server.username, password: server.credential) { data in
            socket?.send(data, to: address)
        }
        var finished = false
        pendingGatherTasks += 1
        allocation.onStateChange = { [weak self, weak allocation] state in
            guard let self, let allocation else { return }
            switch state {
            case let .allocated(relayed, mapped):
                self.addLocal(IceCandidate(kind: .relay, address: relayed))
                if let mapped, self.options.candidateKinds.contains(.serverReflexive) {
                    self.addLocal(IceCandidate(kind: .serverReflexive, address: mapped))
                }
                for remote in self.remoteKinds.keys where remote.family == relayed.family {
                    self.addPair(PairKey(endpoint: .relay, remote: remote))
                    allocation.addPeer(remote, now: Self.now())
                }
            case .failed:
                break
            case .idle, .allocating:
                return
            }
            if !finished {
                finished = true
                self.pendingGatherTasks -= 1
                self.finishGatheringIfDone()
            }
        }
        allocation.onPeerData = { [weak self] data, peer in
            self?.handle(data, from: peer, endpoint: .relay)
        }
        turn = allocation
        allocation.start(now: now)
    }

    private func sendServerRequests(now: TimeInterval) {
        for (id, var request) in serverRequests where now >= request.nextSend {
            if request.attempts >= 4 {
                serverRequests[id] = nil
                pendingGatherTasks -= 1
                continue
            }
            sockets[request.family]?.send(request.message.encode(fingerprint: true), to: request.server)
            request.attempts += 1
            request.nextSend = now + 0.3 * Double(request.attempts)
            serverRequests[id] = request
        }
    }

    private func addLocal(_ candidate: IceCandidate) {
        guard !localCandidates.contains(where: { $0.address == candidate.address }) else { return }
        localCandidates.append(candidate)
    }

    private func finishGatheringIfDone() {
        guard let completion = gatherCompletion else { return }
        if pendingGatherTasks <= 0 || Self.now() >= gatherDeadline {
            gatherCompletion = nil
            completion(localCandidates)
        }
    }

    // MARK: - Checks

    /// Starts connectivity checks against the peer's candidates.
    public func setRemote(parameters: IceParameters, candidates: [IceCandidate]) {
        guard state != .closed, remoteParameters == nil else { return }
        remoteParameters = parameters
        for candidate in candidates {
            remoteKinds[candidate.address] = candidate.kind
            remotePriorities[candidate.address] = candidate.priority
            if directAllowed, sockets[candidate.address.family] != nil {
                addPair(PairKey(endpoint: .socket(candidate.address.family), remote: candidate.address))
            }
            if let turn, let relayed = turn.relayedAddress, relayed.family == candidate.address.family {
                addPair(PairKey(endpoint: .relay, remote: candidate.address))
                turn.addPeer(candidate.address, now: Self.now())
            }
        }
        checkDeadline = Self.now() + options.connectTimeout
        if selected == nil { setState(.checking) }
        startTimer()
    }

    private func localPriority(_ endpoint: Endpoint) -> UInt32 {
        switch endpoint {
        case let .socket(family): return IceCandidate.priority(kind: .host, family: family)
        case .relay: return IceCandidate.priority(kind: .relay, family: turn?.relayedAddress?.family ?? .ipv4)
        }
    }

    private func addPair(_ key: PairKey) {
        guard pairs[key] == nil else { return }
        let local = UInt64(localPriority(key.endpoint))
        let remote = UInt64(remotePriorities[key.remote] ?? IceCandidate.priority(kind: .peerReflexive, family: key.remote.family))
        let (g, d) = role == .controlling ? (local, remote) : (remote, local)
        let priority = (1 << 32) * min(g, d) + 2 * max(g, d) + (g > d ? 1 : 0)
        pairs[key] = Pair(key: key, priority: priority)
    }

    private func sendCheck(_ key: PairKey, nominate: Bool, now: TimeInterval) {
        guard let remote = remoteParameters else { return }
        var request = StunMessage(type: StunMessage.MessageType.bindingRequest)
        request.add(StunMessage.Attribute.username, string: "\(remote.ufrag):\(localParameters.ufrag)")
        request.add(StunMessage.Attribute.priority, uint32: IceCandidate.priority(kind: .peerReflexive, family: key.remote.family))
        request.add(role == .controlling ? StunMessage.Attribute.iceControlling : StunMessage.Attribute.iceControlled, uint64: tieBreaker)
        if nominate { request.add(StunMessage.Attribute.useCandidate, Data()) }
        transactions[request.transactionID] = .check(key, nominate: nominate)
        transmit(request.encode(integrityKey: Data(remote.password.utf8), fingerprint: true), via: key.endpoint, to: key.remote, now: now)
        pairs[key]?.lastSent = now
    }

    private func runChecks(now: TimeInterval) {
        guard remoteParameters != nil, selected == nil else { return }
        if now > checkDeadline {
            fail("No network path to the other device (direct and relay checks timed out).")
            return
        }
        if role == .controlling { nominateIfReady(now: now) }

        while let key = triggered.first {
            triggered.removeFirst()
            if let pair = pairs[key], !pair.succeeded {
                sendCheck(key, nominate: false, now: now)
                return
            }
        }
        let due = pairs.values
            .filter { !$0.succeeded && !$0.failed && now - $0.lastSent >= Self.checkInterval }
            .min { $0.lastSent != $1.lastSent ? $0.lastSent < $1.lastSent : $0.priority > $1.priority }
        if let due { sendCheck(due.key, nominate: false, now: now) }
    }

    private func isRelayed(_ key: PairKey) -> Bool {
        key.endpoint == .relay || remoteKinds[key.remote] == .relay
    }

    private func nominateIfReady(now: TimeInterval) {
        if let nominating {
            if now - lastNominationSent >= Self.checkInterval {
                nominationAttempts += 1
                if nominationAttempts > 25 {
                    self.nominating = nil
                } else {
                    lastNominationSent = now
                    sendCheck(nominating, nominate: true, now: now)
                }
            }
            return
        }
        guard let firstSuccessAt else { return }
        let succeeded = pairs.values.filter(\.succeeded)
        guard let best = succeeded.max(by: { $0.priority < $1.priority }) else { return }
        let bestPossible = pairs.values.max { $0.priority < $1.priority }
        let waited = now - firstSuccessAt
        let ready = best.key == bestPossible?.key
            || (!isRelayed(best.key) && waited >= options.directNominationDelay)
            || waited >= options.relayNominationDelay
        guard ready else { return }
        nominating = best.key
        nominationAttempts = 0
        lastNominationSent = now
        sendCheck(best.key, nominate: true, now: now)
    }

    private func select(_ key: PairKey) {
        guard selected == nil else { return }
        selected = key
        selectedPath = SelectedPath(remote: key.remote, viaLocalRelay: key.endpoint == .relay, remoteKind: remoteKinds[key.remote])
        setState(.connected)
    }

    // MARK: - Data path

    public func send(_ data: Data) {
        guard let selected else { return }
        transmit(data, via: selected.endpoint, to: selected.remote, now: Self.now())
    }

    private func transmit(_ data: Data, via endpoint: Endpoint, to remote: SocketAddress, now: TimeInterval) {
        switch endpoint {
        case let .socket(family):
            sockets[family]?.send(data, to: remote)
        case .relay:
            turn?.send(data, to: remote, now: now)
        }
    }

    private func receive(_ data: Data, from: SocketAddress, family: SocketAddress.Family) {
        if let turn, from == turn.server {
            turn.handle(data, now: Self.now())
        } else {
            handle(data, from: from, endpoint: .socket(family))
        }
    }

    private func handle(_ data: Data, from: SocketAddress, endpoint: Endpoint) {
        guard state != .closed else { return }
        if StunMessage.looksLikeStun(data) {
            handleStun(data, from: from, endpoint: endpoint)
            return
        }
        let key = PairKey(endpoint: endpoint, remote: from)
        guard authenticated.contains(key) else { return }
        // The controlling side only sends application data after its
        // nomination succeeded, so data on a pair is as good as USE-CANDIDATE.
        if selected == nil, role == .controlled { select(key) }
        onData?(data)
    }

    private func handleStun(_ raw: Data, from: SocketAddress, endpoint: Endpoint) {
        guard let message = try? StunMessage.decode(raw) else { return }
        if message.type == StunMessage.MessageType.bindingRequest {
            handleBindingRequest(raw, message, from: from, endpoint: endpoint)
            return
        }
        guard StunMessage.MessageType.isResponse(message.type) else { return }
        if let request = serverRequests.removeValue(forKey: message.transactionID) {
            pendingGatherTasks -= 1
            if StunMessage.MessageType.isSuccess(message.type),
               let mapped = message.xorAddress(StunMessage.Attribute.xorMappedAddress) ?? message.xorAddress(StunMessage.Attribute.mappedAddress),
               mapped.family == request.family {
                addLocal(IceCandidate(kind: .serverReflexive, address: mapped))
            }
            finishGatheringIfDone()
            return
        }
        guard case let .check(key, nominate)? = transactions.removeValue(forKey: message.transactionID),
              let remote = remoteParameters,
              StunMessage.verifyIntegrity(raw, key: Data(remote.password.utf8)) else { return }
        guard StunMessage.MessageType.isSuccess(message.type) else {
            pairs[key]?.failed = true
            return
        }
        pairs[key]?.succeeded = true
        authenticated.insert(key)
        if firstSuccessAt == nil { firstSuccessAt = Self.now() }
        if nominate, role == .controlling { select(key) }
    }

    private func handleBindingRequest(_ raw: Data, _ message: StunMessage, from: SocketAddress, endpoint: Endpoint) {
        guard let username = message.string(StunMessage.Attribute.username),
              username.hasPrefix(localParameters.ufrag + ":"),
              StunMessage.verifyIntegrity(raw, key: Data(localParameters.password.utf8)) else { return }
        if case .socket = endpoint, !directAllowed { return }

        var response = StunMessage(type: StunMessage.MessageType.bindingSuccess, transactionID: message.transactionID)
        response.addXorAddress(StunMessage.Attribute.xorMappedAddress, from)
        let now = Self.now()
        transmit(response.encode(integrityKey: Data(localParameters.password.utf8), fingerprint: true), via: endpoint, to: from, now: now)

        let key = PairKey(endpoint: endpoint, remote: from)
        authenticated.insert(key)
        if pairs[key] == nil {
            if remotePriorities[from] == nil {
                remotePriorities[from] = message.uint32(StunMessage.Attribute.priority)
                remoteKinds[from] = .peerReflexive
            }
            addPair(key)
            if endpoint == .relay { turn?.addPeer(from, now: now) }
        }
        if pairs[key]?.succeeded == false, !triggered.contains(key) { triggered.append(key) }
        if message.attribute(StunMessage.Attribute.useCandidate) != nil, role == .controlled {
            select(key)
        }
    }

    // MARK: - Lifecycle

    private func startTimer() {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.tick, repeating: Self.tick, leeway: .milliseconds(5))
        timer.setEventHandler { [weak self] in self?.onTick() }
        timer.resume()
        self.timer = timer
    }

    private func onTick() {
        let now = Self.now()
        turn?.tick(now: now)
        sendServerRequests(now: now)
        finishGatheringIfDone()
        runChecks(now: now)
    }

    private func fail(_ reason: String) {
        setState(.failed(reason))
    }

    public func close() {
        guard state != .closed else { return }
        timer?.cancel()
        timer = nil
        turn?.close(now: Self.now())
        turn = nil
        for socket in sockets.values { socket.close() }
        sockets.removeAll()
        gatherCompletion = nil
        setState(.closed)
    }

    private func setState(_ newState: State) {
        guard state != newState, state != .closed else { return }
        if case .failed = state { return }
        state = newState
        onStateChange?(newState)
    }
}
