import Foundation

public enum Segment: String, Codable, Equatable, Hashable, Sendable, CaseIterable, Identifiable {
    case corp
    case russia
    case outside
    case custom

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .corp: return "Корп / VPN"
        case .russia: return "РФ"
        case .outside: return "Вне РФ"
        case .custom: return "Свой сегмент"
        }
    }
}

public enum ProbeMethod: Equatable, Hashable, Sendable {
    case icmp
    case tcp(port: Int)

    public func sanitized() -> ProbeMethod {
        switch self {
        case .icmp:
            return .icmp
        case .tcp(let port):
            return (1...65535).contains(port) ? self : .tcp(port: 443)
        }
    }

    public var storageToken: String {
        switch self {
        case .icmp:
            return "icmp"
        case .tcp(let port):
            return "tcp:\(port)"
        }
    }

    public var menuTitle: String {
        switch self {
        case .icmp:
            return "ICMP-эхо"
        case .tcp(let port):
            return "TCP \(port)"
        }
    }
}

extension ProbeMethod: Codable {
    private enum CodingKeys: String, CodingKey {
        case kind
        case port
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "icmp":
            self = .icmp
        case "tcp":
            let port = try container.decodeIfPresent(Int.self, forKey: .port) ?? 443
            self = .tcp(port: port)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Неизвестный тип пробы: \(kind)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .icmp:
            try container.encode("icmp", forKey: .kind)
        case .tcp(let port):
            try container.encode("tcp", forKey: .kind)
            try container.encode(port, forKey: .port)
        }
    }
}

public enum SampleStatus: String, Codable, Equatable, Hashable, Sendable {
    case success
    case timeout
    case unreachable
    case refused
    case dns
    case error

    /// TCP RST доказывает, что путь жив: это не потеря пакета.
    public var countsAsLoss: Bool {
        switch self {
        case .success, .refused:
            return false
        case .timeout, .unreachable, .dns, .error:
            return true
        }
    }
}

public struct ProbeHost: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var address: String
    public var colorHex: String
    public var probe: ProbeMethod
    public var enabled: Bool

    public init(id: UUID, name: String, address: String, colorHex: String, probe: ProbeMethod, enabled: Bool) {
        self.id = id
        self.name = name
        self.address = address
        self.colorHex = colorHex
        self.probe = probe
        self.enabled = enabled
    }

    public var displayName: String {
        if !name.isEmpty { return name }
        if !address.isEmpty { return address }
        return "Без имени"
    }
}

public struct HostGroup: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var shortName: String
    public var segment: Segment
    public var hosts: [ProbeHost]

    public init(id: UUID, name: String, shortName: String, segment: Segment, hosts: [ProbeHost]) {
        self.id = id
        self.name = name
        self.shortName = shortName
        self.segment = segment
        self.hosts = hosts
    }

    public var logName: String {
        shortName.isEmpty ? name : shortName
    }
}

public enum TimeWindow: String, Codable, Equatable, Hashable, Sendable, CaseIterable, Identifiable {
    case m5
    case m15
    case h1
    case h6

    public var id: String { rawValue }

    public var seconds: TimeInterval {
        switch self {
        case .m5: return 5 * 60
        case .m15: return 15 * 60
        case .h1: return 60 * 60
        case .h6: return 6 * 60 * 60
        }
    }

    public var title: String {
        switch self {
        case .m5: return "5 мин"
        case .m15: return "15 мин"
        case .h1: return "1 ч"
        case .h6: return "6 ч"
        }
    }
}

public struct AppConfig: Codable, Equatable, Sendable {
    public var version: Int
    public var intervalSeconds: Double
    public var timeoutSeconds: Double
    public var thresholdMs: Double
    public var window: TimeWindow
    public var groups: [HostGroup]

    public init(
        version: Int = 1,
        intervalSeconds: Double,
        timeoutSeconds: Double,
        thresholdMs: Double,
        window: TimeWindow,
        groups: [HostGroup]
    ) {
        self.version = version
        self.intervalSeconds = intervalSeconds
        self.timeoutSeconds = timeoutSeconds
        self.thresholdMs = thresholdMs
        self.window = window
        self.groups = groups
    }

