import Darwin
import Dispatch
import Foundation
import PingScopeCore

public enum RouteTraceEngineEvent: Equatable, Sendable {
    case resolvedTarget(String)
    case hopResult(hop: Int, result: RouteHopProbeResult)
    case destinationReached(hop: Int)
    case statusMessage(String)
}

public final class RouteTraceCancelToken: Sendable {
    private let lock = NSLock()
    private var handler: (() -> Void)?

    init(handler: @escaping () -> Void) {
        self.handler = handler
    }

    public func cancel() {
        lock.lock()
        handler?()
        handler = nil
        lock.unlock()
    }
}

public protocol RouteTracing: Sendable {
    func start(
        address: String,
        timeout: TimeInterval,
        nextRound: @escaping @Sendable (_ inFlight: Set<Int>) async -> [Int],
        onEvent: @escaping @Sendable (RouteTraceEngineEvent) -> Void
    ) -> RouteTraceCancelToken
}

enum TraceExecution {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "PingScope.trace"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    static func prepare(width: Int) {
        let value = max(width, 1)
        if queue.maxConcurrentOperationCount != value {
            queue.maxConcurrentOperationCount = value
        }
    }

    static func run(_ body: @escaping () -> Void) {
        queue.addOperation(body)
    }
}

public struct SystemRouteTracer: RouteTracing {
    public init() {}

    public func start(
        address: String,
        timeout: TimeInterval,
        nextRound: @escaping @Sendable (_ inFlight: Set<Int>) -> [Int],
        onEvent: @escaping @Sendable (RouteTraceEngineEvent) -> Void
    ) -> RouteTraceCancelToken {
        let session = RouteTraceLoop(
            address: address,
            timeout: min(max(timeout, 0.2), 30),
            nextRound: nextRound,
            onEvent: onEvent
        )
        session.start()
        return RouteTraceCancelToken { session.stop() }
    }
}

private final class RouteTraceLoop: @unchecked Sendable {
    private let address: String
    private let timeout: TimeInterval
    private let nextRound: @Sendable (Set<Int>) async -> [Int]
    private let onEvent: @Sendable (RouteTraceEngineEvent) -> Void
    private let lock = NSLock()
    private var cancelled = false
    private var task: Task<Void, Never>?
    private var inFlight = Set<Int>()
    private var endpoints: [Endpoint] = []
    private let identifier = UInt16.random(in: 0...UInt16.max)
    private var nextSequence: UInt16 = 0

    init(
        address: String,
        timeout: TimeInterval,
        nextRound: @escaping @Sendable (Set<Int>) async -> [Int],
        onEvent: @escaping @Sendable (RouteTraceEngineEvent) -> Void
    ) {
        self.address = address
        self.timeout = timeout
        self.nextRound = nextRound
        self.onEvent = onEvent
    }

    func start() {
        task = Task.detached { [weak self] in
            await self?.run()
        }
    }

    func stop() {
        lock.lock()
        cancelled = true
        lock.unlock()
        task?.cancel()
    }

    private func run() async {
        while !isCancelled() {
            let literal = numericAddressFamily(address) != nil
            endpoints = HostResolver.shared.resolve(address, timeout: timeout)
            if endpoints.isEmpty {
                onEvent(.statusMessage(literal ? "некорректный адрес" : "имя не найдено"))
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            onEvent(.resolvedTarget(endpoints[0].presentation))
            let roundStart = mono()
            let hops = await nextRound(snapshotInFlight())
            TraceExecution.prepare(width: hops.count)
            for hop in hops {
                launchProbe(hop: hop)
            }
            let elapsed = mono() - roundStart
            let remaining = max(0, 1.0 - elapsed)
            try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
        }
    }

    private func launchProbe(hop: Int) {
        markInFlight(hop, true)
        let sequence = allocateSequence()
        let timeout = self.timeout
        let endpoints = self.endpoints
        let identifier = self.identifier
        let onEvent = self.onEvent
        TraceExecution.run { [weak self] in
            let result = TraceProbe.send(
                hop: hop,
                endpoints: endpoints,
                identifier: identifier,
                sequence: sequence,
                timeout: timeout
            )
            self?.markInFlight(hop, false)
            switch result {
            case .timeout:
                onEvent(.hopResult(hop: hop, result: .timeout))
            case .response(let ip, let rtt, let reachedDestination):
                onEvent(.hopResult(hop: hop, result: .response(address: ip, rttMs: rtt)))
                if reachedDestination {
                    onEvent(.destinationReached(hop: hop))
                }
            case .socketError(let message):
                onEvent(.statusMessage(message))
            }
        }
    }

    private func allocateSequence() -> UInt16 {
        lock.lock()
        defer { lock.unlock() }
        let value = nextSequence
        nextSequence &+= 1
        return value
    }

    private func snapshotInFlight() -> Set<Int> {
        lock.lock()
        defer { lock.unlock() }
        return inFlight
    }

    private func markInFlight(_ hop: Int, _ active: Bool) {
        lock.lock()
        if active {
            inFlight.insert(hop)
        } else {
            inFlight.remove(hop)
        }
        lock.unlock()
    }

    private func isCancelled() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled || Task.isCancelled
    }
}

private enum TraceProbeResult {
    case response(String, Double, Bool)
    case timeout
    case socketError(String)
}

private enum TraceProbe {
    static func send(
        hop: Int,
        endpoints: [Endpoint],
        identifier: UInt16,
        sequence: UInt16,
        timeout: TimeInterval
    ) -> TraceProbeResult {
        var lastSocketError: String?
        for endpoint in endpoints {
            switch send(endpoint: endpoint, hop: hop, identifier: identifier, sequence: sequence, timeout: timeout) {
            case .response(let ip, let rtt, let dest):
                return .response(ip, rtt, dest)
            case .timeout:
                return .timeout
            case .socketError(let message):
                lastSocketError = message
            }
        }
        return .socketError(lastSocketError ?? "ICMP-сокет недоступен")
    }

