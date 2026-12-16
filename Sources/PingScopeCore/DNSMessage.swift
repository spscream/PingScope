import Foundation

public struct DNSAnswer: Equatable, Sendable {
    public var rcode: Int
    public var ipv4: [String]
    public var ipv6: [String]

    public init(rcode: Int, ipv4: [String], ipv6: [String]) {
        self.rcode = rcode
        self.ipv4 = ipv4
        self.ipv6 = ipv6
    }
}

/// Сборка и разбор короткого DNS-запроса. Сеть сюда не ходит: пакет гоняет код проб.
public enum DNSMessage {
    public static let typeA: UInt16 = 1
    public static let typeAAAA: UInt16 = 28

    public static func encodeQuery(id: UInt16, name: String, type: UInt16) -> [UInt8]? {
        let labels = name.split(separator: ".").map(String.init)
        guard !labels.isEmpty else { return nil }
        var packet: [UInt8] = [
            UInt8(id >> 8), UInt8(truncatingIfNeeded: id),
            0x01, 0x00,
            0x00, 0x01,
            0x00, 0x00,
            0x00, 0x00,
            0x00, 0x00,
        ]
        for label in labels {
            let bytes = Array(label.utf8)
            guard !bytes.isEmpty, bytes.count <= 63 else { return nil }
            packet.append(UInt8(bytes.count))
            packet.append(contentsOf: bytes)
        }
        packet.append(0)
        packet.append(UInt8(type >> 8))
        packet.append(UInt8(truncatingIfNeeded: type))
        packet.append(0x00)
        packet.append(0x01)
        guard packet.count <= 512 else { return nil }
        return packet
    }

    public static func decode(_ message: [UInt8], expectedID: UInt16) -> DNSAnswer? {
        guard message.count >= 12 else { return nil }
        let id = UInt16(message[0]) << 8 | UInt16(message[1])
        guard id == expectedID else { return nil }
        let flags = UInt16(message[2]) << 8 | UInt16(message[3])
        guard flags & 0x8000 != 0 else { return nil }
        let rcode = Int(flags & 0x000F)
        let questions = Int(UInt16(message[4]) << 8 | UInt16(message[5]))
        let answers = Int(UInt16(message[6]) << 8 | UInt16(message[7]))
        var offset = 12
        for _ in 0..<questions {
            guard skipName(in: message, offset: &offset) else { return nil }
            guard offset + 4 <= message.count else { return nil }
            offset += 4
        }
        var ipv4: [String] = []
        var ipv6: [String] = []
        for _ in 0..<answers {
            guard skipName(in: message, offset: &offset) else { return nil }
            guard offset + 10 <= message.count else { return nil }
            let type = Int(UInt16(message[offset]) << 8 | UInt16(message[offset + 1]))
            let length = Int(UInt16(message[offset + 8]) << 8 | UInt16(message[offset + 9]))
            offset += 10
            guard length >= 0, offset + length <= message.count else { return nil }
            if type == Int(typeA), length == 4 {
                ipv4.append(message[offset..<(offset + 4)].map(String.init).joined(separator: "."))
            } else if type == Int(typeAAAA), length == 16 {
                ipv6.append(formatIPv6(Array(message[offset..<(offset + 16)])))
            }
            offset += length
        }
        return DNSAnswer(rcode: rcode, ipv4: ipv4, ipv6: ipv6)
    }

    private static func skipName(in message: [UInt8], offset: inout Int) -> Bool {
        var cursor = offset
        var consumedPointer = false
        var hops = 0
        while cursor < message.count, hops < 16 {
            let length = Int(message[cursor])
            if length == 0 {
                cursor += 1
                if !consumedPointer { offset = cursor }
                return true
            }
            if length & 0xC0 == 0xC0 {
                guard cursor + 1 < message.count else { return false }
                if !consumedPointer {
                    offset = cursor + 2
                    consumedPointer = true
                }
                let pointer = (length & 0x3F) << 8 | Int(message[cursor + 1])
                guard pointer < message.count else { return false }
                cursor = pointer
                hops += 1
                continue
            }
            guard length & 0xC0 == 0 else { return false }
            guard cursor + 1 + length <= message.count else { return false }
            cursor += 1 + length
            if !consumedPointer { offset = cursor }
        }
        return false
    }

    private static func formatIPv6(_ bytes: [UInt8]) -> String {
        guard bytes.count == 16 else { return "" }
        var parts: [String] = []
        var index = 0
        while index < 16 {
            let value = UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1])
            parts.append(String(value, radix: 16))
            index += 2
        }
        return parts.joined(separator: ":")
    }
}
