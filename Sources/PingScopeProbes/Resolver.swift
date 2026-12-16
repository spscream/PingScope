#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
import PingScopeCore

struct Endpoint {
    var family: Int32
    var presentation: String
    var storage: sockaddr_storage
    var length: socklen_t

    init(family: Int32, presentation: String, storage: sockaddr_storage, length: socklen_t) {
        self.family = family
        self.presentation = presentation
        self.storage = storage
        self.length = length
    }

    func withPort(_ port: UInt16) -> Endpoint {
        var copy = self
        if family == AF_INET {
            withUnsafeMutableBytes(of: &copy.storage) { raw in
                guard let base = raw.baseAddress else { return }
                let pointer = base.assumingMemoryBound(to: sockaddr_in.self)
                pointer.pointee.sin_port = in_port_t(port).bigEndian
            }
        } else if family == AF_INET6 {
            withUnsafeMutableBytes(of: &copy.storage) { raw in
                guard let base = raw.baseAddress else { return }
                let pointer = base.assumingMemoryBound(to: sockaddr_in6.self)
                pointer.pointee.sin6_port = in_port_t(port).bigEndian
            }
        }
        return copy
    }

    func withSockAddr<R>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> R) -> R {
        var storage = self.storage
        return withUnsafePointer(to: &storage) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                body(sock, length)
            }
        }
    }

    static func make(_ text: String, family: IPAddressFamily) -> Endpoint? {
        switch family {
        case .v4:
            var address = sockaddr_in()
            #if os(macOS)
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            address.sin_family = sa_family_t(AF_INET)
            guard inet_pton(AF_INET, text, &address.sin_addr) == 1 else { return nil }
            return copy(family: AF_INET, presentation: text, source: &address, length: MemoryLayout<sockaddr_in>.size)
        case .v6:
            var address = sockaddr_in6()
            #if os(macOS)
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            #endif
            address.sin6_family = sa_family_t(AF_INET6)
            guard inet_pton(AF_INET6, text, &address.sin6_addr) == 1 else { return nil }
            return copy(family: AF_INET6, presentation: text, source: &address, length: MemoryLayout<sockaddr_in6>.size)
        }
    }

    fileprivate init?(_ info: UnsafeMutablePointer<addrinfo>) {
        let byteCount = Int(info.pointee.ai_addrlen)
        guard byteCount > 0, byteCount <= MemoryLayout<sockaddr_storage>.size, let address = info.pointee.ai_addr else {
            return nil
        }
        let family = info.pointee.ai_family
        guard let presentation = Self.presentation(family: family, address: address) else { return nil }
        self = Self.copy(family: family, presentation: presentation, source: address, length: byteCount)
    }

    private static func presentation(family: Int32, address: UnsafePointer<sockaddr>) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if family == AF_INET {
            return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { pointer in
                var ip = pointer.pointee.sin_addr
                guard inet_ntop(AF_INET, &ip, &buffer, socklen_t(buffer.count)) != nil else { return nil }
                return String(cString: buffer)
            }
        }
        if family == AF_INET6 {
            return address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { pointer in
                var ip = pointer.pointee.sin6_addr
                guard inet_ntop(AF_INET6, &ip, &buffer, socklen_t(buffer.count)) != nil else { return nil }
                return String(cString: buffer)
            }
        }
        return nil
    }

    private static func copy(
        family: Int32,
        presentation: String,
        source: UnsafeRawPointer,
        length: Int
    ) -> Endpoint {
        var storage = sockaddr_storage()
        withUnsafeMutableBytes(of: &storage) { raw in
            raw.copyMemory(from: UnsafeRawBufferPointer(start: source, count: length))
        }
        return Endpoint(family: family, presentation: presentation, storage: storage, length: socklen_t(length))
    }
}

/// Имена резолвятся отдельно от проб. Числовой адрес не трогает DNS.
/// Системный getaddrinfo (split DNS / VPN) главный: публичный 1.1.1.1/8.8.8.8
/// только если системный не ответил вовремя. Для сегмента corp публичный DNS
/// не используется. До четырёх параллельных getaddrinfo, повтор одного имени ждёт
/// тот же полёт.
final class HostResolver: @unchecked Sendable {
    static let shared = HostResolver()

