#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import Dispatch
import Foundation
import PingScopeCore

/// Отдельная очередь под блокирующие пробы. Ширина равна числу хостов,
/// чтобы медленный таймаут не стоял в очереди перед живыми адресами и не раздувал RTT.
public enum ProbeExecution {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "PingScope.probes"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 8
        return queue
    }()

    public static func prepare(hostCount: Int) {
        let width = max(hostCount, 1)
        if queue.maxConcurrentOperationCount != width {
            queue.maxConcurrentOperationCount = width
        }
    }

    static func run(_ body: @escaping @Sendable () -> Void) {
        queue.addOperation(body)
    }
}

public struct SystemProber: HostProbing {
    public init() {}

    public func probe(
        address: String,
        method: ProbeMethod,
        timeout: TimeInterval,
        segment: Segment?
    ) async -> ProbeOutcome {
        await withCheckedContinuation { continuation in
            ProbeExecution.run {
                continuation.resume(
                    returning: ProbeEngine.probe(
                        address: address,
                        method: method,
                        timeout: timeout,
                        segment: segment
                    )
                )
            }
        }
    }
}

enum ProbeEngine {
    static func probe(
        address: String,
        method: ProbeMethod,
        timeout: TimeInterval,
        segment: Segment?
    ) -> ProbeOutcome {
        guard normalizedAddress(address) != nil else {
            return ProbeOutcome(status: .error, rttMs: nil, message: "некорректный адрес")
        }
        let timeout = min(max(timeout, 0.2), 30)
        let started = mono()
        let literal = numericAddressFamily(address) != nil
        let endpoints = HostResolver.shared.resolve(address, timeout: timeout, segment: segment)
        let probeTarget = endpoints.first { $0.family == AF_INET }?.presentation ?? endpoints.first?.presentation
        let remaining = timeout - (mono() - started)
        if endpoints.isEmpty {
            if literal {
                return ProbeOutcome(status: .error, rttMs: nil, message: "некорректный адрес")
            }
            return ProbeOutcome(status: .dns, rttMs: nil, message: "имя не найдено")
        }
        guard remaining >= 0.05 else {
            return tagged(ProbeOutcome(status: .timeout, rttMs: nil, message: nil), target: probeTarget)
        }
        switch method {
        case .icmp:
            let outcome = ICMPEcho.ping(endpoints: endpoints, timeout: remaining)
            if outcome.status == .error {
                let ip = endpoints.first { $0.family == AF_INET }?.presentation ?? endpoints[0].presentation
                let leftover = timeout - (mono() - started)
                return tagged(
                    PingProcess.ping(address: ip, timeout: max(0.2, leftover)),
                    target: probeTarget ?? ip
                )
            }
            return tagged(outcome, target: probeTarget)
        case .tcp(let port):
            return tagged(TCPConnect.measure(endpoints: endpoints, port: port, timeout: remaining), target: probeTarget)
        }
    }
}

private func tagged(_ outcome: ProbeOutcome, target: String?) -> ProbeOutcome {
    var copy = outcome
    copy.resolvedTarget = target
    return copy
}

// MARK: - ICMP
//
// macOS позволяет эхо без root через datagram-сокет:
// socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP). Для IPv4 ядро контрольную сумму
// этого сокета не считает, её пишет internetChecksum в байты 2–3. У ICMPv6
// сумма по-прежнему ядерная: IPV6_CHECKSUM со смещением 2, в пакете там ноль.
// Darwin отдаёт каждый ответ всем таким сокетам, поэтому берём только пакет
// с нашим identifier и sequence. Если сокет не создался — /sbin/ping.

enum ICMPEcho {
    static func ping(endpoints: [Endpoint], timeout: TimeInterval) -> ProbeOutcome {
        let deadline = mono() + timeout
        var network: ProbeOutcome?
        var lastError = ProbeOutcome(status: .error, rttMs: nil, message: "нет адреса")
        for endpoint in endpoints {
            let remaining = deadline - mono()
            if remaining < 0.05 { break }
            let outcome = ping(endpoint: endpoint, timeout: remaining)
            if outcome.status == .success { return outcome }
            if outcome.status == .error {
                lastError = outcome
            } else {
                network = outcome
            }
        }
        return network ?? lastError
    }

