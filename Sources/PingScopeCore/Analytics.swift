import Foundation

public enum LogTone: String, Equatable, Hashable, Sendable {
    case corp
    case general
    case segment
    case spike
    case single
    case mixed
}

public struct LogEvent: Equatable, Identifiable, Sendable {
    public enum Kind: String, Equatable, Hashable, Sendable {
        case loss
        case singleLoss
        case spike
    }

    public var id: String
    public var kind: Kind
    public var start: Date
    public var end: Date
    public var tone: LogTone
    public var message: String

    public init(id: String, kind: Kind, start: Date, end: Date, tone: LogTone, message: String) {
        self.id = id
        self.kind = kind
        self.start = start
        self.end = end
        self.tone = tone
        self.message = message
    }

    public func timePrefix(timeZone: TimeZone) -> String {
        let startText = formatClock(start, timeZone: timeZone)
        let endText = formatClock(end, timeZone: timeZone)
        if startText == endText { return startText }
        return "\(startText)–\(endText)"
    }

    public func line(timeZone: TimeZone) -> String {
        "\(timePrefix(timeZone: timeZone))  \(message)"
    }
}

public struct GroupCount: Equatable, Identifiable, Sendable {
    public var groupID: UUID
    public var name: String
    public var shortName: String
    public var segment: Segment
    public var failed: Int
    public var total: Int
    /// Сколько адресов группы реально получили пробу на этом такте.
    /// Ноль значит «дырка»: такт пропущен, это не успех и не потеря.
    public var answered: Int
    public var failingHostNames: [String]

    public var id: UUID { groupID }

    public init(
        groupID: UUID,
        name: String,
        shortName: String,
        segment: Segment,
        failed: Int,
        total: Int,
        failingHostNames: [String],
        answered: Int? = nil
    ) {
        self.groupID = groupID
        self.name = name
        self.shortName = shortName
        self.segment = segment
        self.failed = failed
        self.total = total
        self.failingHostNames = failingHostNames
        self.answered = answered ?? total
    }
}

public struct HostStats: Equatable, Sendable {
    public var lastRTTMs: Double?
    public var lossPercent: Double?
    public var sent: Int
    public var lost: Int
    public var lastStatus: SampleStatus?

    public init(lastRTTMs: Double?, lossPercent: Double?, sent: Int, lost: Int, lastStatus: SampleStatus?) {
        self.lastRTTMs = lastRTTMs
        self.lossPercent = lossPercent
        self.sent = sent
        self.lost = lost
        self.lastStatus = lastStatus
    }
}

public struct LossBand: Equatable, Identifiable, Sendable {
    public var id: String
    public var start: Date
    public var end: Date

    public init(id: String, start: Date, end: Date) {
        self.id = id
        self.start = start
        self.end = end
    }
}

public struct LatencyPoint: Equatable, Identifiable, Sendable {
    public var id: String
    public var time: Date
    public var rttMs: Double

    public init(id: String, time: Date, rttMs: Double) {
        self.id = id
        self.time = time
        self.rttMs = rttMs
    }
}

public struct LatencySeries: Equatable, Identifiable, Sendable {
    public var id: Int
    public var points: [LatencyPoint]

    public init(id: Int, points: [LatencyPoint]) {
        self.id = id
        self.points = points
    }
}

public enum LaneKind: String, Equatable, Sendable {
    case partial
    case down
}

public struct LaneSpan: Equatable, Identifiable, Sendable {
    public var id: String
    public var groupID: UUID
    public var start: Date
    public var end: Date
    public var kind: LaneKind

    public init(id: String, groupID: UUID, start: Date, end: Date, kind: LaneKind) {
        self.id = id
        self.groupID = groupID
        self.start = start
        self.end = end
        self.kind = kind
    }
}

public struct HoverSummary: Equatable, Sendable {
    public var tick: Date
    public var counts: [GroupCount]