    private let lock = NSLock()
    private var cache: [String: (at: Date, endpoints: [Endpoint])] = [:]
    private var systemCache: [String: (at: Date, endpoints: [Endpoint])] = [:]
    private var inflight: [String: SystemInflight] = [:]
    private let cacheTTL: TimeInterval = 30
    private let systemQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "PingScope.system-dns"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 4
        return queue
    }()

    func resolve(_ raw: String, timeout: TimeInterval, segment: Segment? = nil) -> [Endpoint] {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let literal = unbracket(host)
        if let family = numericAddressFamily(literal), let endpoint = Endpoint.make(literal, family: family) {
            return [endpoint]
        }

        let key = host.lowercased()
        if let hit = cached(key) { return hit }

        let forbidPublic = segment == .corp
        let budget = min(max(timeout, 0.2), 2)
        let started = Date()

        let publicBox = EndpointBox()
        if !forbidPublic {
            DispatchQueue.global(qos: .userInitiated).async {
                publicBox.add(PublicDNS.lookup(host, timeout: min(budget, 1.0)))
            }
        }

        let systemEndpoints = systemLookup(host: host, key: key, timeout: budget)

        let remaining = max(0, budget - Date().timeIntervalSince(started))
        if systemEndpoints.isEmpty, !forbidPublic, remaining > 0.05 {
            Thread.sleep(forTimeInterval: min(remaining, 0.15))
        }

        let publicEndpoints = forbidPublic ? [] : publicBox.snapshot()
        let chosenIPs = DNSResolutionPolicy.chooseAddresses(
            system: systemEndpoints.map(\.presentation),
            publicDNS: publicEndpoints.map(\.presentation),
            forbidPublicDNS: forbidPublic
        )
        let merged = EndpointBox.unique(systemEndpoints + publicEndpoints)
        let found = chosenIPs.compactMap { ip in merged.first { $0.presentation == ip } }
        if !found.isEmpty { store(key, found) }
        return found
    }

    private func systemLookup(host: String, key: String, timeout: TimeInterval) -> [Endpoint] {
        if let hit = systemCached(key) { return hit }

        let flight: SystemInflight
        lock.lock()
        if let existing = inflight[key] {
            flight = existing
            lock.unlock()
        } else {
            let created = SystemInflight()
            inflight[key] = created
            lock.unlock()
            systemQueue.addOperation { [weak self] in
                guard let self else { return }
                let endpoints = SystemDNS.lookup(host)
                self.lock.lock()
                if !endpoints.isEmpty {
                    self.systemCache[key] = (Date(), endpoints)
                }
                created.result = endpoints
                self.inflight.removeValue(forKey: key)
                self.lock.unlock()
                created.semaphore.signal()
            }
            flight = created
        }

        let wait = flight.semaphore.wait(timeout: .now() + timeout)
        if wait == .timedOut { return systemCached(key) ?? [] }
        return flight.result ?? systemCached(key) ?? []
    }

    private func unbracket(_ host: String) -> String {
        guard host.hasPrefix("["), host.hasSuffix("]"), host.count >= 2 else { return host }
        return String(host.dropFirst().dropLast())
    }

    private func cached(_ key: String) -> [Endpoint]? {
        lock.lock()
        defer { lock.unlock() }
        guard let hit = cache[key] else { return nil }
        if Date().timeIntervalSince(hit.at) > cacheTTL {
            cache[key] = nil
            return nil
        }
        return hit.endpoints
    }

    private func store(_ key: String, _ endpoints: [Endpoint]) {
        lock.lock()
        cache[key] = (Date(), endpoints)
        lock.unlock()
    }

    private func systemCached(_ key: String) -> [Endpoint]? {
        lock.lock()
        defer { lock.unlock() }
        guard let hit = systemCache[key] else { return nil }
        if Date().timeIntervalSince(hit.at) > cacheTTL {
            systemCache[key] = nil
            return nil
        }
        return hit.endpoints
    }
}

private final class SystemInflight: @unchecked Sendable {
    let semaphore = DispatchSemaphore(value: 0)
    var result: [Endpoint]?
}

