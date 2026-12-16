import Darwin
import Dispatch
import Foundation
import PingScopeCore

struct Endpoint {
    var family: Int32
    var presentation: String
    var storage: sockaddr_storage
    var length: socklen_t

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
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            guard inet_pton(AF_INET, text, &address.sin_addr) == 1 else { return nil }
            return copy(family: AF_INET, presentation: text, source: &address, length: MemoryLayout<sockaddr_in>.size)
        case .v6:
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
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
/// Публичный DNS и системный резолвер идут параллельно: зависший VPN-DNS
/// не блокирует ya.ru и github.com. Одновременно допускается один системный
/// getaddrinfo, чтобы пачка имён не встала в очередь за корпоративным.
final class HostResolver: @unchecked Sendable {
    static let shared = HostResolver()

    private let lock = NSLock()
    private var systemBusy = false
    private var cache: [String: (at: Date, endpoints: [Endpoint])] = [:]
    private let cacheTTL: TimeInterval = 30

    func resolve(_ raw: String, timeout: TimeInterval) -> [Endpoint] {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let literal = unbracket(host)
        if let family = numericAddressFamily(literal), let endpoint = Endpoint.make(literal, family: family) {
            return [endpoint]
        }

        let key = host.lowercased()
        if let hit = cached(key) { return hit }

        let box = EndpointBox()
        let ready = DispatchSemaphore(value: 0)
        let budget = min(max(timeout, 0.2), 2)
        DispatchQueue.global(qos: .userInitiated).async {
            box.add(PublicDNS.lookup(host, timeout: min(budget, 1.5)))
            ready.signal()
        }
        let systemStarted = beginSystem()
        if systemStarted {
            DispatchQueue.global(qos: .userInitiated).async {
                box.add(SystemDNS.lookup(host))
                self.endSystem()
                ready.signal()
            }
        }

        let deadline = Date().addingTimeInterval(budget)
        let signalsNeeded = systemStarted ? 2 : 1
        var signals = 0
        var firstIPv4: Date?
        while signals < signalsNeeded, Date() < deadline {
            let slice = min(0.05, max(0.01, deadline.timeIntervalSinceNow))
            if ready.wait(timeout: .now() + slice) == .success {
                signals += 1
            }
            // IPv6-адрес сам по себе не повод стартовать пробу: после VPN он часто
            // чёрная дыра, а запись A приходит следом. Ждём IPv4 или дедлайн.
            if !systemStarted, signals >= 1, !box.hasAddress { break }
            guard box.hasIPv4 else { continue }
            if !systemStarted || signals >= signalsNeeded { break }
            if firstIPv4 == nil { firstIPv4 = Date() }
            if let firstIPv4, Date().timeIntervalSince(firstIPv4) >= 0.2 { break }
        }
        let found = box.snapshot()
        if !found.isEmpty { store(key, found) }
        return found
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

    private func beginSystem() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if systemBusy { return false }
        systemBusy = true
        return true
    }

    private func endSystem() {
        lock.lock()
        systemBusy = false
        lock.unlock()
    }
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
        let ordered = items.sorted { rank($0) < rank($1) }
        lock.unlock()
        var seen = Set<String>()
        var unique: [Endpoint] = []
        for item in ordered {
            if seen.insert("\(item.family)|\(item.presentation)").inserted {
                unique.append(item)
            }
        }
        return unique
    }

    private func rank(_ endpoint: Endpoint) -> Int {
        endpoint.family == AF_INET ? 0 : 1
    }
}

private enum SystemDNS {
    static func lookup(_ host: String) -> [Endpoint] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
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
        let box = EndpointBox()
        let ready = DispatchSemaphore(value: 0)
        for job in jobs {
            DispatchQueue.global(qos: .userInitiated).async {
                box.add(query(name: name, server: job.0, type: job.1, timeout: timeout))
                ready.signal()
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        var signals = 0
        while signals < jobs.count, Date() < deadline {
            let slice = min(0.05, max(0.01, deadline.timeIntervalSinceNow))
            if ready.wait(timeout: .now() + slice) == .success {
                signals += 1
            }
            if box.hasIPv4 { break }
        }
        return box.snapshot()
    }

    private static func query(name: String, server: String, type: UInt16, timeout: TimeInterval) -> [Endpoint] {
        let id = UInt16.random(in: 0...UInt16.max)
        guard let packet = DNSMessage.encodeQuery(id: id, name: name, type: type) else { return [] }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [] }
        defer { Darwin.close(fd) }

        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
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
