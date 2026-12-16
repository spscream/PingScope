import XCTest
import PingScopeCore

final class DNSResolutionTests: XCTestCase {
    func testSystemAnswerWinsOverPublic() {
        let chosen = DNSResolutionPolicy.chooseAddresses(
            system: ["10.1.2.3"],
            publicDNS: ["93.184.216.34"],
            forbidPublicDNS: false
        )
        XCTAssertEqual(chosen, ["10.1.2.3"])
    }

    func testPublicUsedOnlyWhenSystemEmpty() {
        let chosen = DNSResolutionPolicy.chooseAddresses(
            system: [],
            publicDNS: ["1.1.1.1", "2606:4700:4700::1111"],
            forbidPublicDNS: false
        )
        XCTAssertEqual(chosen, ["1.1.1.1", "2606:4700:4700::1111"])
    }

    func testCorpNeverUsesPublicDNS() {
        XCTAssertTrue(
            DNSResolutionPolicy.chooseAddresses(
                system: [],
                publicDNS: ["93.184.216.34"],
                forbidPublicDNS: true
            ).isEmpty
        )
    }

    func testCorpKeepsSystemEvenIfPublicDiffers() {
        let chosen = DNSResolutionPolicy.chooseAddresses(
            system: ["192.168.0.5"],
            publicDNS: ["203.0.113.1"],
            forbidPublicDNS: true
        )
        XCTAssertEqual(chosen, ["192.168.0.5"])
    }
}