private final class EndpointBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [Endpoint] = []

    func add(_ more: [Endpoint]) {
        guard !more.isEmpty else { return }
        lock.lock()
        items.append(contentsOf: more)
        lock.unlock()
    }

    var hasAddress: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !items.isEmpty
    }

    var hasIPv4: Bool {
        lock.lock()
        defer { lock.unlock() }
        return items.contains { $0.family == AF_INET }
    }

    func snapshot() -> [Endpoint] {
        lock.lock()
        let copy = items
        lock.unlock()
        return Self.unique(copy)
    }

    static func unique(_ items: [Endpoint]) -> [Endpoint] {
        let ordered = items.sorted { rank($0) < rank($1) }
        var seen = Set<String>()
        var unique: [Endpoint] = []
        for item in ordered {
            if seen.insert("\(item.family)|\(item.presentation)").inserted {
                unique.append(item)
            }
        }
        return unique
    }

    private static func rank(_ endpoint: Endpoint) -> Int {
        endpoint.family == AF_INET ? 0 : 1
    }
}

private enum SystemDNS {
    static func lookup(_ host: String) -> [Endpoint] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = sockTypeDatagram
        hints.ai_flags = AI_ADDRCONFIG
        var info: UnsafeMutablePointer<addrinfo>?
        let code = getaddrinfo(host, nil, &hints, &info)
        guard code == 0, let first = info else { return [] }
        defer { freeaddrinfo(first) }
        var result: [Endpoint] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            if let endpoint = Endpoint(info) {
                result.append(endpoint)
            }
            cursor = info.pointee.ai_next
        }
        return result
    }
}

private enum PublicDNS {
    static func lookup(_ name: String, timeout: TimeInterval) -> [Endpoint] {
        let jobs: [(String, UInt16)] = [
            ("1.1.1.1", DNSMessage.typeA),
            ("8.8.8.8", DNSMessage.typeA),
            ("1.1.1.1", DNSMessage.typeAAAA),
            ("8.8.8.8", DNSMessage.typeAAAA),
        ]
        let deadline = steady() + timeout
        var found: [Endpoint] = []
        for job in jobs {
            let remaining = deadline - steady()
            if remaining < 0.05 { break }
            found.append(contentsOf: query(name: name, server: job.0, type: job.1, timeout: remaining))
            if found.contains(where: { $0.family == AF_INET }) { break }
        }
        return EndpointBox.unique(found)
    }

    private static func query(name: String, server: String, type: UInt16, timeout: TimeInterval) -> [Endpoint] {
        let id = UInt16.random(in: 0...UInt16.max)
        guard let packet = DNSMessage.encodeQuery(id: id, name: name, type: type) else { return [] }
        let fd = openDatagramSocket(family: AF_INET, protocolNumber: 0)
        guard fd >= 0 else { return [] }
        defer { socketClose(fd) }

        var destination = sockaddr_in()
        #if os(macOS)
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = in_port_t(53).bigEndian
        guard inet_pton(AF_INET, server, &destination.sin_addr) == 1 else { return [] }
        let sent = withUnsafePointer(to: &destination) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sock in
                packet.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return sendto(fd, base, raw.count, 0, sock, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == packet.count else { return [] }

        var buffer = [UInt8](repeating: 0, count: 2048)
        let deadline = steady() + timeout
        while steady() < deadline {
            let remaining = deadline - steady()
            var value = timeval()
            let seconds = Int(remaining)
            let microseconds = Int((remaining - Double(seconds)) * 1_000_000)
            value.tv_sec = time_t(max(seconds, 0))
            value.tv_usec = suseconds_t(max(microseconds, 0))
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &value, socklen_t(MemoryLayout<timeval>.size))
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return recvfrom(fd, base, raw.count, 0, nil, nil)
            }
            if count <= 0 { return [] }
            guard let answer = DNSMessage.decode(Array(buffer.prefix(count)), expectedID: id) else { continue }
            guard answer.rcode == 0 else { return [] }
            let family: IPAddressFamily = type == DNSMessage.typeAAAA ? .v6 : .v4
            let texts = family == .v4 ? answer.ipv4 : answer.ipv6
            return texts.compactMap { Endpoint.make($0, family: family) }
        }
        return []
    }

    private static func steady() -> Double {
        var stamp = timespec()
        clock_gettime(CLOCK_MONOTONIC, &stamp)
        return Double(stamp.tv_sec) + Double(stamp.tv_nsec) / 1_000_000_000
    }
}