    public init(tick: Date, counts: [GroupCount]) {
        self.tick = tick
        self.counts = counts
    }
}

public enum Analysis {
    /// Окно, по которому считается «обычная» задержка перед всплеском.
    public static let baselineLookback: TimeInterval = 10 * 60

    public static func events(
        groups: [HostGroup],
        samples: [Sample],
        interval: TimeInterval,
        thresholdMs: Double
    ) -> [LogEvent] {
        let ticks = makeTicks(samples)
        let losses = lossEvents(groups: groups, ticks: ticks, interval: interval)
        let spikes = spikeEvents(groups: groups, ticks: ticks, interval: interval, thresholdMs: thresholdMs)
        return (losses + spikes).sorted { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            return kindRank(lhs.kind) < kindRank(rhs.kind)
        }
    }

    /// Доли и подсказка по одному снимку такта. Пустые группы (без адресов) не учитываются.
    public static func classification(of counts: [GroupCount]) -> (text: String, tone: LogTone) {
        let configured = counts.filter { $0.total > 0 }
        let measured = configured.filter { $0.answered > 0 }
        let unmeasured = configured.filter { $0.answered == 0 }
        let failing = measured.filter { $0.failed > 0 }
        let segments = Set(failing.map(\.segment))
        let allSegments = Set(measured.map(\.segment))
        if failing.isEmpty {
            return ("потерь нет", .single)
        }
        if !unmeasured.isEmpty {
            return ("есть потери, но часть сегментов в этот момент не опрашивалась", .mixed)
        }
        if segments.count == 1, let only = segments.first {
            switch only {
            case .corp:
                return ("проблема только в корп-сегменте / VPN", .corp)
            case .russia:
                return ("похоже на маршрутизацию или фильтрацию сегмента РФ", .segment)
            case .outside:
                return ("похоже на маршрутизацию или фильтрацию вне РФ", .segment)
            case .custom:
                return ("проблема только в группе «\(failing[0].name)»", .segment)
            }
        }
        let failedHosts = failing.reduce(0) { $0 + $1.failed }
        let totalHosts = measured.reduce(0) { $0 + $1.answered }
        let ratio = Double(failedHosts) / Double(max(totalHosts, 1))
        let everySegment = allSegments.count > 1 && segments == allSegments
        if everySegment && ratio >= 0.34 {
            return ("похоже на общий обрыв канала", .general)
        }
        if everySegment {
            return ("потери есть во всех сегментах", .mixed)
        }
        return ("сбой затронул несколько сегментов", .mixed)
    }

    public static func groupCounts(groups: [HostGroup], tickSamples: [UUID: Sample]) -> [GroupCount] {
        groups.map { group in
            let hosts = eligibleHosts(in: group)
            let answered = hosts.filter { tickSamples[$0.id] != nil }
            let failing = answered.filter { host in
                tickSamples[host.id]?.status.countsAsLoss == true
            }
            return GroupCount(
                groupID: group.id,
                name: group.name,
                shortName: group.logName,
                segment: group.segment,
                failed: failing.count,
                total: hosts.count,
                failingHostNames: failing.map(\.displayName),
                answered: answered.count
            )
        }
    }

    public static func counts(groups: [HostGroup], samples: [Sample], tickMs: Int64) -> [GroupCount] {
        var bucket: [UUID: Sample] = [:]
        for sample in samples where sample.tickMs == tickMs {
            bucket[sample.hostID] = sample
        }
        return groupCounts(groups: groups, tickSamples: bucket)
    }

    public static func nearestTickMs(samples: [Sample], to date: Date, tolerance: TimeInterval) -> Int64? {
        let ticks = Array(Set(samples.map(\.tickMs))).sorted()
        guard let first = ticks.first else { return nil }
        let target = tickMilliseconds(date)
        var low = 0
        var high = ticks.count - 1
        while low < high {
            let mid = (low + high) / 2
            if ticks[mid] < target {
                low = mid + 1
            } else {
                high = mid
            }
        }
        var best = ticks[low]
        if low > 0 {
            let previous = ticks[low - 1]
            if abs(previous - target) <= abs(best - target) {
                best = previous
            }
        }
        if ticks.count == 1 {
            best = first
        }
        if abs(best - target) <= Int64((tolerance * 1000).rounded()) {
            return best
        }
        return nil
    }

