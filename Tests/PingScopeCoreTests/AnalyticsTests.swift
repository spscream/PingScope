import XCTest
import PingScopeCore

final class AnalyticsTests: XCTestCase {
    func testFreshConfigSkipsEmptyCorpPlaceholders() {
        let config = AppConfig.fresh()
        XCTAssertEqual(config.groups.map(\.segment), [.corp, .russia, .outside])
        XCTAssertEqual(config.intervalSeconds, 1)
        XCTAssertEqual(config.timeoutSeconds, 2)
        XCTAssertEqual(config.thresholdMs, 300)
        XCTAssertTrue(config.groups[0].hosts.allSatisfy { $0.address.isEmpty && $0.probe == .tcp(port: 443) })
        XCTAssertEqual(config.groups[1].hosts.map(\.address), ["ya.ru", "vk.com", "sberbank.ru"])
        XCTAssertEqual(config.groups[2].hosts.map(\.address), ["1.1.1.1", "8.8.8.8", "github.com"])
        XCTAssertEqual(
            ProbePlan.targets(in: config.groups).map(\.address),
            ["ya.ru", "vk.com", "sberbank.ru", "1.1.1.1", "8.8.8.8", "github.com"]
        )
    }

    func testAddressValidation() {
        XCTAssertEqual(normalizedAddress(" ya.ru "), "ya.ru")
        XCTAssertEqual(normalizedAddress("1.1.1.1"), "1.1.1.1")
        XCTAssertEqual(normalizedAddress("2001:4860:4860::8888"), "2001:4860:4860::8888")
        XCTAssertEqual(normalizedAddress("vpn-gw.corp.local"), "vpn-gw.corp.local")
        XCTAssertNil(normalizedAddress(""))
        XCTAssertNil(normalizedAddress("-n"))
        XCTAssertNil(normalizedAddress("host name"))
        XCTAssertNil(normalizedAddress("ya.ru;rm"))
        XCTAssertNil(normalizedAddress("a..b"))
    }

    func testParsePingTime() {
        XCTAssertEqual(
            parsePingMilliseconds("64 bytes from 1.1.1.1: icmp_seq=0 ttl=57 time=11.234 ms"),
            11.234
        )
        XCTAssertNil(parsePingMilliseconds("Request timeout for icmp_seq 0"))
    }

    func testStatsIgnoreRefusedAndKeepLastRTT() {
        let host = UUID()
        let samples = [
            sample(host, 0, .timeout, nil),
            sample(host, 1, .refused, 18),
            sample(host, 2, .success, 42),
        ]
        let stats = Analysis.hostStats(samples)
        XCTAssertEqual(stats.sent, 3)
        XCTAssertEqual(stats.lost, 1)
        XCTAssertEqual(stats.lastRTTMs, 42)
        XCTAssertEqual(stats.lossPercent ?? -1, 100.0 / 3.0, accuracy: 0.001)
    }

    func testLossBandsAndSeriesSplitAroundGaps() {
        let host = UUID()
        let samples = [
            sample(host, 0, .success, 10),
            sample(host, 1, .success, 12),
            sample(host, 2, .success, 11),
            sample(host, 3, .timeout, nil),
            sample(host, 4, .timeout, nil),
            sample(host, 8, .success, 15),
            sample(host, 9, .success, 16),
        ]
        let bands = Analysis.lossBands(for: samples, interval: 1)
        XCTAssertEqual(bands.count, 1)
        XCTAssertEqual(bands[0].start, date(fromMilliseconds: 3_000 - 500))
        XCTAssertEqual(bands[0].end, date(fromMilliseconds: 4_000 + 500))
        let series = Analysis.latencySeries(for: samples, interval: 1)
        XCTAssertEqual(series.map { $0.points.map(\.rttMs) }, [[10, 12, 11], [15, 16]])
    }

    func testLaneAllPartialAndDown() {
        let world = World.make()
        var samples: [Sample] = []
        samples += world.tick(0, failing: Set(world.corpIDs))
        samples += world.tick(1, failing: [world.corpIDs[0]])
        samples += world.tick(2, failing: [])
        samples += world.tick(4, failing: Set(world.corpIDs))
        samples += world.tick(5, failing: Set(world.corpIDs))
        let spans = Analysis.laneSpans(groups: world.groups, samples: samples, interval: 1)
            .filter { $0.groupID == world.corp.id }
        XCTAssertEqual(spans.map(\.kind), [.down, .partial, .down])
    }

