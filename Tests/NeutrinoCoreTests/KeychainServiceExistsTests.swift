import XCTest
@testable import NeutrinoCore

final class KeychainServiceExistsTests: XCTestCase {

    override func setUp() {
        super.setUp()
        KeychainService.installInMemoryBackendForTesting(sharingIdentityAcrossApps: true)
        NeutrinoApp.configure(.docs)
    }

    override func tearDown() {
        KeychainService.removeTestingBackend()
        super.tearDown()
    }

    func testExistsAnswersPerScope() {
        XCTAssertEqual(KeychainService.exists(forKey: "k", scope: .shared), false)
        XCTAssertTrue(KeychainService.save("v", forKey: "k", scope: .shared))
        XCTAssertEqual(KeychainService.exists(forKey: "k", scope: .shared), true)
        XCTAssertEqual(KeychainService.exists(forKey: "k", scope: .app), false,
                       "a shared item must not answer for a per-app one")
    }

    func testTheTestingSwitchControlsSharing() {
        XCTAssertTrue(KeychainService.sharesIdentityAcrossApps)
        KeychainService.installInMemoryBackendForTesting()
        XCTAssertFalse(KeychainService.sharesIdentityAcrossApps)
    }
}
