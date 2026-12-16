import Foundation

public struct ChartRTTBucketMark: Equatable, Identifiable, Sendable {
    public var id: String
    public var start: Date
    public var end: Date
    public var minMs: Double
    public var maxMs: Double
    public var avgMs: Double

    public init(id: String, start: Date, end: Date, minMs: Double, maxMs: Double, avgMs: Double) {
        self.id = id
        self.start = start
        self.end = end
        self.minMs = minMs
        self.maxMs = maxMs
        self.avgMs = avgMs
    }
}

public struct ChartHostDisplayData: Equatable, Sendable {
    public var lossSpans: [LossBand]
    public var rttBuckets: [ChartRTTBucketMark]
    public var rttAvgSeries: [LatencySeries]
    public var usesRawSeries: Bool
    public var rawLatencySeries: [LatencySeries]
    public var yDomain: ClosedRange<Double>
    public var yCaption: String

    public init(
        lossSpans: [LossBand],
        rttBuckets: [ChartRTTBucketMark],
        rttAvgSeries: [LatencySeries],
        usesRawSeries: Bool,
        rawLatencySeries: [LatencySeries],
        yDomain: ClosedRange<Double>,
        yCaption: String
    ) {
        self.lossSpans = lossSpans
        self.rttBuckets = rttBuckets
        self.rttAvgSeries = rttAvgSeries
        self.usesRawSeries = usesRawSeries
        self.rawLatencySeries = rawLatencySeries
        self.yDomain = yDomain
        self.yCaption = yCaption
    }

    public static let empty = ChartHostDisplayData(
        lossSpans: [],
        rttBuckets: [],
        rttAvgSeries: [],
        usesRawSeries: true,
        rawLatencySeries: [],
        yDomain: 0 ... 100,
        yCaption: "нет данных"
    )
}

public struct ChartOverviewSnapshot: Equatable, Sendable {
    public var laneSpans: [LaneSpan]
    public var hosts: [UUID: ChartHostDisplayData]
    public var revision: UInt64

    public init(laneSpans: [LaneSpan], hosts: [UUID: ChartHostDisplayData], revision: UInt64) {
        self.laneSpans = laneSpans
        self.hosts = hosts
        self.revision = revision
    }

    public static let empty = ChartOverviewSnapshot(laneSpans: [], hosts: [:], revision: 0)
}

/// Инкрементальный кэш бакетов на (хост, окно). На тик — `ingest`, без полного перескана.
public final class ChartDisplaySeriesCache: @unchecked Sendable {
    private var aggregators: [UUID: ChartBucketAggregator] = [:]
    private var windowStartMs: Int64 = 0
    private var windowEndMs: Int64 = 0
    private var bucketCount: Int = 0

    public init() {}

    public func configure(
        hosts: [UUID],
        windowStartMs: Int64,
        windowEndMs: Int64,
        bucketCount: Int,
        rebuild samplesByHost: [UUID: [Sample]]
    ) {
        self.windowStartMs = windowStartMs
        self.windowEndMs = windowEndMs
        self.bucketCount = bucketCount
        aggregators = [:]
        for host in hosts {
            var agg = ChartBucketAggregator(
                windowStartMs: windowStartMs,
                windowEndMs: windowEndMs,
                bucketCount: bucketCount
            )
            agg.rebuild(from: samplesByHost[host] ?? [])
            aggregators[host] = agg
        }
    }

    public func ingest(_ sample: Sample, interval: TimeInterval) -> ChartHostDisplayData? {
        guard var agg = aggregators[sample.hostID] else { return nil }
        agg.ingest(sample)
        aggregators[sample.hostID] = agg
        return ChartDisplay.hostDisplayFromAggregator(agg, interval: interval)
    }

    public func hostDisplay(hostID: UUID, interval: TimeInterval) -> ChartHostDisplayData? {
        guard let agg = aggregators[hostID] else { return nil }
        return ChartDisplay.hostDisplayFromAggregator(agg, interval: interval)
    }

    public func allHosts() -> [UUID: ChartBucketAggregator] { aggregators }
}