    func testIncidentsMergeSplitAndUseWorstTick() {
        let world = World.make()
        var samples: [Sample] = []
        samples += world.tick(0, failing: Set(world.corpIDs))
        samples += world.tick(1, failing: Set(world.corpIDs + [world.russiaIDs[0], world.outsideIDs[2]]))
        samples += world.tick(2, failing: Set(world.corpIDs))
        samples += world.tick(10, failing: [world.outsideIDs[2]])
        let events = Analysis.events(groups: world.groups, samples: samples, interval: 1, thresholdMs: 300)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(
            events[0].message,
            "Корп 3/3 · РФ 1/3 · Вне РФ 1/3 (2 с) — похоже на общий обрыв канала"
        )
        XCTAssertEqual(events[0].tone, .general)
        XCTAssertEqual(events[1].message, "github.com: одиночная потеря")
        XCTAssertEqual(events[1].kind, .singleLoss)
    }

    func testCleanTickSplitsALossRun() {
        let world = World.make()
        var samples: [Sample] = []
        samples += world.tick(0, failing: Set(world.corpIDs))
        samples += world.tick(1, failing: [])
        samples += world.tick(2, failing: Set(world.corpIDs))
        let events = Analysis.events(groups: world.groups, samples: samples, interval: 1, thresholdMs: 300)
        XCTAssertEqual(events.count, 2)
        XCTAssertTrue(events.allSatisfy { $0.message.contains("проблема только в корп-сегменте / VPN") })
    }

    func testRepeatedSingleHost() {
        let world = World.make()
        var samples: [Sample] = []
        samples += world.tick(0, failing: [world.outsideIDs[2]])
        samples += world.tick(1, failing: [world.outsideIDs[2]])
        let events = Analysis.events(groups: world.groups, samples: samples, interval: 1, thresholdMs: 300)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(
            events[0].message,
            "Корп 0/3 · РФ 0/3 · Вне РФ 1/3 (1 с) — повторяющиеся потери только у github.com"
        )
    }

    func testSegmentClassification() {
        let world = World.make()
        var corpSamples: [Sample] = []
        for second in 0...5 {
            corpSamples += world.tick(second, failing: Set(world.corpIDs))
        }
        let corpOnly = Analysis.events(
            groups: world.groups,
            samples: corpSamples,
            interval: 1,
            thresholdMs: 300
        )
        XCTAssertEqual(
            corpOnly[0].message,
            "Корп 3/3 · РФ 0/3 · Вне РФ 0/3 (5 с) — проблема только в корп-сегменте / VPN"
        )

        let russia = Analysis.events(
            groups: world.groups,
            samples: world.tick(0, failing: Set(world.russiaIDs)),
            interval: 1,
            thresholdMs: 300
        )
        XCTAssertTrue(russia[0].message.contains("маршрутизацию или фильтрацию сегмента РФ"))

        let outside = Analysis.events(
            groups: world.groups,
            samples: world.tick(0, failing: Set(world.outsideIDs)),
            interval: 1,
            thresholdMs: 300
        )
        XCTAssertTrue(outside[0].message.contains("маршрутизацию или фильтрацию вне РФ"))

        let mixed = Analysis.classification(of: [
            GroupCount(groupID: world.corp.id, name: "Корп", shortName: "Корп", segment: .corp, failed: 3, total: 3, failingHostNames: []),
            GroupCount(groupID: world.russia.id, name: "РФ", shortName: "РФ", segment: .russia, failed: 0, total: 3, failingHostNames: []),
            GroupCount(groupID: world.outside.id, name: "Вне", shortName: "Вне", segment: .outside, failed: 1, total: 3, failingHostNames: []),
        ])
        XCTAssertEqual(mixed.text, "сбой затронул несколько сегментов")

        let sparse = Analysis.classification(of: [
            GroupCount(groupID: UUID(), name: "Корп", shortName: "Корп", segment: .corp, failed: 1, total: 10, failingHostNames: []),
            GroupCount(groupID: UUID(), name: "РФ", shortName: "РФ", segment: .russia, failed: 1, total: 10, failingHostNames: []),
            GroupCount(groupID: UUID(), name: "Вне", shortName: "Вне", segment: .outside, failed: 1, total: 10, failingHostNames: []),
        ])
        XCTAssertEqual(sparse.text, "потери есть во всех сегментах")
        XCTAssertEqual(sparse.tone, .mixed)
    }