    public static func fresh() -> AppConfig {
        AppConfig(
            intervalSeconds: 1,
            timeoutSeconds: 2,
            thresholdMs: 300,
            window: .m15,
            groups: [
                HostGroup(
                    id: UUID(),
                    name: "Корп (через VPN)",
                    shortName: "Корп",
                    segment: .corp,
                    hosts: [
                        ProbeHost(id: UUID(), name: "Ресурс 1", address: "", colorHex: "#4C8DFF", probe: .tcp(port: 443), enabled: true),
                        ProbeHost(id: UUID(), name: "Ресурс 2", address: "", colorHex: "#3DDCFF", probe: .tcp(port: 443), enabled: true),
                        ProbeHost(id: UUID(), name: "Ресурс 3", address: "", colorHex: "#7AA2FF", probe: .tcp(port: 443), enabled: true),
                    ]
                ),
                HostGroup(
                    id: UUID(),
                    name: "РФ",
                    shortName: "РФ",
                    segment: .russia,
                    hosts: [
                        ProbeHost(id: UUID(), name: "ya.ru", address: "ya.ru", colorHex: "#F5A623", probe: .icmp, enabled: true),
                        ProbeHost(id: UUID(), name: "vk.com", address: "vk.com", colorHex: "#E6C200", probe: .icmp, enabled: true),
                        ProbeHost(id: UUID(), name: "sberbank.ru", address: "sberbank.ru", colorHex: "#E07A3D", probe: .icmp, enabled: true),
                    ]
                ),
                HostGroup(
                    id: UUID(),
                    name: "Вне РФ",
                    shortName: "Вне РФ",
                    segment: .outside,
                    hosts: [
                        ProbeHost(id: UUID(), name: "1.1.1.1", address: "1.1.1.1", colorHex: "#3ECF8E", probe: .icmp, enabled: true),
                        ProbeHost(id: UUID(), name: "8.8.8.8", address: "8.8.8.8", colorHex: "#6FCF97", probe: .icmp, enabled: true),
                        ProbeHost(id: UUID(), name: "github.com", address: "github.com", colorHex: "#A8E063", probe: .icmp, enabled: true),
                    ]
                ),
            ]
        )
    }