    public static func hostStats(_ samples: [Sample]) -> HostStats {
        let ordered = samples.sorted { $0.tickMs < $1.tickMs }
        let sent = ordered.count
        let lost = ordered.filter(\.status.countsAsLoss).count
        let lastRTT = ordered.last { $0.rttMs != nil }?.rttMs
        let percent: Double? = sent == 0 ? nil : (Double(lost) / Double(sent)) * 100
        return HostStats(
            lastRTTMs: lastRTT,
            lossPercent: percent,
            sent: sent,
            lost: lost,
            lastStatus: ordered.last?.status
        )
    }

    public static func lossBands(for samples: [Sample], interval: TimeInterval) -> [LossBand] {
        let losses = Array(Set(samples.filter { $0.status.countsAsLoss }.map(\.tickMs))).sorted()
        guard let first = losses.first else { return [] }
        let gap = maxGapMs(interval)
        let half = Int64((interval / 2) * 1000)
        var bands: [LossBand] = []
        var runStart = first
        var runEnd = first
        func close() {
            bands.append(
                LossBand(
                    id: "\(runStart)-\(runEnd)",
                    start: date(fromMilliseconds: runStart - half),
                    end: date(fromMilliseconds: runEnd + half)
                )
            )
        }
        for ms in losses.dropFirst() {
            if ms - runEnd > gap {
                close()
                runStart = ms
            }
            runEnd = ms
        }
        close()
        return bands
    }

    public static func latencySeries(for samples: [Sample], interval: TimeInterval) -> [LatencySeries] {
        let points = samples
            .filter { ($0.status == .success || $0.status == .refused) && $0.rttMs != nil }
            .sorted { $0.tickMs < $1.tickMs }
        var deduped: [Sample] = []
        for sample in points {
            if let last = deduped.last, last.tickMs == sample.tickMs {
                deduped[deduped.count - 1] = sample
            } else {
                deduped.append(sample)
            }
        }
        let gap = maxGapMs(interval)
        var series: [LatencySeries] = []
        var current: [LatencyPoint] = []
        var previous: Int64?
        func close() {
            if !current.isEmpty {
                series.append(LatencySeries(id: series.count, points: current))
                current = []
            }
        }
        for sample in deduped {
            if let previous, sample.tickMs - previous > gap {
                close()
            }
            current.append(
                LatencyPoint(
                    id: "\(sample.tickMs)",
                    time: sample.tick,
                    rttMs: sample.rttMs ?? 0
                )
            )
            previous = sample.tickMs
        }
        close()
        return series
    }

    public static func laneSpans(groups: [HostGroup], samples: [Sample], interval: TimeInterval) -> [LaneSpan] {
        let ticks = makeTicks(samples)
        let gap = maxGapMs(interval)
        let half = Int64((interval / 2) * 1000)
        var spans: [LaneSpan] = []
        for group in groups {
            var currentKind: LaneKind?
            var runStart: Int64 = 0
            var runEnd: Int64 = 0
            func close() {
                guard let kind = currentKind else { return }
                spans.append(
                    LaneSpan(
                        id: "\(group.id.uuidString)-\(runStart)-\(kind.rawValue)",
                        groupID: group.id,
                        start: date(fromMilliseconds: runStart - half),
                        end: date(fromMilliseconds: runEnd + half),
                        kind: kind
                    )
                )
                currentKind = nil
            }
            for tick in ticks {
                let count = groupCounts(groups: [group], tickSamples: tick.samples)[0]
                let kind: LaneKind?
                if count.answered == 0 || count.failed == 0 {
                    kind = nil
                } else if count.answered == count.total && count.failed == count.total {
                    kind = .down
                } else {
                    kind = .partial
                }
                guard let kind else {
                    close()
                    continue
                }
                if currentKind == kind, tick.ms - runEnd <= gap {
                    runEnd = tick.ms
                } else {
                    close()
                    currentKind = kind
                    runStart = tick.ms
                    runEnd = tick.ms
                }
            }
            close()
        }
        return spans
    }