public enum ChartDisplay {
    public static let bucketMinimum = 600
    public static let bucketMaximum = 1000

    /// `5 мин` и `15 мин` — сырые точки; `1 ч` / `6 ч` — бакеты.
    public static func downsamples(window: TimeWindow) -> Bool {
        switch window {
        case .m5, .m15: return false
        case .h1, .h6: return true
        }
    }

    public static func throttleInterval(for window: TimeWindow) -> TimeInterval {
        switch window {
        case .h6: return 1.0
        case .h1: return 0.33
        default: return 0
        }
    }

    public static func bucketCount(plotWidthPoints: CGFloat?) -> Int {
        let width = max(Int(plotWidthPoints ?? 900), bucketMinimum)
        return min(bucketMaximum, max(bucketMinimum, width))
    }

    public static func compose(
        groups: [HostGroup],
        samplesByHost: [UUID: [Sample]],
        windowStartMs: Int64,
        windowEndMs: Int64,
        interval: TimeInterval,
        window: TimeWindow,
        plotWidthPoints: CGFloat?
    ) -> ChartOverviewSnapshot {
        let downsample = downsamples(window: window)
        let buckets = downsample ? bucketCount(plotWidthPoints: plotWidthPoints) : 0
        let flatSamples = samplesByHost.values.flatMap { $0 }
        let lane = downsample
            ? laneSpansBucketed(
                groups: groups,
                samples: flatSamples,
                interval: interval,
                windowStartMs: windowStartMs,
                windowEndMs: windowEndMs,
                bucketCount: buckets
            )
            : Analysis.laneSpans(groups: groups, samples: flatSamples, interval: interval)

        var hosts: [UUID: ChartHostDisplayData] = [:]
        for group in groups {
            for host in group.hosts where host.enabled && normalizedAddress(host.address) != nil {
                let samples = samplesByHost[host.id] ?? []
                hosts[host.id] = hostDisplay(
                    samples: samples,
                    interval: interval,
                    windowStartMs: windowStartMs,
                    windowEndMs: windowEndMs,
                    downsample: downsample,
                    bucketCount: buckets
                )
            }
        }
        return ChartOverviewSnapshot(laneSpans: lane, hosts: hosts, revision: 0)
    }
}

// MARK: - Bucketing

struct ChartBucketAggregate: Equatable, Sendable {
    var startMs: Int64
    var endMs: Int64
    var lossTicks: [Int64] = []
    var successRTTs: [Double] = []

    var hasLoss: Bool { !lossTicks.isEmpty }
    var hasSuccess: Bool { !successRTTs.isEmpty }

    mutating func ingest(_ sample: Sample) {
        if sample.status.countsAsLoss {
            lossTicks.append(sample.tickMs)
        } else if (sample.status == .success || sample.status == .refused), let rtt = sample.rttMs {
            successRTTs.append(rtt)
        }
    }
}

public struct ChartBucketAggregator: Sendable {
    public let windowStartMs: Int64
    public let windowEndMs: Int64
    public let bucketCount: Int
    public let bucketWidthMs: Int64
    private(set) var buckets: [ChartBucketAggregate]

    public init(windowStartMs: Int64, windowEndMs: Int64, bucketCount: Int) {
        let span = max(windowEndMs - windowStartMs, 1)
        let count = max(bucketCount, 1)
        let width = max(span / Int64(count), 1)
        self.windowStartMs = windowStartMs
        self.windowEndMs = windowEndMs
        self.bucketCount = count
        self.bucketWidthMs = width
        self.buckets = (0 ..< count).map { index in
            let start = windowStartMs + Int64(index) * width
            let end = index == count - 1 ? windowEndMs : start + width
            return ChartBucketAggregate(startMs: start, endMs: end)
        }
    }

    public mutating func reset() {
        for index in buckets.indices {
            buckets[index].lossTicks = []
            buckets[index].successRTTs = []
        }
    }

