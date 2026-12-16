import Foundation
import SwiftUI
import PingScopeCore

@MainActor
final class ChartState: ObservableObject {
    @Published private(set) var snapshot: ChartOverviewSnapshot = .empty
    @Published private(set) var windowStart: Date = Date()
    @Published private(set) var windowEnd: Date = Date()

    private var revision: UInt64 = 0
    private var updateTask: Task<Void, Never>?
    private let seriesCache = ChartDisplaySeriesCache()
    private var cacheKey: (startMs: Int64, endMs: Int64, buckets: Int)?

    func reset() {
        updateTask?.cancel()
        snapshot = .empty
        cacheKey = nil
    }

    func ingestBatch(_ batch: [Sample], interval: TimeInterval) {
        guard !batch.isEmpty else { return }
        for sample in batch {
            _ = seriesCache.ingest(sample, interval: interval)
        }
    }

    func scheduleUpdate(
        groups: [HostGroup],
        window: TimeWindow,
        interval: TimeInterval,
        windowStart: Date,
        windowEnd: Date,
        samplesByHost: [UUID: [Sample]],
        laneSamples: [Sample],
        plotWidth: CGFloat,
        immediate: Bool
    ) {
        self.windowStart = windowStart
        self.windowEnd = windowEnd
        updateTask?.cancel()
        updateTask = Task { [weak self] in
            let throttle = ChartDisplay.throttleInterval(for: window)
            if !immediate, throttle > 0 {
                try? await Task.sleep(nanoseconds: UInt64(throttle * 1_000_000_000))
            }
            guard let self, !Task.isCancelled else { return }
            let startMs = tickMilliseconds(windowStart)
            let endMs = tickMilliseconds(windowEnd)
            let hostIDs = hosts(in: groups)
            let downsample = ChartDisplay.downsamples(window: window)
            let buckets = ChartDisplay.bucketCount(plotWidthPoints: plotWidth)
            let key = (startMs, endMs, buckets)
            if downsample, cacheKey == nil || cacheKey?.startMs != startMs || cacheKey?.endMs != endMs || cacheKey?.buckets != buckets {
                self.seriesCache.configure(
                    hosts: hostIDs,
                    windowStartMs: startMs,
                    windowEndMs: endMs,
                    bucketCount: buckets,
                    rebuild: samplesByHost
                )
                self.cacheKey = key
            }

            let built: ChartOverviewSnapshot
            if downsample {
                var hosts: [UUID: ChartHostDisplayData] = [:]
                for id in hostIDs {
                    if let data = seriesCache.hostDisplay(hostID: id, interval: interval) {
                        hosts[id] = data
                    }
                }
                let laneSamplesCopy = laneSamples
                let groupsCopy = groups
                let lane = await Task.detached(priority: .userInitiated) {
                    ChartDisplay.laneSpansBucketed(
                        groups: groupsCopy,
                        samples: laneSamplesCopy,
                        interval: interval,
                        windowStartMs: startMs,
                        windowEndMs: endMs,
                        bucketCount: buckets
                    )
                }.value
                built = ChartOverviewSnapshot(laneSpans: lane, hosts: hosts, revision: 0)
            } else {
                let groupsCopy = groups
                let byHost = samplesByHost
                built = await Task.detached(priority: .userInitiated) {
                    ChartDisplay.compose(
                        groups: groupsCopy,
                        samplesByHost: byHost,
                        windowStartMs: startMs,
                        windowEndMs: endMs,
                        interval: interval,
                        window: window,
                        plotWidthPoints: plotWidth
                    )
                }.value
            }
            guard !Task.isCancelled else { return }
            revision &+= 1
            snapshot = ChartOverviewSnapshot(
                laneSpans: built.laneSpans,
                hosts: built.hosts,
                revision: revision
            )
        }
    }

    private func hosts(in groups: [HostGroup]) -> [UUID] {
        groups.flatMap { group in
            group.hosts.compactMap { host in
                guard host.enabled, normalizedAddress(host.address) != nil else { return nil }
                return host.id
            }
        }
    }
}