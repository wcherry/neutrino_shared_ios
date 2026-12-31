import XCTest
@testable import NeutrinoCrypto

final class SealedThumbnailTests: XCTestCase {

    private struct Vectors: Decodable {
        struct Case: Decodable { let key: Data; let image: Data; let sealed: Data }
        let vectors: [Case]
    }

    /// Sealed by the web. `sealed_thumbnail_vectors.json` is copied from neutrino, the only editable copy.
    func testOpensWhatTheWebSealed() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "sealed_thumbnail_vectors", withExtension: "json", subdirectory: "Fixtures"))
        let cases = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url)).vectors
        XCTAssertEqual(cases.count, 2)
        for v in cases {
            XCTAssertEqual(try SealedThumbnail.open(v.sealed, dek: [UInt8](v.key)), v.image)
            XCTAssertThrowsError(try SealedThumbnail.open(v.sealed, dek: DriveFileCrypto.newDEK()))
        }
    }

    func testOpensWhatItSealsAndLeavesOtherPicturesAlone() async throws {
        let image = Data([0xFF, 0xD8, 0xFF, 9]), dek = DriveFileCrypto.newDEK()
        XCTAssertEqual(try SealedThumbnail.open(SealedThumbnail.seal(image, dek: dek), dek: dek), image)
        XCTAssertThrowsError(try SealedThumbnail.open(image, dek: dek))
        let response = HTTPURLResponse(url: URL(string: "https://n.example")!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let shown = try await SealedThumbnail.picture(image, response: response) { XCTFail("needs no key"); return nil }
        XCTAssertEqual(shown, image)
    }
}