    public static func yDomain(for values: [Double]) -> ClosedRange<Double> {
        guard let lower = values.min(), let upper = values.max() else { return 0...100 }
        if lower == upper {
            let pad = max(5, abs(lower) * 0.25)
            return (lower - pad)...(upper + pad)
        }
        let pad = (upper - lower) * 0.12
        return max(0, lower - pad)...(upper + pad)
    }

    public static func yLabel(for values: [Double]) -> String {
        guard let lower = values.min(), let upper = values.max() else { return "нет данных" }
        return "\(Int(lower.rounded()))–\(Int(upper.rounded())) мс"
    }

    public static func axisDates(from start: Date, to end: Date, count: Int = 5) -> [Date] {
        guard count >= 2, end > start else { return [start] }
        let step = end.timeIntervalSince(start) / Double(count - 1)
        return (0..<count).map { start.addingTimeInterval(step * Double($0)) }
    }

    private struct Tick {
        var ms: Int64
        var samples: [UUID: Sample]
    }

    private static func makeTicks(_ samples: [Sample]) -> [Tick] {
        var map: [Int64: [UUID: Sample]] = [:]
        for sample in samples {
            map[sample.tickMs, default: [:]][sample.hostID] = sample
        }
        return map.keys.sorted().map { Tick(ms: $0, samples: map[$0] ?? [:]) }
    }

    private static func eligibleHosts(in group: HostGroup) -> [ProbeHost] {
        group.hosts.filter { $0.enabled && normalizedAddress($0.address) != nil }
    }

    private static func maxGapMs(_ interval: TimeInterval) -> Int64 {
        Int64((interval * 1.5 + 0.05) * 1000)
    }

    private static func kindRank(_ kind: LogEvent.Kind) -> Int {
        switch kind {
        case .loss: return 0
        case .singleLoss: return 1
        case .spike: return 2
        }
    }

    private static func failureCount(_ tick: Tick, groups: [HostGroup]) -> Int {
        groups.reduce(0) { partial, group in
            partial + eligibleHosts(in: group).filter { tick.samples[$0.id]?.status.countsAsLoss == true }.count
        }
    }

    private static func peakTick(in run: [Tick], groups: [HostGroup]) -> Tick {
        var best = run[0]
        var bestCount = failureCount(best, groups: groups)
        for tick in run.dropFirst() {
            let count = failureCount(tick, groups: groups)
            if count > bestCount {
                best = tick
                bestCount = count
            }
        }
        return best
    }

    private static func isLoss(_ tick: Tick, groups: [HostGroup]) -> Bool {
        failureCount(tick, groups: groups) > 0
    }