    private static func ping(endpoint: Endpoint, timeout: TimeInterval) -> ProbeOutcome {
        let ipv6 = endpoint.family == AF_INET6
        let proto = icmpProtocol(ipv6: ipv6)
        let fd = openDatagramSocket(family: endpoint.family, protocolNumber: proto)
        if fd < 0 {
            return ProbeOutcome(status: .error, rttMs: nil, message: "ICMP-сокет: \(posixMessage(errno))")
        }
        defer { socketClose(fd) }

        setsockoptIgnoreSIGPipe(fd)
        if ipv6 {
            configureICMPv6Checksum(fd)
        }
        applyReceiveTimeout(fd, timeout)

        let identifier = UInt16.random(in: 0...UInt16.max)
        let sequence = UInt16.random(in: 0...UInt16.max)
        let packet = echoPacket(ipv6: ipv6, identifier: identifier, sequence: sequence)
        let started = mono()
        let sent = endpoint.withSockAddr { pointer, length in
            packet.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return sendto(fd, base, raw.count, 0, pointer, length)
            }
        }
        if sent < 0 {
            let error = errno
            if error == EHOSTUNREACH || error == ENETUNREACH || error == EHOSTDOWN {
                return ProbeOutcome(status: .unreachable, rttMs: nil, message: posixMessage(error))
            }
            return ProbeOutcome(status: .error, rttMs: nil, message: posixMessage(error))
        }

        var buffer = [UInt8](repeating: 0, count: 2048)
        let deadline = mono() + timeout
        while mono() < deadline {
            let remaining = deadline - mono()
            applyReceiveTimeout(fd, min(max(remaining, 0.05), timeout))
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return recvfrom(fd, base, raw.count, 0, nil, nil)
            }
            if count < 0 {
                let error = errno
                if error == EAGAIN || error == EWOULDBLOCK || error == ETIMEDOUT {
                    return ProbeOutcome(status: .timeout, rttMs: nil, message: nil)
                }
                return ProbeOutcome(status: .error, rttMs: nil, message: posixMessage(error))
            }
            if count == 0 { continue }
            let kind = classifyICMPEcho(
                Array(buffer.prefix(count)),
                count: count,
                ipv6: ipv6,
                identifier: identifier,
                sequence: sequence
            )
            switch kind {
            case .reply:
                return ProbeOutcome(status: .success, rttMs: (mono() - started) * 1000, message: nil)
            case .unreachable:
                return ProbeOutcome(status: .unreachable, rttMs: nil, message: "адресат недоступен")
            case .ignore:
                continue
            }
        }
        return ProbeOutcome(status: .timeout, rttMs: nil, message: nil)
    }
}