    public mutating func ingest(_ sample: Sample) {
        guard sample.tickMs >= windowStartMs, sample.tickMs < windowEndMs else { return }
        let rawIndex = (sample.tickMs - windowStartMs) / bucketWidthMs
        let index = min(max(Int(rawIndex), 0), bucketCount - 1)
        buckets[index].ingest(sample)
    }

    public mutating func rebuild(from samples: [Sample]) {
        reset()
        for sample in samples {
            ingest(sample)
        }
    }

    public func lossBands(interval: TimeInterval) -> [LossBand] {
        let half = Int64((interval / 2) * 1000)
        let gap = maxGapMs(interval)
        var spans: [LossBand] = []
        var inRun = false
        var runStart: Int64 = 0
        var runEnd: Int64 = 0
        func close() {
            guard inRun else { return }
            spans.append(
                LossBand(
                    id: "\(runStart)-\(runEnd)",
                    start: date(fromMilliseconds: runStart - half),
                    end: date(fromMilliseconds: runEnd + half)
                )
            )
            inRun = false
        }
        for bucket in buckets where bucket.hasLoss {
            let tick = bucket.lossTicks.min() ?? bucket.startMs
            if inRun, tick - runEnd <= gap {
                runEnd = bucket.lossTicks.max() ?? tick
            } else {
                close()
                inRun = true
                runStart = bucket.lossTicks.min() ?? tick
                runEnd = bucket.lossTicks.max() ?? tick
            }
        }
        close()
        return spans
    }

    public func rttBucketMarks() -> [ChartRTTBucketMark] {
        buckets.compactMap { bucket in
            guard bucket.hasSuccess else { return nil }
            let minV = bucket.successRTTs.min() ?? 0
            let maxV = bucket.successRTTs.max() ?? 0
            let avg = bucket.successRTTs.reduce(0, +) / Double(bucket.successRTTs.count)
            return ChartRTTBucketMark(
                id: "\(bucket.startMs)-\(bucket.endMs)",
                start: date(fromMilliseconds: bucket.startMs),
                end: date(fromMilliseconds: bucket.endMs),
                minMs: minV,
                maxMs: maxV,
                avgMs: avg
            )
        }
    }

    public func rttAvgSeries(interval: TimeInterval) -> [LatencySeries] {
        let gap = maxGapMs(interval)
        var series: [LatencySeries] = []
        var current: [LatencyPoint] = []
        var previousEndMs: Int64?
        func close() {
            if !current.isEmpty {
                series.append(LatencySeries(id: series.count, points: current))
                current = []
            }
        }
        for mark in rttBucketMarks() {
            let centerMs = tickMilliseconds(mark.start) + (tickMilliseconds(mark.end) - tickMilliseconds(mark.start)) / 2
            if let previousEndMs, centerMs - previousEndMs > gap {
                close()
            }
            current.append(
                LatencyPoint(id: mark.id, time: date(fromMilliseconds: centerMs), rttMs: mark.avgMs)
            )
            previousEndMs = centerMs
        }
        close()
        return series
    }
}

extension ChartDisplay {
    static func hostDisplayFromAggregator(_ aggregator: ChartBucketAggregator, interval: TimeInterval) -> ChartHostDisplayData {
        let bands = aggregator.lossBands(interval: interval)
        let bucketMarks = aggregator.rttBucketMarks()
        let avgSeries = aggregator.rttAvgSeries(interval: interval)
        let values = bucketMarks.map(\.avgMs)
        return ChartHostDisplayData(
            lossSpans: bands,
            rttBuckets: bucketMarks,
            rttAvgSeries: avgSeries,
            usesRawSeries: false,
            rawLatencySeries: [],
            yDomain: Analysis.yDomain(for: values),
            yCaption: caption(for: bucketMarks, bands: bands, values: values)
        )
    }