    func testCustomGroupHint() {
        let first = UUID()
        let second = UUID()
        let group = HostGroup(
            id: UUID(),
            name: "Офис",
            shortName: "Офис",
            segment: .custom,
            hosts: [
                ProbeHost(id: first, name: "gw", address: "10.1.1.1", colorHex: "#888888", probe: .icmp, enabled: true),
                ProbeHost(id: second, name: "nas", address: "10.1.1.2", colorHex: "#888888", probe: .icmp, enabled: true),
            ]
        )
        let events = Analysis.events(
            groups: [group],
            samples: [
                sample(first, 0, .timeout, nil),
                sample(second, 0, .timeout, nil),
            ],
            interval: 1,
            thresholdMs: 300
        )
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].message, "Офис 2/2 — проблема только в группе «Офис»")
    }

    func testGroupSpikeUsesBaselineAndSkipsLoss() {
        let world = World.make()
        var samples: [Sample] = []
        for second in 0..<30 {
            samples += world.tick(second, rtt: 100)
        }
        for second in 30..<40 {
            var values: [UUID: Double] = [:]
            for id in world.russiaIDs { values[id] = 400 }
            samples += world.tick(second, rtt: 100, overrides: values)
        }
        let events = Analysis.events(groups: world.groups, samples: samples, interval: 1, thresholdMs: 300)
        let spikes = events.filter { $0.kind == .spike }
        XCTAssertEqual(spikes.count, 1)
        XCTAssertEqual(spikes[0].message, "РФ: рост задержки ×4.0, без потерь")
        XCTAssertEqual(spikes[0].tone, .spike)

        var duringLoss: [Sample] = []
        for second in 0..<10 {
            duringLoss += world.tick(second, rtt: 100)
        }
        for second in 10..<15 {
            duringLoss += world.tick(second, failing: [world.russiaIDs[0]], rtt: 900)
        }
        let lossEvents = Analysis.events(groups: world.groups, samples: duringLoss, interval: 1, thresholdMs: 300)
        XCTAssertFalse(lossEvents.contains { $0.message.hasPrefix("РФ: рост задержки") })
        XCTAssertTrue(lossEvents.contains { $0.kind == .spike && $0.message.contains("vk.com") })
        XCTAssertTrue(lossEvents.contains { $0.kind == .loss || $0.kind == .singleLoss })
    }

    func testNearestTickAndFormatting() {
        let samples = [
            sample(UUID(), 0, .success, 1),
            sample(UUID(), 2, .success, 1),
        ]
        let nearest = Analysis.nearestTickMs(
            samples: samples,
            to: date(fromMilliseconds: 1_400),
            tolerance: 1
        )
        XCTAssertEqual(nearest, 2_000)
        XCTAssertNil(
            Analysis.nearestTickMs(samples: samples, to: date(fromMilliseconds: 10_000), tolerance: 1)
        )
        let zone = TimeZone(secondsFromGMT: 0)!
        XCTAssertEqual(formatClock(date(fromMilliseconds: 3_661_000), timeZone: zone), "01:01:01")
        XCTAssertEqual(formatDuration(45), "45 с")
        XCTAssertEqual(formatDuration(125), "2 мин 5 с")
        XCTAssertEqual(formatDuration(3_720), "1 ч 2 мин")
        XCTAssertEqual(formatMultiplier(1.6), "×1.6")
        XCTAssertEqual(formatLoss(9), "9.0%")
        XCTAssertEqual(formatSeconds(0.5), "0.5 с")
        XCTAssertEqual(formatSeconds(1), "1 с")
    }

    func testCSVEscapingAndExport() {
        XCTAssertEqual(csvField("=1+1"), "'=1+1")
        XCTAssertEqual(csvField("a,b"), "\"a,b\"")
        XCTAssertEqual(csvField("say \"hi\""), "\"say \"\"hi\"\"\"")
        let world = World.make()
        let rows = world.tick(0, failing: [world.corpIDs[0]])
        let csv = CSVExport.samples(groups: world.groups, rows: rows, timeZone: TimeZone(secondsFromGMT: 0)!)
        XCTAssertTrue(csv.hasPrefix("\u{FEFF}timestamp,"))
        XCTAssertTrue(csv.contains("timeout"))
        XCTAssertTrue(csv.contains("gitlab.corp"))
        let events = Analysis.events(groups: world.groups, samples: rows, interval: 1, thresholdMs: 300)
        let incidents = CSVExport.incidents(events, timeZone: TimeZone(secondsFromGMT: 0)!)
        XCTAssertTrue(incidents.contains("singleLoss"))
        XCTAssertTrue(incidents.contains("одиночная потеря"))
    }

    func testConfigEditingRoundTripAndSanitize() throws {
        var config = AppConfig.fresh()
        let ya = config.groups[1].hosts[0]
        let github = config.groups[2].hosts[2]
        config.moveHost(ya.id, toGroup: config.groups[2].id, before: github.id)
        XCTAssertEqual(config.groups[2].hosts.map(\.address), ["1.1.1.1", "8.8.8.8", "ya.ru", "github.com"])
        config.moveHost(ya.id, toGroup: config.groups[2].id, before: ya.id)
        XCTAssertEqual(config.groups[2].hosts.map(\.address), ["1.1.1.1", "8.8.8.8", "ya.ru", "github.com"])
        config.moveHosts(in: config.groups[2].id, from: IndexSet(integer: 0), to: 4)
        XCTAssertEqual(config.groups[2].hosts.map(\.address), ["8.8.8.8", "ya.ru", "github.com", "1.1.1.1"])
        let corpID = config.groups[0].id
        config.moveGroup(corpID, direction: 1)
        XCTAssertEqual(config.groups[0].segment, .russia)
        config.deleteHost(ya.id)
        XCTAssertFalse(config.groups.flatMap(\.hosts).contains { $0.id == ya.id })

        config.groups[0].hosts[0].probe = .tcp(port: 0)
        config.groups[0].hosts[0].colorHex = "blue"
        config.thresholdMs = -10
        let clean = config.sanitized()
        XCTAssertEqual(clean.groups[0].hosts[0].probe, .tcp(port: 443))
        XCTAssertEqual(clean.groups[0].hosts[0].colorHex, "#888888")
        XCTAssertEqual(clean.thresholdMs, 1)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ConfigStore(directory: directory)
        var saved = AppConfig.fresh()
        saved.groups[1].hosts[0].probe = .tcp(port: 8443)
        try store.save(saved)
        let loaded = try store.load()
        XCTAssertEqual(loaded.groups[1].hosts[0].probe, .tcp(port: 8443))
        XCTAssertEqual(loaded.groups[1].hosts.map(\.address), ["ya.ru", "vk.com", "sberbank.ru"])
        try FileManager.default.removeItem(at: directory)
    }
}