private func echoPacket(ipv6: Bool, identifier: UInt16, sequence: UInt16) -> [UInt8] {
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

// MARK: - TCP

enum TCPConnect {
    static func measure(endpoints: [Endpoint], port: Int, timeout: TimeInterval) -> ProbeOutcome {
        let port = UInt16(min(max(port, 1), 65535))
        let deadline = mono() + timeout
        var last = ProbeOutcome(status: .error, rttMs: nil, message: "нет адреса")
        var refused: ProbeOutcome?
        for endpoint in endpoints {
            let remaining = deadline - mono()
            if remaining < 0.05 { break }
            let outcome = connectOne(endpoint.withPort(port), timeout: remaining)
            if outcome.status == .success { return outcome }
            if outcome.status == .refused {
                refused = outcome
                continue
            }
            last = outcome
        }
        return refused ?? last
    }

    private static func connectOne(_ endpoint: Endpoint, timeout: TimeInterval) -> ProbeOutcome {
        let fd = openStreamSocket(family: endpoint.family)
        if fd < 0 {
            return ProbeOutcome(status: .error, rttMs: nil, message: posixMessage(errno))
        }
        defer { socketClose(fd) }
        setsockoptIgnoreSIGPipe(fd)
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0 else {
            return ProbeOutcome(status: .error, rttMs: nil, message: posixMessage(errno))
        }
        guard fcntl(fd, F_SETFL, Int32(flags) | Int32(O_NONBLOCK)) >= 0 else {
            return ProbeOutcome(status: .error, rttMs: nil, message: posixMessage(errno))
        }

        let started = mono()
        let connected = endpoint.withSockAddr { pointer, length in
            connect(fd, pointer, length)
        }
        if connected == 0 {
            return ProbeOutcome(status: .success, rttMs: (mono() - started) * 1000, message: nil)
        }
        if errno != EINPROGRESS {
            return mapConnect(errno, rtt: (mono() - started) * 1000)
        }

        var pollFD = pollfd()
        pollFD.fd = fd
        pollFD.events = Int16(POLLOUT)
        pollFD.revents = 0
        let milliseconds = Int32(max(1, timeout * 1000))
        let polled = withUnsafeMutablePointer(to: &pollFD) { pointer in
            poll(pointer, 1, milliseconds)
        }
        if polled == 0 {
            return ProbeOutcome(status: .timeout, rttMs: nil, message: nil)
        }
        if polled < 0 {
            return ProbeOutcome(status: .error, rttMs: nil, message: posixMessage(errno))
        }
        var soError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length)
        let rtt = (mono() - started) * 1000
        if soError == 0 {
            return ProbeOutcome(status: .success, rttMs: rtt, message: nil)
        }
        return mapConnect(soError, rtt: rtt)
    }
}

private func mapConnect(_ error: Int32, rtt: Double) -> ProbeOutcome {
    switch error {
    case ECONNREFUSED:
        return ProbeOutcome(status: .refused, rttMs: rtt, message: "соединение отклонено")
    case ETIMEDOUT:
        return ProbeOutcome(status: .timeout, rttMs: nil, message: nil)
    case EHOSTUNREACH, ENETUNREACH, EHOSTDOWN:
        return ProbeOutcome(status: .unreachable, rttMs: nil, message: posixMessage(error))
    case ECONNRESET:
        return ProbeOutcome(status: .unreachable, rttMs: nil, message: "соединение сброшено")
    default:
        return ProbeOutcome(status: .error, rttMs: nil, message: posixMessage(error))
    }
}

// MARK: - /sbin/ping
//
// Запасной путь, если datagram-сокет недоступен. Аргументы передаются массивом,
// без оболочки. На macOS -W — таймаут ответа в миллисекундах.

enum PingProcess {
    static func ping(address: String, timeout: TimeInterval) -> ProbeOutcome {
        let ipv6 = address.contains(":")
        let candidates: [String]
        #if os(macOS)
        candidates = [ipv6 ? "/sbin/ping6" : "/sbin/ping"]
        #else
        candidates = ["/bin/ping", "/usr/bin/ping"]
        #endif
        guard let path = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return ProbeOutcome(status: .error, rttMs: nil, message: "нет ping")
        }
        let milliseconds = max(1, Int((timeout * 1000).rounded()))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["-n", "-c", "1", "-W", String(milliseconds), address]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return ProbeOutcome(status: .error, rttMs: nil, message: error.localizedDescription)
        }
        let deadline = Date().addingTimeInterval(timeout + 0.8)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        } else {
            process.waitUntilExit()
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8) ?? ""
        if let rtt = parsePingMilliseconds(text) {
            return ProbeOutcome(status: .success, rttMs: rtt, message: nil)
        }
        let lowered = text.lowercased()
        if lowered.contains("unknown host") || lowered.contains("cannot resolve") || lowered.contains("nodename nor servname") {
            return ProbeOutcome(status: .dns, rttMs: nil, message: "имя не найдено")
        }
        return ProbeOutcome(status: .timeout, rttMs: nil, message: nil)
    }
}

// MARK: - POSIX helpers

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