    public func sanitized() -> AppConfig {
        var copy = self
        copy.version = 1
        copy.intervalSeconds = min(max(intervalSeconds, 0.2), 60)
        copy.timeoutSeconds = min(max(timeoutSeconds, 0.2), 30)
        copy.thresholdMs = min(max(thresholdMs, 1), 60_000)
        copy.groups = groups.map { group in
            var group = group
            if group.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                group.name = "Группа"
            }
            group.hosts = group.hosts.map { host in
                var host = host
                host.probe = host.probe.sanitized()
                if !Self.isHexColor(host.colorHex) {
                    host.colorHex = "#888888"
                }
                return host
            }
            return group
        }
        return copy
    }

    public static func isHexColor(_ value: String) -> Bool {
        guard value.count == 7, value.first == "#" else { return false }
        let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        return value.dropFirst().unicodeScalars.allSatisfy { hex.contains($0) }
    }

    public mutating func moveHosts(in groupID: UUID, from offsets: IndexSet, to destination: Int) {
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
        var hosts = groups[index].hosts
        let moving = offsets.sorted().compactMap { hosts.indices.contains($0) ? hosts[$0] : nil }
        for offset in offsets.sorted(by: >) where hosts.indices.contains(offset) {
            hosts.remove(at: offset)
        }
        let removedBefore = offsets.filter { $0 < destination }.count
        let insertion = min(max(destination - removedBefore, 0), hosts.count)
        hosts.insert(contentsOf: moving, at: insertion)
        groups[index].hosts = hosts
    }

    public mutating func moveGroup(_ groupID: UUID, direction: Int) {
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
        let target = index + direction
        guard groups.indices.contains(target) else { return }
        groups.swapAt(index, target)
    }

    public mutating func moveHost(_ hostID: UUID, toGroup groupID: UUID, before beforeID: UUID?) {
        if beforeID == hostID { return }
        guard let sourceIndex = groups.firstIndex(where: { $0.hosts.contains(where: { $0.id == hostID }) }),
              let hostIndex = groups[sourceIndex].hosts.firstIndex(where: { $0.id == hostID }) else { return }
        let host = groups[sourceIndex].hosts[hostIndex]
        groups[sourceIndex].hosts.remove(at: hostIndex)
        guard let destIndex = groups.firstIndex(where: { $0.id == groupID }) else {
            groups[sourceIndex].hosts.insert(host, at: min(hostIndex, groups[sourceIndex].hosts.count))
            return
        }
        if let beforeID, let beforeIndex = groups[destIndex].hosts.firstIndex(where: { $0.id == beforeID }) {
            groups[destIndex].hosts.insert(host, at: beforeIndex)
        } else {
            groups[destIndex].hosts.append(host)
        }
    }

    public mutating func deleteHost(_ hostID: UUID) {
        for index in groups.indices {
            groups[index].hosts.removeAll { $0.id == hostID }
        }
    }

    public mutating func deleteGroup(_ groupID: UUID) {
        groups.removeAll { $0.id == groupID }
    }

    public mutating func upsert(host: ProbeHost, in groupID: UUID) {
        if let currentGroup = groups.firstIndex(where: { $0.hosts.contains(where: { $0.id == host.id }) }),
           groups[currentGroup].id == groupID,
           let hostIndex = groups[currentGroup].hosts.firstIndex(where: { $0.id == host.id }) {
            groups[currentGroup].hosts[hostIndex] = host
            return
        }
        for index in groups.indices {
            groups[index].hosts.removeAll { $0.id == host.id }
        }
        guard let destination = groups.firstIndex(where: { $0.id == groupID }) else { return }
        groups[destination].hosts.append(host)
    }

    public func host(id: UUID) -> ProbeHost? {
        for group in groups {
            if let host = group.hosts.first(where: { $0.id == id }) {
                return host
            }
        }
        return nil
    }

    public func group(containing hostID: UUID) -> HostGroup? {
        groups.first { group in group.hosts.contains { $0.id == hostID } }
    }
}

public struct Sample: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var hostID: UUID
    public var tickMs: Int64
    public var rttMs: Double?
    public var status: SampleStatus
    public var note: String?

    public init(id: UUID, hostID: UUID, tickMs: Int64, rttMs: Double?, status: SampleStatus, note: String? = nil) {
        self.id = id
        self.hostID = hostID
        self.tickMs = tickMs
        self.rttMs = rttMs
        self.status = status
        self.note = note
    }

    public var tick: Date {
        Date(timeIntervalSince1970: Double(tickMs) / 1000)
    }
}

public struct ProbeOutcome: Equatable, Sendable {
    public var status: SampleStatus
    public var rttMs: Double?
    public var message: String?
    /// IP, до которого дошла проба после DNS (для подсказки в интерфейсе).
    public var resolvedTarget: String?

    public init(status: SampleStatus, rttMs: Double?, message: String?, resolvedTarget: String? = nil) {
        self.status = status
        self.rttMs = rttMs
        self.message = message
        self.resolvedTarget = resolvedTarget
    }
}

public protocol HostProbing: Sendable {
    func probe(
        address: String,
        method: ProbeMethod,
        timeout: TimeInterval,
        segment: Segment?
    ) async -> ProbeOutcome
}

public enum ProbePlan {
    public static func targets(in groups: [HostGroup]) -> [ProbeHost] {
        groups.flatMap { group in
            group.hosts.filter { $0.enabled && normalizedAddress($0.address) != nil }
        }
    }

    /// Хосты, чья прошлая проба ещё не вернулась, в этот такт не берутся.
    /// Остальные стартуют сразу: зависший корпоративный DNS их не держит.
    public static func due(in groups: [HostGroup], busy: Set<UUID>) -> [ProbeHost] {
        targets(in: groups).filter { !busy.contains($0.id) }
    }
}

public enum IPAddressFamily: Equatable, Sendable {
    case v4
    case v6
}