    private static func lossEvents(groups: [HostGroup], ticks: [Tick], interval: TimeInterval) -> [LogEvent] {
        let gap = maxGapMs(interval)
        var runs: [[Tick]] = []
        var current: [Tick] = []
        for tick in ticks {
            if !isLoss(tick, groups: groups) {
                if !current.isEmpty {
                    runs.append(current)
                    current = []
                }
                continue
            }
            if let last = current.last, tick.ms - last.ms > gap {
                runs.append(current)
                current = [tick]
            } else {
                current.append(tick)
            }
        }
        if !current.isEmpty {
            runs.append(current)
        }

        return runs.map { run in
            let peak = peakTick(in: run, groups: groups)
            let counts = groupCounts(groups: groups, tickSamples: peak.samples).filter { $0.total > 0 }
            let start = date(fromMilliseconds: run[0].ms)
            let end = date(fromMilliseconds: run[run.count - 1].ms)
            let duration = end.timeIntervalSince(start)
            var names: [String] = []
            for count in counts {
                for name in count.failingHostNames where !names.contains(name) {
                    names.append(name)
                }
            }
            let totalFailed = counts.reduce(0) { $0 + $1.failed }
            let built = lossMessage(counts: counts, duration: duration, failingNames: names, totalFailed: totalFailed)
            let id = "\(built.kind.rawValue)|\(run[0].ms)|\(run[run.count - 1].ms)|\(built.message)"
            return LogEvent(id: id, kind: built.kind, start: start, end: end, tone: built.tone, message: built.message)
        }
    }

    private static func lossMessage(
        counts: [GroupCount],
        duration: TimeInterval,
        failingNames: [String],
        totalFailed: Int
    ) -> (message: String, tone: LogTone, kind: LogEvent.Kind) {
        if duration == 0, totalFailed == 1, let name = failingNames.first {
            return ("\(name): одиночная потеря", .single, .singleLoss)
        }
        let head = counts
            .filter { $0.answered > 0 }
            .map { "\($0.shortName) \($0.failed)/\($0.answered)" }
            .joined(separator: " · ")
        let hint: String
        let tone: LogTone
        if totalFailed == 1, let name = failingNames.first {
            hint = "повторяющиеся потери только у \(name)"
            tone = .single
        } else {
            let classified = classification(of: counts)
            hint = classified.text
            tone = classified.tone
        }
        if duration > 0 {
            return ("\(head) (\(formatDuration(duration))) — \(hint)", tone, .loss)
        }
        return ("\(head) — \(hint)", tone, .loss)
    }

    private static func spikeEvents(
        groups: [HostGroup],
        ticks: [Tick],
        interval: TimeInterval,
        thresholdMs: Double
    ) -> [LogEvent] {
        var events: [LogEvent] = []
        for group in groups {
            let hosts = eligibleHosts(in: group)
            guard !hosts.isEmpty else { continue }
            var covered: [(start: Int64, end: Int64)] = []
            let runs = collectRuns(ticks: ticks, interval: interval) { tick in
                isGroupSpike(tick, hosts: hosts, thresholdMs: thresholdMs)
            }
            for run in runs {
                guard let mid = groupRunMedian(run, hosts: hosts), mid > thresholdMs else { continue }
                let baseline = baselineMedian(ticks: ticks, hosts: hosts, before: run[0].ms, thresholdMs: thresholdMs)
                let message = spikeMessage(
                    name: group.logName,
                    median: mid,
                    baseline: baseline,
                    thresholdMs: thresholdMs,
                    lossless: true
                )
                let startMs = run[0].ms
                let endMs = run[run.count - 1].ms
                events.append(
                    LogEvent(
                        id: "spike|\(group.id.uuidString)|\(startMs)|\(endMs)",
                        kind: .spike,
                        start: date(fromMilliseconds: startMs),
                        end: date(fromMilliseconds: endMs),
                        tone: .spike,
                        message: message
                    )
                )
                covered.append((startMs, endMs))
            }
            for host in hosts {
                let hostRuns = collectRuns(ticks: ticks, interval: interval) { tick in
                    isHostSpike(tick, hostID: host.id, thresholdMs: thresholdMs)
                }
                for run in hostRuns {
                    let startMs = run[0].ms
                    let endMs = run[run.count - 1].ms
                    let overlapsGroup = covered.contains { $0.start <= endMs && startMs <= $0.end }
                    if overlapsGroup { continue }
                    let values = run.compactMap { $0.samples[host.id]?.rttMs }
                    guard let mid = median(values), mid > thresholdMs else { continue }
                    let baseline = baselineMedian(ticks: ticks, hosts: [host], before: startMs, thresholdMs: thresholdMs)
                    let lossless = !run.contains { tick in
                        hosts.contains { other in tick.samples[other.id]?.status.countsAsLoss == true }
                    }
                    let message = spikeMessage(
                        name: host.displayName,
                        median: mid,
                        baseline: baseline,
                        thresholdMs: thresholdMs,
                        lossless: lossless
                    )
                    events.append(
                        LogEvent(
                            id: "spike|\(host.id.uuidString)|\(startMs)|\(endMs)",
                            kind: .spike,
                            start: date(fromMilliseconds: startMs),
                            end: date(fromMilliseconds: endMs),
                            tone: .spike,
                            message: message
                        )
                    )
                }
            }
        }
        return events
    }