    private static func send(
        endpoint: Endpoint,
        hop: Int,
        identifier: UInt16,
        sequence: UInt16,
        timeout: TimeInterval
    ) -> TraceProbeResult {
        let ipv6 = endpoint.family == AF_INET6
        let proto: Int32 = ipv6 ? IPPROTO_ICMPV6 : IPPROTO_ICMP
        let fd = socket(endpoint.family, SOCK_DGRAM, proto)
        if fd < 0 {
            return .socketError("Маршрут без ICMP-сокета недоступен: \(posixMessage(errno))")
        }
        defer { Darwin.close(fd) }

        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
        if ipv6 {
            var offset: Int32 = 2
            setsockopt(fd, IPPROTO_IPV6, IPV6_CHECKSUM, &offset, socklen_t(MemoryLayout.size(ofValue: offset)))
            var hops = Int32(hop)
            setsockopt(
                fd,
                IPPROTO_IPV6,
                IPV6_UNICAST_HOPS,
                &hops,
                socklen_t(MemoryLayout.size(ofValue: hops))
            )
        } else {
            var ttl = UInt8(min(hop, 255))
            setsockopt(fd, IPPROTO_IP, IP_TTL, &ttl, socklen_t(MemoryLayout.size(ofValue: ttl)))
        }
        applyReceiveTimeout(fd, timeout)

        let packet = traceEchoPacket(ipv6: ipv6, identifier: identifier, sequence: sequence)
        let started = mono()
        let sent = endpoint.withSockAddr { pointer, length in
            packet.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return sendto(fd, base, raw.count, 0, pointer, length)
            }
        }
        if sent < 0 {
            return .socketError("Маршрут без ICMP-сокета недоступен: \(posixMessage(errno))")
        }

        var buffer = [UInt8](repeating: 0, count: 2048)
        var peer = sockaddr_storage()
        var peerLength = socklen_t(MemoryLayout.size(ofValue: peer))
        let deadline = mono() + timeout
        while mono() < deadline {
            let remaining = deadline - mono()
            applyReceiveTimeout(fd, min(max(remaining, 0.05), timeout))
            peerLength = socklen_t(MemoryLayout.size(ofValue: peer))
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &peer) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddr in
                        recvfrom(fd, base, raw.count, 0, sockaddr, &peerLength)
                    }
                }
            }
            if count < 0 {
                let error = errno
                if error == EAGAIN || error == EWOULDBLOCK || error == ETIMEDOUT {
                    return .timeout
                }
                return .socketError(posixMessage(error))
            }
            if count == 0 { continue }
            let kind = classifyICMPTrace(
                Array(buffer.prefix(count)),
                count: count,
                ipv6: ipv6,
                identifier: identifier,
                sequence: sequence
            )
            let rtt = (mono() - started) * 1000
            switch kind {
            case .reply:
                let ip = presentationAddress(peer) ?? endpoint.presentation
                return .response(ip, rtt, true)
            case .timeExceeded, .unreachableHop:
                let ip = presentationAddress(peer) ?? endpoint.presentation
                return .response(ip, rtt, false)
            case .ignore:
                continue
            }
        }
        return .timeout
    }
}

private func traceEchoPacket(ipv6: Bool, identifier: UInt16, sequence: UInt16) -> [UInt8] {
    var packet = [UInt8](repeating: 0, count: 16)
    packet[0] = ipv6 ? 128 : 8
    packet[4] = UInt8(identifier >> 8)
    packet[5] = UInt8(truncatingIfNeeded: identifier)
    packet[6] = UInt8(sequence >> 8)
    packet[7] = UInt8(truncatingIfNeeded: sequence)
    packet[8] = 0x50
    packet[9] = 0x53
    if !ipv6 {
        let sum = internetChecksum(packet)
        packet[2] = UInt8(sum >> 8)
        packet[3] = UInt8(truncatingIfNeeded: sum)
    }
    return packet
}

private func presentationAddress(_ storage: sockaddr_storage) -> String? {
    switch Int32(storage.ss_family) {
    case AF_INET:
        return withUnsafePointer(to: storage) { pointer in
            pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { bound in
                var ip = bound.pointee.sin_addr
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                guard inet_ntop(AF_INET, &ip, &buffer, socklen_t(buffer.count)) != nil else { return nil }
                return String(cString: buffer)
            }
        }
    case AF_INET6:
        return withUnsafePointer(to: storage) { pointer in
            pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { bound in
                var ip = bound.pointee.sin6_addr
                var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                guard inet_ntop(AF_INET6, &ip, &buffer, socklen_t(buffer.count)) != nil else { return nil }
                return String(cString: buffer)
            }
        }
    default:
        return nil
    }
}

private func mono() -> Double {
    var stamp = timespec()
    clock_gettime(CLOCK_MONOTONIC, &stamp)
    return Double(stamp.tv_sec) + Double(stamp.tv_nsec) / 1_000_000_000
}

private func applyReceiveTimeout(_ fd: Int32, _ timeout: TimeInterval) {
    var value = timeval()
    let seconds = Int(timeout)
    let microseconds = Int((timeout - Double(seconds)) * 1_000_000)
    value.tv_sec = time_t(seconds)
    value.tv_usec = suseconds_t(microseconds)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout.size(ofValue: value)))
}

private func posixMessage(_ code: Int32) -> String {
    guard let pointer = strerror(code) else { return "ошибка \(code)" }
    return String(cString: pointer)
}