final class StoreTests: XCTestCase {
    func testAppendLoadSkipsCorruptLinesAndPrunesOldHours() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let store = SampleStore(directory: directory, retention: 30 * 60)
        let early = Date(timeIntervalSince1970: 1_700_000_000)
        let later = early.addingTimeInterval(2 * 60 * 60)
        let host = UUID()
        let first = Sample(id: UUID(), hostID: host, tickMs: tickMilliseconds(early), rttMs: 12, status: .success)
        let second = Sample(id: UUID(), hostID: host, tickMs: tickMilliseconds(later), rttMs: nil, status: .timeout, note: "таймаут")
        try await store.append([first])
        try await store.append([second])

        let key = SampleFiles.hourKey(ms: first.tickMs)
        let file = directory.appendingPathComponent("\(key).jsonl")
        let handle = try FileHandle(forWritingTo: file)
        _ = handle.seekToEndOfFile()
        handle.write(Data("this is not json\n".utf8))
        handle.closeFile()

        let loaded = try await store.load(from: early.addingTimeInterval(-60), to: later.addingTimeInterval(60))
        XCTAssertEqual(loaded.map(\.id), [first.id, second.id])
        XCTAssertEqual(loaded[1].note, "таймаут")

        let now = later.addingTimeInterval(40 * 60)
        try await store.prune(now: now)
        let after = try await store.load(from: early.addingTimeInterval(-60), to: now)
        XCTAssertEqual(after.map(\.id), [second.id])
        try FileManager.default.removeItem(at: directory)
    }
}