    private static func isGroupSpike(_ tick: Tick, hosts: [ProbeHost], thresholdMs: Double) -> Bool {
        var values: [Double] = []
        for host in hosts {
            guard let sample = tick.samples[host.id] else { continue }
            if sample.status.countsAsLoss { return false }
            if let rtt = sample.rttMs {
                values.append(rtt)
            }
        }
        guard let mid = median(values) else { return false }
        return mid > thresholdMs
    }

    private static func isHostSpike(_ tick: Tick, hostID: UUID, thresholdMs: Double) -> Bool {
        guard let sample = tick.samples[hostID], !sample.status.countsAsLoss, let rtt = sample.rttMs else {
            return false
        }
        return rtt > thresholdMs
    }

    private static func groupRunMedian(_ run: [Tick], hosts: [ProbeHost]) -> Double? {
        var tickMedians: [Double] = []
        for tick in run {
            let values = hosts.compactMap { host -> Double? in
                guard let sample = tick.samples[host.id], !sample.status.countsAsLoss else { return nil }
                return sample.rttMs
            }
            if let mid = median(values) {
                tickMedians.append(mid)
            }
        }
        return median(tickMedians)
    }

    private static func baselineMedian(
        ticks: [Tick],
        hosts: [ProbeHost],
        before ms: Int64,
        thresholdMs: Double
    ) -> Double? {
        let start = ms - Int64(baselineLookback * 1000)
        var healthy: [Double] = []
        var any: [Double] = []
        for tick in ticks where tick.ms >= start && tick.ms < ms {
            for host in hosts {
                guard let sample = tick.samples[host.id], !sample.status.countsAsLoss, let rtt = sample.rttMs else { continue }
                any.append(rtt)
                if rtt <= thresholdMs {
                    healthy.append(rtt)
                }
            }
        }
        if healthy.count >= 5 {
            return median(healthy)
        }
        return median(any)
    }

    private static func spikeMessage(
        name: String,
        median value: Double,
        baseline: Double?,
        thresholdMs: Double,
        lossless: Bool
    ) -> String {
        let suffix = lossless ? ", без потерь" : ""
        if let baseline, baseline > 1 {
            let multiplier = value / baseline
            if multiplier >= 1.05 {
                return "\(name): рост задержки \(formatMultiplier(multiplier))\(suffix)"
            }
        }
        return "\(name): задержка выше порога \(Int(thresholdMs.rounded())) мс\(suffix)"
    }

    private static func collectRuns(ticks: [Tick], interval: TimeInterval, isMember: (Tick) -> Bool) -> [[Tick]] {
        let gap = maxGapMs(interval)
        var runs: [[Tick]] = []
        var current: [Tick] = []
        func close() {
            if !current.isEmpty {
                runs.append(current)
                current = []
            }
        }
        for tick in ticks {
            if isMember(tick) {
                if let last = current.last, tick.ms - last.ms > gap {
                    close()
                }
                current.append(tick)
            } else {
                close()
            }
        }
        close()
        return runs
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count.isMultiple(of: 2) {
            return (sorted[middle - 1] + sorted[middle]) / 2
        }
        return sorted[middle]
    }
}
