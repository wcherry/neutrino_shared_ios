import XCTest
import Sodium
import NeutrinoCore
@testable import NeutrinoCrypto

/// The phone's half of setting up a TV. The vectors at the end are shared with `TvPairingTest.kt`,
/// which opens them with the TV's half.
final class TVPairingTests: XCTestCase {

    private let sodium = Sodium()

    private func offerJSON(pk: [UInt8]? = nil, cid: String = "neutrino-photos-tv",
                           addr: [String] = ["192.168.1.40:49213"], type: String = TVPairingOffer.type) -> String {
        let offer = TVPairingOffer(t: type, v: 1,
                                   pk: Base64URL.encode(pk ?? [UInt8](repeating: 9, count: 32)),
                                   n: Base64URL.encode([UInt8](repeating: 1, count: 16)),
                                   cc: Base64URL.encode([UInt8](repeating: 2, count: 32)),
                                   cid: cid, addr: addr, name: "Den TV")
        return String(decoding: try! JSONEncoder().encode(offer), as: UTF8.self)
    }

    private func entry(_ version: Int, retired: Bool) throws -> KeyringEntry {
        let pair = try XCTUnwrap(sodium.box.keyPair())
        return KeyringEntry(version: version, publicKey: pair.publicKey, secretKey: pair.secretKey,
                            createdAt: "2026-01-01T00:00:00Z", retiredAt: retired ? "2026-02-01T00:00:00Z" : nil)
    }

