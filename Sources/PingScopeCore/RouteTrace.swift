import Foundation

public enum RouteSparkSample: Equatable, Sendable {
    case loss
    case rtt(Double)
}

/// Завершённая проба хопа: либо ответ с адресом, либо таймаут.
public enum RouteHopProbeResult: Equatable, Sendable {
    case response(address: String, rttMs: Double)
    case timeout
}

public struct RouteHopRecord: Equatable, Sendable {
    public var hop: Int
    public var address: String?
    public var completedProbes: Int
    public var timeouts: Int
    public var lastRTTMs: Double?
    public var sumRTTMs: Double
    public var successCount: Int
    public var minRTTMs: Double?
    public var maxRTTMs: Double?
    public var sparkline: [RouteSparkSample]
    public var responseCount: Int

    public init(hop: Int) {
        self.hop = hop
        self.address = nil
        self.completedProbes = 0
        self.timeouts = 0
        self.lastRTTMs = nil
        self.sumRTTMs = 0
        self.successCount = 0
        self.minRTTMs = nil
        self.maxRTTMs = nil
        self.sparkline = []
        self.responseCount = 0
    }

    public var lossPercent: Double? {
        guard completedProbes > 0 else { return nil }
        return (Double(timeouts) / Double(completedProbes)) * 100
    }

    public var averageRTTMs: Double? {
        guard successCount > 0 else { return nil }
        return sumRTTMs / Double(successCount)
    }

    public mutating func apply(_ result: RouteHopProbeResult) {
        completedProbes += 1
        switch result {
        case .response(let ip, let rtt):
            address = ip
            lastRTTMs = rtt
            sumRTTMs += rtt
            successCount += 1
            responseCount += 1
            minRTTMs = minRTTMs.map { min($0, rtt) } ?? rtt
            maxRTTMs = maxRTTMs.map { max($0, rtt) } ?? rtt
            appendSpark(.rtt(rtt))
        case .timeout:
            timeouts += 1
            appendSpark(.loss)
        }
    }

    private mutating func appendSpark(_ sample: RouteSparkSample) {
        sparkline.append(sample)
        if sparkline.count > 30 {
            sparkline.removeFirst(sparkline.count - 30)
        }
    }
}

public enum RouteHopHighlight: Equatable, Sendable {
    case silent
    case pathBreak
    case sag
}

public struct RouteHopRow: Equatable, Sendable, Identifiable {
    public var record: RouteHopRecord
    public var highlight: RouteHopHighlight?

    public var id: Int { record.hop }

    public init(record: RouteHopRecord, highlight: RouteHopHighlight? = nil) {
        self.record = record
        self.highlight = highlight
    }
}

public enum RouteTraceMarking {
    public static let measuredProbeMinimum = 3
    public static let breakLossThresholdPercent = 20.0
    public static let sagMinimumJumpMs = 40.0
    /// Echo reply на TTL=1 с RTT выше этого — почти наверняка `IP_TTL` не применился.
    public static let hop1DestinationEchoMaxLANMs = 50.0

    /// Первый хоп вернул echo reply с адресом цели и «дальним» RTT — трассировка бесполезна.
    public static func shouldFlagTTLNotApplied(
        hop: Int,
        responderAddress: String,
        rttMs: Double,
        destinationAddress: String?
    ) -> Bool {
        guard hop == 1, rttMs > hop1DestinationEchoMaxLANMs else { return false }
        guard let destinationAddress else { return true }
        return normalizedRouteAddress(responderAddress) == normalizedRouteAddress(destinationAddress)
    }