    static func hostDisplay(
        samples: [Sample],
        interval: TimeInterval,
        windowStartMs: Int64,
        windowEndMs: Int64,
        downsample: Bool,
        bucketCount: Int
    ) -> ChartHostDisplayData {
        if downsample {
            var aggregator = ChartBucketAggregator(
                windowStartMs: windowStartMs,
                windowEndMs: windowEndMs,
                bucketCount: bucketCount
            )
            aggregator.rebuild(from: samples)
            return hostDisplayFromAggregator(aggregator, interval: interval)
        }
        let rawSeries = Analysis.latencySeries(for: samples, interval: interval)
        let bands = Analysis.lossBands(for: samples, interval: interval)
        let values = rawSeries.flatMap { $0.points.map(\.rttMs) }
        return ChartHostDisplayData(
            lossSpans: bands,
            rttBuckets: [],
            rttAvgSeries: [],
            usesRawSeries: true,
            rawLatencySeries: rawSeries,
            yDomain: Analysis.yDomain(for: values),
            yCaption: caption(for: [], bands: bands, values: values)
        )
    }

    private static func caption(
        for bucketMarks: [ChartRTTBucketMark],
        bands: [LossBand],
        values: [Double]
    ) -> String {
        if values.isEmpty {
            return bands.isEmpty ? "нет данных" : "нет ответа"
        }
        return Analysis.yLabel(for: values)
    }

    public static func laneSpansBucketed(
        groups: [HostGroup],
        samples: [Sample],
        interval: TimeInterval,
        windowStartMs: Int64,
        windowEndMs: Int64,
        bucketCount: Int
    ) -> [LaneSpan] {
        var aggregator = ChartBucketAggregator(
            windowStartMs: windowStartMs,
            windowEndMs: windowEndMs,
            bucketCount: bucketCount
        )
        aggregator.rebuild(from: samples)
        let gap = maxGapMs(interval)
        let half = Int64((interval / 2) * 1000)
        var spans: [LaneSpan] = []
        var bucketSamples: [Int64: [Sample]] = [:]
        let width = aggregator.bucketWidthMs
        for sample in samples where sample.tickMs >= windowStartMs && sample.tickMs < windowEndMs {
            let rawIndex = (sample.tickMs - windowStartMs) / width
            let index = min(max(Int(rawIndex), 0), bucketCount - 1)
            let startMs = aggregator.buckets[index].startMs
            bucketSamples[startMs, default: []].append(sample)
        }

        for group in groups {
            let eligible = group.hosts.filter { $0.enabled && normalizedAddress($0.address) != nil }
            guard !eligible.isEmpty else { continue }
            var currentKind: LaneKind?
            var runStartMs: Int64 = 0
            var runEndMs: Int64 = 0

            func close() {
                guard let kind = currentKind else { return }
                spans.append(
                    LaneSpan(
                        id: "\(group.id.uuidString)-\(runStartMs)-\(kind.rawValue)",
                        groupID: group.id,
                        start: date(fromMilliseconds: runStartMs - half),
                        end: date(fromMilliseconds: runEndMs + half),
                        kind: kind
                    )
                )
                currentKind = nil
            }

            for bucket in aggregator.buckets {
                let tickSamples = bucketSamples[bucket.startMs] ?? []
                let ticks = makeTicks(tickSamples)
                guard let lastTick = ticks.last else {
                    close()
                    continue
                }
                let count = groupLaneCount(group: group, eligible: eligible, tick: lastTick)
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
                let anchor = bucket.startMs
                if currentKind == kind, anchor - runEndMs <= gap {
                    runEndMs = bucket.endMs
                } else {
                    close()
                    currentKind = kind
                    runStartMs = bucket.startMs
                    runEndMs = bucket.endMs
                }
            }
            close()
        }
        return spans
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

    private static func groupLaneCount(
        group: HostGroup,
        eligible: [ProbeHost],
        tick: Tick
    ) -> (answered: Int, failed: Int, total: Int) {
        let total = eligible.count
        var answered = 0
        var failed = 0
        for host in eligible {
            guard let sample = tick.samples[host.id] else { continue }
            answered += 1
            if sample.status.countsAsLoss { failed += 1 }
        }
        return (answered, failed, total)
    }
}

private func maxGapMs(_ interval: TimeInterval) -> Int64 {
    Int64((interval * 1.5 + 0.05) * 1000)
}