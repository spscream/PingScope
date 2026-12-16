import XCTest
import PingScopeCore

final class RouteTraceTests: XCTestCase {
    func testSilentHopBetweenRespondersIsNotBreak() {
        var hop1 = RouteHopRecord(hop: 1)
        hop1.apply(.response(address: "10.0.0.1", rttMs: 5))
        hop1.apply(.response(address: "10.0.0.1", rttMs: 5))
        hop1.apply(.response(address: "10.0.0.1", rttMs: 5))
        var hop2 = RouteHopRecord(hop: 2)
        for _ in 0..<10 { hop2.apply(.timeout) }
        var hop3 = RouteHopRecord(hop: 3)
        hop3.apply(.response(address: "10.0.0.3", rttMs: 8))
        hop3.apply(.response(address: "10.0.0.3", rttMs: 8))
        hop3.apply(.response(address: "10.0.0.3", rttMs: 8))
        let hops = [hop1, hop2, hop3]
        let rows = RouteTraceMarking.rows(from: hops, destinationEchoReceived: false)
        XCTAssertEqual(rows.first { $0.record.hop == 2 }?.highlight, .silent)
        XCTAssertNil(rows.first { $0.record.hop == 2 && $0.highlight == .pathBreak })
    }

    func testBreakOnFirstMeasuredHopWithHighLoss() {
        var hop1 = RouteHopRecord(hop: 1)
        hop1.apply(.timeout)
        hop1.apply(.timeout)
        hop1.apply(.timeout)
        var hop2 = RouteHopRecord(hop: 2)
        hop2.apply(.timeout)
        hop2.apply(.timeout)
        hop2.apply(.timeout)
        let rows = RouteTraceMarking.rows(from: [hop1, hop2], destinationEchoReceived: false)
        XCTAssertEqual(rows.first { $0.record.hop == 1 }?.highlight, .pathBreak)
    }

    func testBreakRequiresThreeProbes() {
        var hop = RouteHopRecord(hop: 1)
        hop.apply(.timeout)
        hop.apply(.timeout)
        let rows = RouteTraceMarking.rows(from: [hop], destinationEchoReceived: false)
        XCTAssertNil(rows.first?.highlight)
    }

    func testFurtherHopResponseClearsBreakBeforeItIsMeasured() {
        var hop1 = RouteHopRecord(hop: 1)
        hop1.apply(.timeout)
        hop1.apply(.timeout)
        hop1.apply(.timeout)
        var hop2 = RouteHopRecord(hop: 2)
        hop2.apply(.response(address: "10.0.0.2", rttMs: 11))
        let rows = RouteTraceMarking.rows(from: [hop1, hop2], destinationEchoReceived: false)
        XCTAssertEqual(rows.first { $0.record.hop == 1 }?.highlight, .silent)
    }

    func testSagPicksLargestQualifiedJump() {
        var hop1 = RouteHopRecord(hop: 1)
        hop1.apply(.response(address: "10.0.0.1", rttMs: 10))
        hop1.apply(.response(address: "10.0.0.1", rttMs: 10))
        hop1.apply(.response(address: "10.0.0.1", rttMs: 10))
        var hop2 = RouteHopRecord(hop: 2)
        hop2.apply(.response(address: "10.0.0.2", rttMs: 80))
        hop2.apply(.response(address: "10.0.0.2", rttMs: 80))
        hop2.apply(.response(address: "10.0.0.2", rttMs: 80))
        var hop3 = RouteHopRecord(hop: 3)
        hop3.apply(.response(address: "10.0.0.3", rttMs: 150))
        hop3.apply(.response(address: "10.0.0.3", rttMs: 150))
        hop3.apply(.response(address: "10.0.0.3", rttMs: 150))
        let rows = RouteTraceMarking.rows(from: [hop1, hop2, hop3], destinationEchoReceived: false)
        XCTAssertEqual(rows.first { $0.record.hop == 2 }?.highlight, .sag)
        XCTAssertNil(rows.first { $0.record.hop == 3 }?.highlight)
    }

    func testSagTooSmallNotMarked() {
        var hop1 = RouteHopRecord(hop: 1)
        hop1.apply(.response(address: "10.0.0.1", rttMs: 100))
        hop1.apply(.response(address: "10.0.0.1", rttMs: 100))
        hop1.apply(.response(address: "10.0.0.1", rttMs: 100))
        var hop2 = RouteHopRecord(hop: 2)
        hop2.apply(.response(address: "10.0.0.2", rttMs: 130))
        hop2.apply(.response(address: "10.0.0.2", rttMs: 130))
        hop2.apply(.response(address: "10.0.0.2", rttMs: 130))
        let rows = RouteTraceMarking.rows(from: [hop1, hop2], destinationEchoReceived: false)
        XCTAssertNil(rows.first { $0.record.hop == 2 }?.highlight)
    }

    func testSagNeedsDoubleNotJust40ms() {
        var hop1 = RouteHopRecord(hop: 1)
        hop1.apply(.response(address: "10.0.0.1", rttMs: 200))
        hop1.apply(.response(address: "10.0.0.1", rttMs: 200))
        hop1.apply(.response(address: "10.0.0.1", rttMs: 200))
        var hop2 = RouteHopRecord(hop: 2)
        hop2.apply(.response(address: "10.0.0.2", rttMs: 230))
        hop2.apply(.response(address: "10.0.0.2", rttMs: 230))
        hop2.apply(.response(address: "10.0.0.2", rttMs: 230))
        let rows = RouteTraceMarking.rows(from: [hop1, hop2], destinationEchoReceived: false)
        XCTAssertNil(rows.first { $0.record.hop == 2 }?.highlight)
    }

    func testSkippedProbeDoesNotChangeLoss() {
        var hop = RouteHopRecord(hop: 1)
        hop.apply(.response(address: "10.0.0.1", rttMs: 5))
        hop.apply(.timeout)
        XCTAssertEqual(hop.completedProbes, 2)
        XCTAssertEqual(hop.lossPercent ?? -1, 50, accuracy: 0.001)
    }

    func testTimeoutKeepsLastRTT() {
        var hop = RouteHopRecord(hop: 1)
        hop.apply(.response(address: "10.0.0.1", rttMs: 42))
        hop.apply(.timeout)
        XCTAssertEqual(hop.lastRTTMs, 42)
    }

}