final class DemoTests: XCTestCase {
    func testDemoTellsTheFourStories() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let demo = DemoData.make(now: now)
        let events = Analysis.events(
            groups: demo.config.groups,
            samples: demo.samples,
            interval: 1,
            thresholdMs: 300
        )
        XCTAssertTrue(events.contains {
            $0.message == "Корп 3/3 · РФ 0/3 · Вне РФ 0/3 (45 с) — проблема только в корп-сегменте / VPN"
        })
        XCTAssertTrue(events.contains {
            $0.message == "РФ: рост задержки ×1.6, без потерь"
        })
        XCTAssertTrue(events.contains {
            $0.message == "Корп 3/3 · РФ 1/3 · Вне РФ 1/3 (18 с) — похоже на общий обрыв канала"
        })
        XCTAssertTrue(events.contains {
            $0.message == "github.com: одиночная потеря"
        })
    }
}

final class MissingTickTests: XCTestCase {
    func testHoleBetweenSuccessesIsNotLoss() {
        let world = World.make()
        let samples = world.tick(0) + world.tick(2)
        let events = Analysis.events(groups: world.groups, samples: samples, interval: 1, thresholdMs: 300)
        XCTAssertTrue(events.isEmpty)
        XCTAssertTrue(Analysis.laneSpans(groups: world.groups, samples: samples, interval: 1).isEmpty)
        for host in world.groups.flatMap(\.hosts) {
            let own = samples.filter { $0.hostID == host.id }
            let stats = Analysis.hostStats(own)
            XCTAssertEqual(stats.sent, 2)
            XCTAssertEqual(stats.lost, 0)
            XCTAssertEqual(stats.lossPercent, 0)
            XCTAssertTrue(Analysis.lossBands(for: own, interval: 1).isEmpty)
        }
    }

    func testMissingTickSplitsLossRunsInsteadOfPaintingTheHole() {
        let world = World.make()
        let samples = world.tick(0, failing: Set(world.corpIDs)) + world.tick(2, failing: Set(world.corpIDs))
        let events = Analysis.events(groups: world.groups, samples: samples, interval: 1, thresholdMs: 300)
        XCTAssertEqual(events.count, 2)
        XCTAssertTrue(events.allSatisfy { $0.message.contains("проблема только в корп-сегменте / VPN") })
        XCTAssertFalse(events.contains { $0.message.contains("2 с") })
    }

    func testUnmeasuredHostIsNeitherLossNorProofTheOthersFailed() {
        let world = World.make()
        let sber = world.russiaIDs[2]
        let ya = world.russiaIDs[0]
        var samples = world.tick(0) + world.tick(2)
        samples.append(Sample(id: UUID(), hostID: sber, tickMs: 4_000, rttMs: nil, status: .timeout))

        let sberStats = Analysis.hostStats(samples.filter { $0.hostID == sber })
        XCTAssertEqual(sberStats.sent, 3)
        XCTAssertEqual(sberStats.lost, 1)
        XCTAssertEqual(sberStats.lossPercent ?? -1, 100.0 / 3.0, accuracy: 0.01)

        let yaStats = Analysis.hostStats(samples.filter { $0.hostID == ya })
        XCTAssertEqual(yaStats.sent, 2)
        XCTAssertEqual(yaStats.lost, 0)
        XCTAssertEqual(yaStats.lossPercent, 0)
        XCTAssertTrue(Analysis.lossBands(for: samples.filter { $0.hostID == ya }, interval: 1).isEmpty)

        let hole = date(fromMilliseconds: 1_000)
        let sberBands = Analysis.lossBands(for: samples.filter { $0.hostID == sber }, interval: 1)
        XCTAssertEqual(sberBands.count, 1)
        XCTAssertFalse(sberBands.contains { $0.start <= hole && hole <= $0.end })

        let losses = Analysis.events(groups: world.groups, samples: samples, interval: 1, thresholdMs: 300)
            .filter { $0.kind != .spike }
        XCTAssertEqual(losses.map(\.message), ["sberbank.ru: одиночная потеря"])

        let lanes = Analysis.laneSpans(groups: world.groups, samples: samples, interval: 1)
        XCTAssertFalse(lanes.contains { $0.kind == .down })
        XCTAssertEqual(lanes.filter { $0.groupID == world.russia.id }.map(\.kind), [.partial])
        XCTAssertTrue(lanes.filter { $0.groupID == world.outside.id }.isEmpty)
        XCTAssertTrue(lanes.filter { $0.groupID == world.corp.id }.isEmpty)
    }
}

