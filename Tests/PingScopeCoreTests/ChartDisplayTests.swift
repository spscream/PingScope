import XCTest
@testable import PingScopeCore

final class ChartDisplayTests: XCTestCase {
    func testBucketKeepsMinMaxAvg() {
        let start: Int64 = 0
        let end: Int64 = 10_000
        var agg = ChartBucketAggregator(windowStartMs: start, windowEndMs: end, bucketCount: 10)
        for ms in stride(from: Int64(0), to: Int64(10_000), by: 1000) {
            agg.ingest(Sample(id: UUID(), hostID: UUID(), tickMs: ms, rttMs: 10, status: .success))
            agg.ingest(Sample(id: UUID(), hostID: UUID(), tickMs: ms + 100, rttMs: 50, status: .success))
            agg.ingest(Sample(id: UUID(), hostID: UUID(), tickMs: ms + 200, rttMs: 30, status: .success))
        }
        let marks = agg.rttBucketMarks()
        XCTAssertFalse(marks.isEmpty)
        for mark in marks {
            XCTAssertLessThanOrEqual(mark.minMs, mark.avgMs)
            XCTAssertGreaterThanOrEqual(mark.maxMs, mark.avgMs)
        }
        XCTAssertEqual(marks.map(\.avgMs).min(), 30)
        XCTAssertEqual(marks.map(\.maxMs).max(), 50)
    }

    func testGapSplitsAvgSeries() {
        let start: Int64 = 0
        let end: Int64 = 100_000
        var agg = ChartBucketAggregator(windowStartMs: start, windowEndMs: end, bucketCount: 20)
        agg.ingest(Sample(id: UUID(), hostID: UUID(), tickMs: 1_000, rttMs: 20, status: .success))
        agg.ingest(Sample(id: UUID(), hostID: UUID(), tickMs: 80_000, rttMs: 40, status: .success))
        let series = agg.rttAvgSeries(interval: 1)
        XCTAssertEqual(series.count, 2)
    }

    func testLossRunsMergeWithinBucket() {
        let start: Int64 = 0
        let end: Int64 = 60_000
        var agg = ChartBucketAggregator(windowStartMs: start, windowEndMs: end, bucketCount: 60)
        for ms in stride(from: Int64(1_000), through: Int64(5_000), by: 1000) {
            agg.ingest(Sample(id: UUID(), hostID: UUID(), tickMs: ms, rttMs: nil, status: .timeout))
        }
        let bands = agg.lossBands(interval: 1)
        XCTAssertEqual(bands.count, 1)
    }

    func testRawWindowSkipsDownsample() {
        XCTAssertFalse(ChartDisplay.downsamples(window: .m5))
        XCTAssertFalse(ChartDisplay.downsamples(window: .m15))
        XCTAssertTrue(ChartDisplay.downsamples(window: .h1))
    }

    func testComposeSixHourTenHostsBenchmark() {
        let hostCount = 10
        let hosts = (0 ..< hostCount).map { _ in UUID() }
        let ticks = 6 * 60 * 60
        var byHost: [UUID: [Sample]] = [:]
        let started = Date()
        for host in hosts {
            var samples: [Sample] = []
            samples.reserveCapacity(ticks)
            for second in 0 ..< ticks {
                let status: SampleStatus = second % 97 == 0 ? .timeout : .success
                let rtt = status == .success ? Double(15 + (second % 40)) : nil
                samples.append(
                    Sample(id: UUID(), hostID: host, tickMs: Int64(second) * 1000, rttMs: rtt, status: status)
                )
            }
            byHost[host] = samples
        }
        let windowStartMs: Int64 = 0
        let windowEndMs = Int64(ticks) * 1000
        let probeHosts = hosts.map {
            ProbeHost(id: $0, name: "h", address: "1.1.1.1", colorHex: "#ffffff", probe: .icmp, enabled: true)
        }
        let group = HostGroup(id: UUID(), name: "g", shortName: "g", segment: .outside, hosts: probeHosts)
        let snap = ChartDisplay.compose(
            groups: [group],
            samplesByHost: byHost,
            windowStartMs: windowStartMs,
            windowEndMs: windowEndMs,
            interval: 1,
            window: .h6,
            plotWidthPoints: 900
        )
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(snap.hosts.count, hostCount)
        for data in snap.hosts.values {
            XCTAssertLessThanOrEqual(data.rttBuckets.count, ChartDisplay.bucketMaximum)
        }
        XCTAssertLessThan(elapsed, 3.0, "compose should stay fast for 6h×10 hosts, took \(elapsed)s")
        for host in hosts {
            XCTAssertLessThanOrEqual(byHost[host]?.count ?? 0, ticks)
        }
        _ = snap
    }
}