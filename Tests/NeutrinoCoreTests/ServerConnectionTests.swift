import XCTest
@testable import NeutrinoCore

final class ServerConnectionTests: XCTestCase {

    override func setUp() {
        super.setUp()
        NeutrinoApp.configure(.docs)
    }

    private func safety(_ address: String) -> ServerConnection.Safety { ServerConnection(address).safety }

    func testHTTPSAndThisDeviceAreSecure() {
        for address in ["https://www.getneutrino.app", "HTTPS://nas.local", "neutrino.example.com",
                        "http://localhost:8080", "http://127.0.0.1:8080", "http://[::1]:8080"] {
            XCTAssertEqual(safety(address), .secure, address)
        }
    }

    func testPlainHTTPOnTheLocalNetwork() {
        for address in ["http://192.168.1.5:8080", "http://10.0.0.2", "http://172.16.0.1", "http://172.31.9.9",
                        "http://169.254.3.4", "http://nas", "http://nas.local", "http://neutrino.home.arpa",
                        "http://[fd12:3456::1]:8080", "http://[fe80::1]"] {
            XCTAssertEqual(safety(address), .unencryptedNearby, address)
        }
    }

    func testPlainHTTPAcrossTheInternet() {
        for address in ["http://example.com", "HTTP://203.0.113.7", "http://172.32.0.1", "http://192.169.0.1",
                        "http://local.example.com", "http://10.example.com", "http://[2001:db8::1]", "http://fd.example.com"] {
            XCTAssertEqual(safety(address), .unencrypted, address)
        }
    }

    func testConsentIsForOneAddress() {
        NeutrinoStorage.defaults.removeObject(forKey: NeutrinoApp.current.unencryptedServerKey)
        defer { NeutrinoStorage.defaults.removeObject(forKey: NeutrinoApp.current.unencryptedServerKey) }
        let nas = ServerConnection("http://nas.local:8080/")
        XCTAssertTrue(nas.needsConsent)
        nas.acceptUnencrypted()
        XCTAssertFalse(ServerConnection(" http://nas.local:8080").needsConsent)
        XCTAssertTrue(ServerConnection("http://example.com").needsConsent)
        XCTAssertFalse(ServerConnection("https://example.com").needsConsent)
    }

    func testNormalizedAddresses() {
        XCTAssertEqual(ServerConnection.normalized(" nas.local:8443/ "), "https://nas.local:8443")
        XCTAssertEqual(ServerConnection.normalized("http://nas.local//"), "http://nas.local")
        XCTAssertEqual(ServerConnection.normalized("  "), "")
        XCTAssertEqual(ServerConnection("nas.local:8443").name, "nas.local:8443")
    }
}