final class ICMPTests: XCTestCase {
    func testInternetChecksumMatchesRFC1071Vector() {
        let bytes: [UInt8] = [0x00, 0x01, 0xF2, 0x03, 0xF4, 0xF5, 0xF6, 0xF7]
        XCTAssertEqual(internetChecksum(bytes), 0x220D)
    }

    func testInternetChecksumPadsTheOddByte() {
        XCTAssertEqual(internetChecksum([0x00, 0x01, 0x02]), 0xFDFE)
        XCTAssertEqual(internetChecksum([]), 0xFFFF)
    }

    func testIPv4EchoChecksumMakesThePacketSumToZero() {
        var packet = [UInt8](repeating: 0, count: 16)
        packet[0] = 8
        packet[4] = 0xAB
        packet[5] = 0xCD
        packet[6] = 0x00
        packet[7] = 0x01
        packet[8] = 0x50
        packet[9] = 0x53
        let sum = internetChecksum(packet)
        packet[2] = UInt8(sum >> 8)
        packet[3] = UInt8(truncatingIfNeeded: sum)
        XCTAssertEqual(internetChecksum(packet), 0)
        XCTAssertEqual(packet[4], 0xAB)
        XCTAssertEqual(packet[6], 0x00)
    }

    func testEchoReplyRequiresIdentifierAndSequence() {
        let packet = echo(type: 0, identifier: 0x1234, sequence: 0x0007)
        XCTAssertEqual(
            classifyICMPEcho(packet, ipv6: false, identifier: 0x1234, sequence: 0x0007),
            .reply
        )
        XCTAssertEqual(
            classifyICMPEcho(packet, ipv6: false, identifier: 0x1234, sequence: 0x0008),
            .ignore
        )
        XCTAssertEqual(
            classifyICMPEcho(packet, ipv6: false, identifier: 0x0001, sequence: 0x0007),
            .ignore
        )
    }

    func testReplyBehindIPv4HeaderStillMatches() {
        var packet = [UInt8](repeating: 0, count: 20 + 8)
        packet[0] = 0x45
        let echo = echo(type: 0, identifier: 0x00AA, sequence: 0x0003)
        packet.replaceSubrange(20..<28, with: echo.prefix(8))
        XCTAssertEqual(
            classifyICMPEcho(packet, ipv6: false, identifier: 0x00AA, sequence: 0x0003),
            .reply
        )
    }

    func testV4UnreachableMatchesEmbeddedEchoAfterInnerIPHeader() {
        var packet = [UInt8](repeating: 0, count: 8 + 24 + 8)
        packet[0] = 3
        packet[8] = 0x46
        let echo = echo(type: 8, identifier: 0xBEEF, sequence: 0x0002)
        packet.replaceSubrange(32..<40, with: echo.prefix(8))
        XCTAssertEqual(
            classifyICMPEcho(packet, ipv6: false, identifier: 0xBEEF, sequence: 0x0002),
            .unreachable
        )
        XCTAssertEqual(
            classifyICMPEcho(packet, ipv6: false, identifier: 0xBEEF, sequence: 0x0001),
            .ignore
        )
    }

    func testTraceTimeExceededMatchesEmbeddedEcho() {
        var packet = [UInt8](repeating: 0, count: 8 + 24 + 8)
        packet[0] = 11
        packet[8] = 0x46
        let embedded = echo(type: 8, identifier: 0xABCD, sequence: 0x0005)
        packet.replaceSubrange(32..<40, with: embedded.prefix(8))
        XCTAssertEqual(
            classifyICMPTrace(packet, ipv6: false, identifier: 0xABCD, sequence: 0x0005),
            .timeExceeded
        )
    }

