import Darwin
import Dispatch
import Foundation
import PingScopeCore

public struct SystemProber: HostProbing {
    public init() {}

    public func probe(address: String, method: ProbeMethod, timeout: TimeInterval) async -> ProbeOutcome {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: ProbeEngine.probe(address: address, method: method, timeout: timeout))
            }
        }
    }
}

enum ProbeEngine {
    static func probe(address: String, method: ProbeMethod, timeout: TimeInterval) -> ProbeOutcome {
        guard normalizedAddress(address) != nil else {
            return ProbeOutcome(status: .error, rttMs: nil, message: "некорректный адрес")
        }
        let timeout = min(max(timeout, 0.2), 30)
        switch method {
        case .icmp:
            let outcome = ICMPEcho.ping(address: address, timeout: timeout)
            if outcome.status == .error {
                return PingProcess.ping(address: address, timeout: timeout)
            }
            return outcome
        case .tcp(let port):
            return TCPConnect.measure(address: address, port: port, timeout: timeout)
        }
    }
}

// MARK: - ICMP
//
// macOS позволяет эхо без root через datagram-сокет:
// socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP). Контрольную сумму оставляем 0 —
// её подставляет ядро. Если сокет не создался, вызывающий код переходит на /sbin/ping.

enum ICMPEcho {
    static func ping(address: String, timeout: TimeInterval) -> ProbeOutcome {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        var info: UnsafeMutablePointer<addrinfo>?
        let code = getaddrinfo(address, nil, &hints, &info)
        guard code == 0, let first = info else {
            let message = code == 0 ? "нет адреса" : String(cString: gai_strerror(code))
            return ProbeOutcome(status: .dns, rttMs: nil, message: message)
        }
        defer { freeaddrinfo(first) }

        var last = ProbeOutcome(status: .error, rttMs: nil, message: "нет адреса")
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let ai = cursor {
            let family = ai.pointee.ai_family
            if family == AF_INET || family == AF_INET6 {
                last = ping(address: ai, timeout: timeout)
                if last.status == .success || last.status == .timeout || last.status == .unreachable {
                    return last
                }
            }
            cursor = ai.pointee.ai_next
        }
        return last
    }

    private static func ping(address ai: UnsafeMutablePointer<addrinfo>, timeout: TimeInterval) -> ProbeOutcome {
        let ipv6 = ai.pointee.ai_family == AF_INET6
        let proto: Int32 = ipv6 ? IPPROTO_ICMPV6 : IPPROTO_ICMP
        let fd = socket(ai.pointee.ai_family, SOCK_DGRAM, proto)
        if fd < 0 {
            return ProbeOutcome(status: .error, rttMs: nil, message: "ICMP-сокет: \(posixMessage(errno))")
        }
        defer { Darwin.close(fd) }

        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
        if ipv6 {
            var offset: Int32 = 2
            setsockopt(fd, IPPROTO_IPV6, IPV6_CHECKSUM, &offset, socklen_t(MemoryLayout.size(ofValue: offset)))
        }
        applyReceiveTimeout(fd, timeout)

        let sequence = UInt16.random(in: 1...UInt16.max)
        let packet = echoPacket(type: ipv6 ? 128 : 8, sequence: sequence)
        let started = mono()
        let sent = packet.withUnsafeBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return sendto(fd, base, raw.count, 0, ai.pointee.ai_addr, ai.pointee.ai_addrlen)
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
            let kind = classify(buffer: buffer, count: count, ipv6: ipv6)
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

private enum ICMPKind {
    case reply
    case unreachable
    case ignore
}

private func echoPacket(type: UInt8, sequence: UInt16) -> [UInt8] {
    var packet = [UInt8](repeating: 0, count: 16)
    packet[0] = type
    packet[6] = UInt8(sequence >> 8)
    packet[7] = UInt8(truncatingIfNeeded: sequence)
    packet[8] = 0x50
    packet[9] = 0x53
    return packet
}

private func classify(buffer: [UInt8], count: Int, ipv6: Bool) -> ICMPKind {
    func look(at offset: Int) -> ICMPKind {
        guard count >= offset + 8 else { return .ignore }
        let type = buffer[offset]
        if ipv6 {
            if type == 129 { return .reply }
            if type == 1 { return .unreachable }
        } else {
            if type == 0 { return .reply }
            if type == 3 { return .unreachable }
        }
        return .ignore
    }
    let direct = look(at: 0)
    if direct != .ignore { return direct }
    if !ipv6, count >= 28, buffer[0] >> 4 == 4 {
        let header = Int(buffer[0] & 0x0F) * 4
        return look(at: header)
    }
    return .ignore
}

// MARK: - TCP

enum TCPConnect {
    static func measure(address: String, port: Int, timeout: TimeInterval) -> ProbeOutcome {
        let port = min(max(port, 1), 65535)
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var info: UnsafeMutablePointer<addrinfo>?
        let code = getaddrinfo(address, String(port), &hints, &info)
        guard code == 0, let first = info else {
            let message = code == 0 ? "нет адреса" : String(cString: gai_strerror(code))
            return ProbeOutcome(status: .dns, rttMs: nil, message: message)
        }
        defer { freeaddrinfo(first) }

        let deadline = mono() + timeout
        var last = ProbeOutcome(status: .error, rttMs: nil, message: "нет адреса")
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let ai = cursor {
            let remaining = deadline - mono()
            if remaining <= 0 {
                return ProbeOutcome(status: .timeout, rttMs: nil, message: nil)
            }
            last = connectOne(ai, timeout: remaining)
            if last.status == .success || last.status == .refused {
                return last
            }
            if last.status == .timeout, ai.pointee.ai_next == nil {
                return last
            }
            cursor = ai.pointee.ai_next
        }
        return last
    }

    private static func connectOne(_ ai: UnsafeMutablePointer<addrinfo>, timeout: TimeInterval) -> ProbeOutcome {
        let fd = socket(ai.pointee.ai_family, SOCK_STREAM, 0)
        if fd < 0 {
            return ProbeOutcome(status: .error, rttMs: nil, message: posixMessage(errno))
        }
        defer { Darwin.close(fd) }
        var noSignal: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout.size(ofValue: noSignal)))
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0 else {
            return ProbeOutcome(status: .error, rttMs: nil, message: posixMessage(errno))
        }
        guard fcntl(fd, F_SETFL, Int32(flags) | Int32(O_NONBLOCK)) >= 0 else {
            return ProbeOutcome(status: .error, rttMs: nil, message: posixMessage(errno))
        }

        let started = mono()
        let connected = Darwin.connect(fd, ai.pointee.ai_addr, ai.pointee.ai_addrlen)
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
        let path = ipv6 ? "/sbin/ping6" : "/sbin/ping"
        guard FileManager.default.isExecutableFile(atPath: path) else {
            return ProbeOutcome(status: .error, rttMs: nil, message: "нет \(path)")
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