    private static func normalizedRouteAddress(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    public static func rows(from hops: [RouteHopRecord], destinationEchoReceived: Bool) -> [RouteHopRow] {
        let sorted = hops.sorted { $0.hop < $1.hop }
        let highlights = highlightMap(hops: sorted)
        return sorted.map { hop in
            RouteHopRow(record: hop, highlight: highlights[hop.hop])
        }
    }

    public static func shouldWarnDestinationSilent(destinationEchoReceived: Bool) -> Bool {
        !destinationEchoReceived
    }

    private static func highlightMap(hops: [RouteHopRecord]) -> [Int: RouteHopHighlight] {
        var map: [Int: RouteHopHighlight] = [:]
        let hasLaterResponse: (Int) -> Bool = { hop in
            hops.contains { $0.hop > hop && $0.responseCount > 0 }
        }

        for record in hops where record.responseCount == 0 && hasLaterResponse(record.hop) {
            map[record.hop] = .silent
        }

        let breakHop = breakHopNumber(in: hops)
        let sagHop = sagHopNumber(in: hops, excluding: breakHop)

        if let breakHop, map[breakHop] == nil {
            map[breakHop] = .pathBreak
        }
        if let sagHop, map[sagHop] == nil {
            map[sagHop] = .sag
        }
        return map
    }

    private static func breakHopNumber(in hops: [RouteHopRecord]) -> Int? {
        let sorted = hops.sorted { $0.hop < $1.hop }
        guard let candidate = sorted.first(where: isBreakCandidate) else { return nil }
        if sorted.contains(where: { $0.hop > candidate.hop && $0.responseCount > 0 }) {
            return nil
        }
        let laterMeasured = sorted.filter { $0.hop > candidate.hop && isMeasured($0) }
        if laterMeasured.contains(where: { ($0.lossPercent ?? 100) < breakLossThresholdPercent }) {
            return nil
        }
        return candidate.hop
    }

    private static func isBreakCandidate(_ hop: RouteHopRecord) -> Bool {
        guard isMeasured(hop) else { return false }
        return (hop.lossPercent ?? 0) >= breakLossThresholdPercent
    }

    private static func isMeasured(_ hop: RouteHopRecord) -> Bool {
        hop.completedProbes >= measuredProbeMinimum
    }

    private static func sagHopNumber(in hops: [RouteHopRecord], excluding breakHop: Int?) -> Int? {
        let sorted = hops.sorted { $0.hop < $1.hop }
        var best: (hop: Int, jump: Double)?
        var lastRespondingAverage: Double?

        for record in sorted {
            guard record.responseCount > 0, let average = record.averageRTTMs else { continue }
            if isMeasured(record), record.hop != breakHop, let baseline = lastRespondingAverage {
                let jump = average - baseline
                if jump >= sagMinimumJumpMs, average >= baseline * 2 {
                    if let current = best {
                        if jump > current.jump || (jump == current.jump && record.hop < current.hop) {
                            best = (record.hop, jump)
                        }
                    } else {
                        best = (record.hop, jump)
                    }
                }
            }
            lastRespondingAverage = average
        }
        return best?.hop
    }
}

/// Сводка трассировки для UI и движка проб.
public struct RouteTraceTable: Equatable, Sendable {
    public private(set) var hops: [RouteHopRecord]
    public private(set) var destinationEchoReceived: Bool
    public private(set) var destinationTTL: Int?
    public private(set) var resolvedDestinationAddress: String?
    public private(set) var roundCount: Int
    public static let maxHops = 30

    public init() {
        hops = [RouteHopRecord(hop: 1)]
        destinationEchoReceived = false
        destinationTTL = nil
        resolvedDestinationAddress = nil
        roundCount = 0
    }

    public mutating func reset() {
        self = RouteTraceTable()
    }

    public var activeHopCount: Int {
        hops.count
    }

    public mutating func noteResolvedDestination(_ address: String) {
        resolvedDestinationAddress = address
    }

    public mutating func noteDestinationEcho(at ttl: Int) {
        destinationEchoReceived = true
        if let current = destinationTTL {
            destinationTTL = min(current, ttl)
        } else {
            destinationTTL = ttl
        }
        if let limit = destinationTTL {
            hops.removeAll { $0.hop > limit }
        }
    }

    /// Сброс ответов на хопе после диагностики «TTL не применён».
    public mutating func clearHop(_ hop: Int) {
        ensureHop(hop)
        guard let index = hops.firstIndex(where: { $0.hop == hop }) else { return }
        hops[index] = RouteHopRecord(hop: hop)
    }

    /// Пробы, которые нужно отправить в начале круга.
    public mutating func beginRound(inFlight: Set<Int>) -> [Int] {
        if roundCount > 0, !destinationEchoReceived, hops.count < Self.maxHops {
            hops.append(RouteHopRecord(hop: hops.count + 1))
        }
        roundCount += 1
        let limit = destinationTTL ?? hops.count
        return hops.filter { $0.hop <= limit && !inFlight.contains($0.hop) }.map(\.hop)
    }

    public mutating func apply(hop: Int, result: RouteHopProbeResult) {
        ensureHop(hop)
        guard let index = hops.firstIndex(where: { $0.hop == hop }) else { return }
        switch result {
        case .response(let address, let rtt):
            if destinationTTL.map({ hop > $0 }) == true { return }
            hops[index].apply(.response(address: address, rttMs: rtt))
        case .timeout:
            if destinationTTL.map({ hop > $0 }) == true { return }
            hops[index].apply(.timeout)
        }
    }

    public func rowModels() -> [RouteHopRow] {
        RouteTraceMarking.rows(from: hops, destinationEchoReceived: destinationEchoReceived)
    }

    private mutating func ensureHop(_ hop: Int) {
        while hops.count < hop {
            hops.append(RouteHopRecord(hop: hops.count + 1))
        }
    }
}