    /// Darwin `recvfrom` на SOCK_DGRAM IPPROTO_ICMP для IPv4 отдаёт буфер с внешним IP-заголовком.
    func testTraceTimeExceededDarwinOuterIPv4Header() {
        let outerIPLen = 20
        let icmpOff = outerIPLen
        var packet = [UInt8](repeating: 0, count: outerIPLen + 8 + 20 + 8)
        packet[0] = 0x45
        packet[9] = 1
        packet[icmpOff] = 11
        packet[icmpOff + 8] = 0x45
        let embedded = echo(type: 8, identifier: 0xABCD, sequence: 0x0005)
        let echoOff = icmpOff + 8 + 20
        packet.replaceSubrange(echoOff..<(echoOff + 8), with: embedded.prefix(8))
        XCTAssertEqual(
            ipv4EmbeddedEchoOffset(in: packet, count: packet.count, icmpOffset: icmpOff),
            echoOff
        )
        XCTAssertEqual(
            classifyICMPTrace(packet, ipv6: false, identifier: 0xABCD, sequence: 0x0005),
            .timeExceeded
        )
    }

    func testTTLNotAppliedGuard() {
        XCTAssertTrue(
            RouteTraceMarking.shouldFlagTTLNotApplied(
                hop: 1,
                responderAddress: "5.255.255.242",
                rttMs: 245,
                destinationAddress: "5.255.255.242"
            )
        )
        XCTAssertFalse(
            RouteTraceMarking.shouldFlagTTLNotApplied(
                hop: 1,
                responderAddress: "192.168.1.1",
                rttMs: 2,
                destinationAddress: "192.168.1.1"
            )
        )
        XCTAssertFalse(
            RouteTraceMarking.shouldFlagTTLNotApplied(
                hop: 2,
                responderAddress: "5.255.255.242",
                rttMs: 245,
                destinationAddress: "5.255.255.242"
            )
        )
    }

    func testTraceUnreachableIsHopResponseNotIgnore() {
        var packet = [UInt8](repeating: 0, count: 8 + 24 + 8)
        packet[0] = 3
        packet[8] = 0x46
        let embedded = echo(type: 8, identifier: 0xBEEF, sequence: 0x0002)
        packet.replaceSubrange(32..<40, with: embedded.prefix(8))
        XCTAssertEqual(
            classifyICMPTrace(packet, ipv6: false, identifier: 0xBEEF, sequence: 0x0002),
            .unreachableHop
        )
    }

    func testV6UnreachableMatchesEmbeddedEchoAfter40ByteHeader() {
        var packet = [UInt8](repeating: 0, count: 8 + 40 + 8)
        packet[0] = 1
        let embedded = echo(type: 128, identifier: 0x1111, sequence: 0x2222)
        packet.replaceSubrange(48..<56, with: embedded.prefix(8))
        XCTAssertEqual(
            classifyICMPEcho(packet, ipv6: true, identifier: 0x1111, sequence: 0x2222),
            .unreachable
        )
        let reply = echo(type: 129, identifier: 0x1111, sequence: 0x2222)
        XCTAssertEqual(
            classifyICMPEcho(reply, ipv6: true, identifier: 0x1111, sequence: 0x2222),
            .reply
        )
        XCTAssertEqual(
            classifyICMPEcho(reply, ipv6: true, identifier: 0x1111, sequence: 0x0001),
            .ignore
        )
    }

    private func echo(type: UInt8, identifier: UInt16, sequence: UInt16) -> [UInt8] {
        var packet = [UInt8](repeating: 0, count: 8)
        packet[0] = type
        packet[4] = UInt8(identifier >> 8)
        packet[5] = UInt8(truncatingIfNeeded: identifier)
        packet[6] = UInt8(sequence >> 8)
        packet[7] = UInt8(truncatingIfNeeded: sequence)
        return packet
    }
}

final class IndependenceTests: XCTestCase {
    func testBusyHostDoesNotHoldTheOthers() {
        let config = AppConfig.fresh()
        let cloudflare = ProbePlan.targets(in: config.groups).first { $0.address == "1.1.1.1" }
        let yandex = ProbePlan.targets(in: config.groups).first { $0.address == "ya.ru" }
        let due = ProbePlan.due(in: config.groups, busy: [cloudflare!.id])
        XCTAssertFalse(due.contains { $0.id == cloudflare!.id })
        XCTAssertTrue(due.contains { $0.id == yandex!.id })
        XCTAssertEqual(due.count, ProbePlan.targets(in: config.groups).count - 1)
    }