/// Числовой адрес не нужно отдавать системному DNS. После обрыва VPN резолвер
/// часто зависает даже на `1.1.1.1`, если не сказать ему, что это уже IP.
public func numericAddressFamily(_ raw: String) -> IPAddressFamily? {
    var host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if host.hasPrefix("["), host.hasSuffix("]"), host.count >= 2 {
        host.removeFirst()
        host.removeLast()
    }
    if host.contains(":") {
        return isIPv6Literal(host) ? .v6 : nil
    }
    return isIPv4Literal(host) ? .v4 : nil
}

private func isIPv4Literal(_ host: String) -> Bool {
    let parts = host.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 4 else { return false }
    return parts.allSatisfy { part in
        guard part.count >= 1, part.count <= 3, part.allSatisfy(\.isNumber) else { return false }
        if part.count > 1, part.hasPrefix("0") { return false }
        guard let value = Int(part), (0...255).contains(value) else { return false }
        return true
    }
}

private func isIPv6Literal(_ host: String) -> Bool {
    let text = host.lowercased()
    guard text.contains(":"), !text.contains(":::") else { return false }
    let halves = text.components(separatedBy: "::")
    guard halves.count <= 2 else { return false }
    func groups(_ side: String) -> [String]? {
        if side.isEmpty { return [] }
        let parts = side.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        if parts.contains(where: \.isEmpty) { return nil }
        return parts
    }
    guard let left = groups(halves[0]) else { return false }
    let right: [String]
    if halves.count == 2 {
        guard let parsed = groups(halves[1]) else { return false }
        right = parsed
    } else {
        right = []
    }
    if halves.count == 1, left.count != 8 { return false }
    if halves.count == 2, left.count + right.count > 7 { return false }
    if halves.count == 2, left.isEmpty, right.isEmpty { return true }
    return (left + right).allSatisfy { group in
        (1...4).contains(group.count) && group.allSatisfy(\.isHexDigit)
    }
}

/// Живые пробы перекрывают уже сохранённые с тем же хостом и тактом.
public func mergingSamples(_ current: [Sample], with stored: [Sample]) -> [Sample] {
    var byKey: [String: Sample] = [:]
    for sample in stored {
        byKey["\(sample.hostID.uuidString)|\(sample.tickMs)"] = sample
    }
    for sample in current {
        byKey["\(sample.hostID.uuidString)|\(sample.tickMs)"] = sample
    }
    return byKey.values.sorted { lhs, rhs in
        if lhs.tickMs != rhs.tickMs { return lhs.tickMs < rhs.tickMs }
        return lhs.hostID.uuidString < rhs.hostID.uuidString
    }
}

public func tickMilliseconds(_ date: Date) -> Int64 {
    Int64((date.timeIntervalSince1970 * 1000).rounded())
}

public func date(fromMilliseconds ms: Int64) -> Date {
    Date(timeIntervalSince1970: Double(ms) / 1000)
}

private let addressAllowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.-:[]%_")

public func normalizedAddress(_ raw: String) -> String? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 253 else { return nil }
    guard !trimmed.hasPrefix("-"), !trimmed.hasPrefix(".") else { return nil }
    guard !trimmed.contains("..") else { return nil }
    guard trimmed.unicodeScalars.allSatisfy({ addressAllowed.contains($0) }) else { return nil }
    return trimmed
}

/// Разбирает строку macOS `/sbin/ping`: `time=11.234 ms`.
public func parsePingMilliseconds(_ text: String) -> Double? {
    guard let range = text.range(of: "time=") else { return nil }
    var number = ""
    for character in text[range.upperBound...] {
        if character.isNumber || character == "." {
            number.append(character)
        } else {
            break
        }
    }
    guard !number.isEmpty, number != "." else { return nil }
    return Double(number)
}

public enum Palette {
    public static let swatches: [String] = [
        "#4C8DFF", "#3DDCFF", "#7AA2FF",
        "#F5A623", "#E6C200", "#E07A3D",
        "#3ECF8E", "#6FCF97", "#A8E063",
        "#C58BFF", "#FF6B8A", "#8E8E93",
    ]

    public static func next(used: [String]) -> String {
        if let free = swatches.first(where: { color in !used.contains(color) }) {
            return free
        }
        return swatches[used.count % swatches.count]
    }
}