    private func assertRefused(_ json: String, _ expected: TVPairingError,
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try TVPairing.parseOffer(json), file: file, line: line) {
            XCTAssertEqual($0 as? TVPairingError, expected, file: file, line: line)
        }
    }

    // MARK: Who the key may go to

    func testAcceptsATVOnThisNetwork() throws {
        for addr in ["192.168.1.40:49213", "10.0.0.85:8099", "172.16.0.1:1", "172.31.255.255:65535"] {
            XCTAssertEqual(try TVPairing.parseOffer(offerJSON(addr: [addr])).addr, [addr])
        }
    }

    func testRefusesAnyAddressThatIsNotPlainlyPrivate() {
        for addr in ["8.8.8.8:80", "172.32.0.1:80", "172.15.0.1:80", "192.169.0.1:80", "127.0.0.1:80",
                     "169.254.1.1:80", "0.0.0.0:80", "tv.local:80", "evil.example:80", "10.0.0.1", "10.0.0.1:0",
                     "10.0.0.1:70000", "10.1:80", "010.0.0.1:80", "0x0a.0.0.1:80", "10.0.0.1:80@evil.example",
                     "10.0.0.1@evil.example:80", "10.0.0.1:80/x", " 10.0.0.1:80", "10.0.0.1:+80", "[::1]:80",
                     "10.0.0.１:80", ""] {
            assertRefused(offerJSON(addr: [addr]), .notLocal)
        }
        assertRefused(offerJSON(addr: []), .notLocal)
        // One good address does not carry a bad one in.
        assertRefused(offerJSON(addr: ["10.0.0.1:80", "8.8.8.8:80"]), .notLocal)
    }

    func testAcceptsBothTVApps() throws {
        for cid in ["neutrino-photos-tv", "neutrino-photos-lg"] {
            XCTAssertEqual(try TVPairing.parseOffer(offerJSON(cid: cid)).cid, cid)
        }
    }

    func testRefusesUnknownClientsAndOtherCodes() {
        assertRefused(offerJSON(cid: "neutrino-desktop"), .unknownApp)
        assertRefused(offerJSON(type: PairingOffer.type), .notATVCode)
        assertRefused(offerJSON(pk: [1, 2, 3]), .notATVCode)
        assertRefused("https://example.com", .notATVCode)
    }

    func testTheOlderPairingScreenRefusesATVCode() {
        XCTAssertThrowsError(try Pairing.parseOffer(offerJSON()))
    }

    // MARK: Delivery

    private func deliver(to addresses: [String]) async throws {
        let offer = try TVPairing.parseOffer(offerJSON(addr: addresses))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        try await TVPairing.deliver(Data("sealed".utf8), to: offer, configuration: configuration)
    }

    private func answer(_ statusFor: @escaping (URL) throws -> Int) {
        MockURLProtocol.reset()
        MockURLProtocol.handler = { request in
            let status = try statusFor(request.url!)
            return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data())
        }
    }

    func testTriesEachAddressAndStopsAtTheOneThatAccepts() async throws {
        answer { if $0.host == "10.0.0.1" { throw URLError(.cannotConnectToHost) } else { return 204 } }
        try await deliver(to: ["10.0.0.1:80", "10.0.0.2:81", "10.0.0.3:82"])
        XCTAssertEqual(MockURLProtocol.requests.compactMap { $0.url?.absoluteString },
                       ["http://10.0.0.1:80/pair", "http://10.0.0.2:81/pair"])
        XCTAssertNil(MockURLProtocol.requests[1].value(forHTTPHeaderField: "Authorization"))
    }

    func testTellsARefusalFromATVThatIsNotThere() async {
        answer { _ in 400 }
        do { try await deliver(to: ["10.0.0.1:80"]); XCTFail("accepted a 400") } catch {
            XCTAssertEqual(error as? TVPairingError, .refused)
        }
        answer { _ in throw URLError(.timedOut) }
        do { try await deliver(to: ["10.0.0.1:80"]); XCTFail("accepted silence") } catch {
            XCTAssertEqual(error as? TVPairingError, .unreachable)
        }
        MockURLProtocol.reset()
    }

    // MARK: This phone's keys

    @MainActor
    func testReadsTheSplitStoreWithItsRetiredKeys() throws {
        KeychainService.installInMemoryBackendForTesting()
        defer { KeychainService.removeTestingBackend() }
        NeutrinoApp.configure(.photos)
        XCTAssertThrowsError(try TVPairing.deviceKeyring(forUserID: "u")) { XCTAssertEqual($0 as? TVPairingError, .noKey) }

        let old = try entry(1, retired: true), active = try entry(2, retired: false)
        KeychainService.save(Base64URL.encode(active.publicKey), forKey: KeyImportService.publicKeyKeychainKey)
        KeychainService.save(Base64URL.encode(active.secretKey), forKey: KeyImportService.privateKeyKeychainKey)
        KeychainService.save("2", forKey: NeutrinoApp.current.keyVersionKey)
        KeyArchive.storeLocally([StoredKeyPair(version: 1, publicKey: Base64URL.encode(old.publicKey),
                                               privateKey: Base64URL.encode(old.secretKey))])

        let keyring = try TVPairing.deviceKeyring(forUserID: "u")
        XCTAssertEqual(keyring.userId, "u")
        XCTAssertEqual(keyring.entries.map(\.secretKey), [old.secretKey, active.secretKey])
        XCTAssertEqual(keyring.active?.version, 2)
    }

    // MARK: Vectors

    private struct Vectors: Codable {
        struct Vector: Codable {
            let offer, secretKey, response, server, code, userId: String
            let secretKeys: [String]
            let activeVersion: Int
        }
        let vectors: [Vector]
    }

    private static let name = "tv_pairing_vectors"

    /// Rewrites the fixture when `WRITE_TV_VECTORS` names a file. The sealed box is randomised, so
    /// this runs only when the format changes; copy the result to neutrino_shared_android too.
    func testWriteVectors() throws {
        guard let path = ProcessInfo.processInfo.environment["WRITE_TV_VECTORS"] else { throw XCTSkip("not writing") }
        let rings = [[try entry(1, retired: false)],
                     [try entry(1, retired: true), try entry(2, retired: true), try entry(3, retired: false)]]
        let vectors = try rings.map { entries -> Vectors.Vector in
            let tv = try XCTUnwrap(sodium.box.keyPair())
            let raw = offerJSON(pk: tv.publicKey)
            let body = try TVPairing.seal(keyring: Keyring(userId: "user-1", entries: entries), code: "code/+=é",
                                          server: "https://www.getneutrino.app", to: TVPairing.parseOffer(raw))
            return .init(offer: raw, secretKey: Base64URL.encode(tv.secretKey), response: String(decoding: body, as: UTF8.self),
                         server: "https://www.getneutrino.app", code: "code/+=é", userId: "user-1",
                         secretKeys: entries.map { Base64URL.encode($0.secretKey) }, activeVersion: entries.last!.version)
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(Vectors(vectors: vectors)).write(to: URL(fileURLWithPath: path))
    }

    func testTheVectorsOpen() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: Self.name, withExtension: "json", subdirectory: "Fixtures"))
        let file = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
        XCTAssertEqual(file.vectors.count, 2)
        for vector in file.vectors {
            let offer = try TVPairing.parseOffer(vector.offer)
            let response = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(vector.response.utf8)) as? [String: Any])
            XCTAssertEqual(response["t"] as? String, TVPairing.responseType)
            let opened = try XCTUnwrap(sodium.box.open(
                anonymousCipherText: try XCTUnwrap(Base64URL.decode(response["ct"] as? String ?? "")),
                recipientPublicKey: try XCTUnwrap(Base64URL.decode(offer.pk)),
                recipientSecretKey: try XCTUnwrap(Base64URL.decode(vector.secretKey))))
            let package = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(opened)) as? [String: Any])
            XCTAssertEqual(package["n"] as? String, offer.n)
            XCTAssertEqual(package["code"] as? String, vector.code)
            // The nonce proves whoever answered saw the screen, so it must never travel in the clear.
            XCTAssertFalse(vector.response.contains(offer.n))
        }
    }
}
