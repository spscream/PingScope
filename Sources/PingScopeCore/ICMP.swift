import Foundation

/// Сумма с дополнением до единицы, RFC 1071. Слова — big-endian, нечётный хвост
/// дополняется нулём справа. Поле контрольной суммы в пакете перед вызовом должно быть 0.
public func internetChecksum(_ bytes: [UInt8]) -> UInt16 {
    var sum: UInt32 = 0
    var index = 0
    while index + 1 < bytes.count {
        sum += (UInt32(bytes[index]) << 8) | UInt32(bytes[index + 1])
        index += 2
    }
    if index < bytes.count {
        sum += UInt32(bytes[index]) << 8
    }
    while sum > 0xFFFF {
        sum = (sum & 0xFFFF) + (sum >> 16)
    }
    return ~UInt16(truncatingIfNeeded: sum)
}

public enum ICMPEchoKind: Equatable, Sendable {
    case reply
    case unreachable
    case ignore
}

/// Разбор ответа ICMP. Darwin отдаёт каждый ответ всем SOCK_DGRAM ICMP-сокетам,
/// поэтому эхо и «адресат недоступен» принимаются только при совпадении identifier и sequence.
/// У v4 unreachable исходный пакет лежит после 8 байт ICMP, дальше пропускается внутренний IP-заголовок.
/// У v6 — после 8 байт ICMP и 40 байт IPv6. Снаружи по-прежнему может стоять IPv4-заголовок.
public func classifyICMPEcho(
    _ buffer: [UInt8],
    count: Int? = nil,
    ipv6: Bool,
    identifier: UInt16,
    sequence: UInt16
) -> ICMPEchoKind {
    let count = min(count ?? buffer.count, buffer.count)
    func matches(at offset: Int) -> Bool {
        guard offset >= 0, count >= offset + 8 else { return false }
        let id = UInt16(buffer[offset + 4]) << 8 | UInt16(buffer[offset + 5])
        let seq = UInt16(buffer[offset + 6]) << 8 | UInt16(buffer[offset + 7])
        return id == identifier && seq == sequence
    }
    func look(at offset: Int) -> ICMPEchoKind {
        guard count >= offset + 8, offset >= 0 else { return .ignore }
        let type = buffer[offset]
        if ipv6 {
            if type == 129 {
                return matches(at: offset) ? .reply : .ignore
            }
            if type == 1 {
                return matches(at: offset + 8 + 40) ? .unreachable : .ignore
            }
        } else {
            if type == 0 {
                return matches(at: offset) ? .reply : .ignore
            }
            if type == 3 {
                let inner = offset + 8
                guard count > inner, buffer[inner] >> 4 == 4 else { return .ignore }
                let header = Int(buffer[inner] & 0x0F) * 4
                guard header >= 20 else { return .ignore }
                return matches(at: inner + header) ? .unreachable : .ignore
            }
        }
        return .ignore
    }
    let direct = look(at: 0)
    if direct != .ignore { return direct }
    if !ipv6, count >= 28, buffer[0] >> 4 == 4 {
        let header = Int(buffer[0] & 0x0F) * 4
        guard header >= 20, header < count else { return .ignore }
        return look(at: header)
    }
    return .ignore
}

public enum ICMPTraceKind: Equatable, Sendable {
    case reply
    case timeExceeded
    case unreachableHop
    case ignore
}

/// Смещение до 8 байт ICMP echo (type/id/seq) внутри IPv4 ICMP error (11/3) после заголовка ICMP.
public func ipv4EmbeddedEchoOffset(in buffer: [UInt8], count: Int, icmpOffset: Int) -> Int? {
    guard icmpOffset >= 0, count >= icmpOffset + 8 else { return nil }
    let inner = icmpOffset + 8
    guard count > inner, buffer[inner] >> 4 == 4 else { return nil }
    let header = Int(buffer[inner] & 0x0F) * 4
    guard header >= 20, inner + header + 8 <= count else { return nil }
    return inner + header
}

/// Разбор ICMP-ответа для трассировки: echo reply, time exceeded и destination unreachable
/// с совпавшим вложенным echo.
public func classifyICMPTrace(
    _ buffer: [UInt8],
    count: Int? = nil,
    ipv6: Bool,
    identifier: UInt16,
    sequence: UInt16
) -> ICMPTraceKind {
    let count = min(count ?? buffer.count, buffer.count)
    func matches(at offset: Int) -> Bool {
        guard offset >= 0, count >= offset + 8 else { return false }
        let id = UInt16(buffer[offset + 4]) << 8 | UInt16(buffer[offset + 5])
        let seq = UInt16(buffer[offset + 6]) << 8 | UInt16(buffer[offset + 7])
        return id == identifier && seq == sequence
    }
    func look(at offset: Int) -> ICMPTraceKind {
        guard count >= offset + 8, offset >= 0 else { return .ignore }
        let type = buffer[offset]
        if ipv6 {
            if type == 129 {
                return matches(at: offset) ? .reply : .ignore
            }
            if type == 3 {
                return matches(at: offset + 8 + 40) ? .timeExceeded : .ignore
            }
            if type == 1 {
                return matches(at: offset + 8 + 40) ? .unreachableHop : .ignore
            }
        } else {
            if type == 0 {
                return matches(at: offset) ? .reply : .ignore
            }
            if type == 11 {
                guard let echoOffset = ipv4EmbeddedEchoOffset(in: buffer, count: count, icmpOffset: offset) else {
                    return .ignore
                }
                return matches(at: echoOffset) ? .timeExceeded : .ignore
            }
            if type == 3 {
                guard let echoOffset = ipv4EmbeddedEchoOffset(in: buffer, count: count, icmpOffset: offset) else {
                    return .ignore
                }
                return matches(at: echoOffset) ? .unreachableHop : .ignore
            }
        }
        return .ignore
    }
    let direct = look(at: 0)
    if direct != .ignore { return direct }
    if !ipv6, count >= 28, buffer[0] >> 4 == 4 {
        let header = Int(buffer[0] & 0x0F) * 4
        guard header >= 20, header < count else { return .ignore }
        return look(at: header)
    }
    return .ignore
}