    func testNumericAddressSkipsDNS() {
        XCTAssertEqual(numericAddressFamily("1.1.1.1"), .v4)
        XCTAssertEqual(numericAddressFamily("8.8.8.8"), .v4)
        XCTAssertEqual(numericAddressFamily("[2001:4860:4860::8888]"), .v6)
        XCTAssertEqual(numericAddressFamily("::1"), .v6)
        XCTAssertNil(numericAddressFamily("ya.ru"))
        XCTAssertNil(numericAddressFamily("gitlab.corp"))
        XCTAssertNil(numericAddressFamily("1.2.3"))
        XCTAssertNil(numericAddressFamily("01.2.3.4"))
    }

    func testLiveSampleBeatsStoredDuplicate() {
        let host = UUID()
        let live = sample(host, 2, .success, 10)
        let stored = [
            sample(host, 1, .success, 5),
            Sample(id: UUID(), hostID: host, tickMs: 2_000, rttMs: 99, status: .timeout),
        ]
        let merged = mergingSamples([live], with: stored)
        XCTAssertEqual(merged.map(\.tickMs), [1_000, 2_000])
        XCTAssertEqual(merged[1].status, .success)
        XCTAssertEqual(merged[1].rttMs, 10)
    }

    func testDNSQueryRoundTripPrefersTheAnswer() throws {
        let query = try XCTUnwrap(DNSMessage.encodeQuery(id: 0xABCD, name: "ya.ru", type: DNSMessage.typeA))
        XCTAssertEqual(query.prefix(12), [0xAB, 0xCD, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        var response = query
        response[2] = 0x81
        response[3] = 0x80
        response[6] = 0x00
        response[7] = 0x01
        response.append(contentsOf: [
            0xC0, 0x0C,
            0x00, 0x01,
            0x00, 0x01,
            0x00, 0x00, 0x00, 60,
            0x00, 0x04,
            77, 88, 44, 55,
        ])
        let answer = try XCTUnwrap(DNSMessage.decode(response, expectedID: 0xABCD))
        XCTAssertEqual(answer.rcode, 0)
        XCTAssertEqual(answer.ipv4, ["77.88.44.55"])
        XCTAssertTrue(answer.ipv6.isEmpty)
        XCTAssertNil(DNSMessage.decode(response, expectedID: 0x0001))
    }
}

private func sample(_ host: UUID, _ second: Int, _ status: SampleStatus, _ rtt: Double?) -> Sample {
    Sample(
        id: UUID(),
        hostID: host,
        tickMs: Int64(second) * 1000,
        rttMs: rtt,
        status: status
    )
}

private struct World {
    var corp: HostGroup
    var russia: HostGroup
    var outside: HostGroup
    var groups: [HostGroup] { [corp, russia, outside] }
    var corpIDs: [UUID] { corp.hosts.map(\.id) }
    var russiaIDs: [UUID] { russia.hosts.map(\.id) }
    var outsideIDs: [UUID] { outside.hosts.map(\.id) }

    static func make() -> World {
        func hosts(_ names: [String], start: Int) -> [ProbeHost] {
            names.enumerated().map { offset, name in
                ProbeHost(
                    id: UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", start + offset))!,
                    name: name,
                    address: name == "vpn" ? "10.0.0.1" : name,
                    colorHex: "#888888",
                    probe: .icmp,
                    enabled: true
                )
            }
        }
        return World(
            corp: HostGroup(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000101")!,
                name: "Корп (через VPN)",
                shortName: "Корп",
                segment: .corp,
                hosts: hosts(["gitlab.corp", "sentry.corp", "vpn"], start: 1)
            ),
            russia: HostGroup(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000102")!,
                name: "РФ",
                shortName: "РФ",
                segment: .russia,
                hosts: hosts(["ya.ru", "vk.com", "sberbank.ru"], start: 4)
            ),
            outside: HostGroup(
                id: UUID(uuidString: "00000000-0000-4000-8000-000000000103")!,
                name: "Вне РФ",
                shortName: "Вне РФ",
                segment: .outside,
                hosts: hosts(["1.1.1.1", "8.8.8.8", "github.com"], start: 7)
            )
        )
    }

    func tick(_ second: Int, failing: Set<UUID> = [], rtt: Double = 20, overrides: [UUID: Double] = [:]) -> [Sample] {
        groups.flatMap(\.hosts).map { host in
            let failed = failing.contains(host.id)
            return Sample(
                id: UUID(),
                hostID: host.id,
                tickMs: Int64(second) * 1000,
                rttMs: failed ? nil : (overrides[host.id] ?? rtt),
                status: failed ? .timeout : .success
            )
        }
    }
}
