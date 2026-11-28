import XCTest
import CryptoKit
import NeutrinoCore
@testable import NeutrinoCrypto

/// Two split-store apps on one device, sharing a key through the cross-app keyring.
///
/// One in-memory Keychain with the shared group switched on. `NeutrinoApp.configure(_:)` swaps
/// which app is "running": `.app` items stay apart by prefix, `.shared` items are the same item —
/// which is how co-installed apps see the real Keychain. Each switch also forgets the mirror's
/// throttle, since in reality each app is its own process with its own.
@MainActor
final class SharedKeyringMirrorTests: XCTestCase {

    override func setUp() {
        super.setUp()
        KeychainService.installInMemoryBackendForTesting(sharingIdentityAcrossApps: true)
        SharedKeyringMirror.markStale()
    }

    override func tearDown() {
        KeychainService.removeTestingBackend()
        SharedKeyringMirror.markStale()
        super.tearDown()
    }

    // MARK: - Helpers

    /// Make `app` the running app, signed in as `user` (nil: signed out).
    private func run(_ app: NeutrinoAppConfig, as user: String?) {
        NeutrinoApp.configure(app)
        SharedKeyringMirror.markStale()
        if let user {
            KeychainService.save(Self.token(for: user), forKey: app.accessTokenKey)
        } else {
            KeychainService.delete(forKey: app.accessTokenKey)
        }
    }

    /// An unsigned JWT whose payload carries `sub`, which is all `AccessToken` reads.
    private static func token(for user: String) -> String {
        let payload = try! JSONSerialization.data(withJSONObject: ["sub": user])
        return "eyJhbGciOiJub25lIn0.\(TestKeys.base64URL(payload)).sig"
    }

    private func key(_ version: Int) -> KeyBundle { TestKeys.generate(version: version).bundle }

    private func sharedKeyring(_ user: String) -> Keyring? {
        guard case .keyring(let keyring) = SharedKeyringMirror.readShared(userID: user) else { return nil }
        return keyring
    }

    /// Write the split store the way a build before the mirror did: no publishing, no owner.
    private func storeWithoutMirror(_ bundle: KeyBundle) {
        KeychainService.save(bundle.publicKey, forKey: KeyImportService.publicKeyKeychainKey)
        KeychainService.save(bundle.privateKey, forKey: KeyImportService.privateKeyKeychainKey)
        KeychainService.save(bundle.keyVersion, forKey: KeyImportService.keyVersionKeychainKey)
    }

    private func assertHolds(_ bundle: KeyBundle, file: StaticString = #filePath, line: UInt = #line) {
        let stored = KeyImportService.storedKeys()
        XCTAssertEqual(stored.flatMap { Base64URL.decode($0.privateKey) },
                       Base64URL.decode(bundle.privateKey), file: file, line: line)
        XCTAssertEqual(stored.flatMap { Base64URL.decode($0.publicKey) },
                       Base64URL.decode(bundle.publicKey), file: file, line: line)
        XCTAssertEqual(KeyImportService.activeKeyVersion(), Int(bundle.keyVersion), file: file, line: line)
    }

    // MARK: - Reaching the other apps

    /// The reported bug: pull the key in Docs, install Sheets, open a spreadsheet.
    func testKeyImportedInDocsIsFoundBySheets() {
        let bundle = key(1)
        run(.docs, as: "u1")
        KeyImportService.storeKeys(bundle)

        run(.sheets, as: "u1")
        XCTAssertTrue(KeyImportService.hasStoredKeys())
        assertHolds(bundle)
        // The apps' own readers go to the Keychain item directly, not through `storedKeys()`.
        XCTAssertNotNil(KeychainService.load(forKey: KeyImportService.publicKeyKeychainKey))
    }

    func testKeyImportedInSheetsIsFoundByDocs() {
        let bundle = key(1)
        run(.sheets, as: "u1")
        KeyImportService.storeKeys(bundle)

        run(.docs, as: "u1")
        XCTAssertTrue(KeyImportService.hasStoredKeys())
        assertHolds(bundle)
    }

    /// A key imported by a build that predates the mirror is published on that app's next check.
    func testKeyStoredBeforeTheMirrorIsPublishedOnce() {
        let bundle = key(1)
        run(.docs, as: "u1")
        storeWithoutMirror(bundle)

        run(.sheets, as: "u1")
        XCTAssertFalse(KeyImportService.hasStoredKeys(), "Docs has not run since the update")

        run(.docs, as: "u1")
        XCTAssertTrue(KeyImportService.hasStoredKeys())

        run(.sheets, as: "u1")
        XCTAssertTrue(KeyImportService.hasStoredKeys())
        assertHolds(bundle)
    }

    /// A keyring-model app (Notes) writes the shared item only; a split-store app picks it up.
    func testKeyFromAKeyringAppIsFoundBySplitStoreApps() throws {
        let priv = Curve25519.KeyAgreement.PrivateKey()
        let keyring = KeyringCoder.fromKeyPair(userId: "u1",
                                               publicKey: [UInt8](priv.publicKey.rawRepresentation),
                                               secretKey: [UInt8](priv.rawRepresentation),
                                               version: 2)
        let json = String(data: try KeyringCoder.encodeJSON(keyring), encoding: .utf8)!
        run(.notes, as: "u1")
        XCTAssertTrue(KeychainService.save(json, forKey: NeutrinoAppConfig.sharedKeyringAccount(forUserID: "u1"),
                                           scope: .shared))

        run(.sheets, as: "u1")
        XCTAssertTrue(KeyImportService.hasStoredKeys())
        XCTAssertEqual(KeyImportService.activeKeyVersion(), 2)
        XCTAssertEqual(KeyImportService.storedKeys().flatMap { Base64URL.decode($0.privateKey) },
                       [UInt8](priv.rawRepresentation))
    }

    // MARK: - Versions

    func testRetiredVersionsReachTheOtherApp() {
        let v1 = key(1), v2 = key(2)
        run(.docs, as: "u1")
        KeyImportService.storeKeys(v2)
        XCTAssertTrue(KeyArchive.store([StoredKeyPair(version: 1, publicKey: v1.publicKey,
                                                      privateKey: v1.privateKey)]))

        run(.sheets, as: "u1")
        guard case .found(_, let privateKey) = KeyImportService.keyPair(forVersion: 1) else {
            return XCTFail("Sheets should open a file sealed to v1")
        }
        XCTAssertEqual(Base64URL.decode(privateKey), Base64URL.decode(v1.privateKey))
        assertHolds(v2)
    }

    /// Sheets checked a moment ago, so the throttle is live; a file needing a version it lacks
    /// still finds the one Docs just added.
    func testAMissingVersionIsLookedForStraightAway() {
        let v1 = key(1), v2 = key(2)
        run(.docs, as: "u1")
        KeyImportService.storeKeys(v1)
        run(.sheets, as: "u1")
        XCTAssertTrue(KeyImportService.hasStoredKeys())

        // Docs rotates. Same process here, so don't forget the throttle this time.
        NeutrinoApp.configure(.docs)
        KeyImportService.storeKeys(v2)
        NeutrinoApp.configure(.sheets)

        guard case .found = KeyImportService.keyPair(forVersion: 2) else {
            return XCTFail("the miss should trigger a check")
        }
        assertHolds(v2)
    }

    /// A key filed as v1 by mistake and re-filed as v3 must not stay in the shared copy as v1.
    func testVersionRepairDropsTheMisfiledVersion() {
        let bundle = key(1)
        run(.docs, as: "u1")
        KeyImportService.storeKeys(bundle)
        KeyImportService.correctActiveKeyVersion(3)

        XCTAssertEqual(sharedKeyring("u1")?.entries.map(\.version), [3])
    }

    // MARK: - Disagreements

    /// Two different keys under one number: no copy loses its key, now or on a later check.
    func testAnImportThatContradictsTheSharedKeyDiscardsNeither() {
        let shared = key(1), imported = key(1)
        run(.sheets, as: "u1")
        KeyImportService.storeKeys(shared)

        run(.docs, as: "u1")
        KeyImportService.storeKeys(imported)
        XCTAssertEqual(sharedKeyring("u1")?.entry(forVersion: 1)?.secretKey,
                       Base64URL.decode(shared.privateKey))

        run(.docs, as: "u1")
        XCTAssertTrue(KeyImportService.hasStoredKeys())
        assertHolds(imported)
        run(.sheets, as: "u1")
        assertHolds(shared)
    }

    /// The vault-unlock case that conflict exists for: a v3 key filed as v1, then repaired. The
    /// account's real v1, held by another app, survives and reaches this one.
    func testAMisfiledImportDoesNotCostTheRealVersion() {
        let realV1 = key(1), v3 = key(3)
        run(.sheets, as: "u1")
        KeyImportService.storeKeys(realV1)

        run(.docs, as: "u1")
        KeyImportService.storeKeys(KeyBundle(publicKey: v3.publicKey, privateKey: v3.privateKey,
                                             keyVersion: "1"))
        KeyImportService.correctActiveKeyVersion(3)

        XCTAssertEqual(sharedKeyring("u1")?.entries.map(\.version), [1, 3])
        XCTAssertEqual(sharedKeyring("u1")?.entry(forVersion: 1)?.secretKey,
                       Base64URL.decode(realV1.privateKey))
        guard case .found = KeyImportService.keyPair(forVersion: 1) else {
            return XCTFail("Docs should now hold the real v1 too")
        }
        assertHolds(v3)
    }

    /// An unowned key that contradicts the shared one is left alone — both of them.
    func testAnUnownedConflictingKeyIsLeftAlone() {
        let theirs = key(1), mine = key(1)
        run(.sheets, as: "u1")
        KeyImportService.storeKeys(theirs)

        run(.docs, as: "u1")
        storeWithoutMirror(mine)
        XCTAssertTrue(KeyImportService.hasStoredKeys())

        assertHolds(mine)
        XCTAssertEqual(sharedKeyring("u1")?.entry(forVersion: 1)?.secretKey,
                       Base64URL.decode(theirs.privateKey))
    }

    func testAKeyThatIsNotAnX25519PairIsNeverShared() {
        let a = key(1), b = key(1)
        run(.docs, as: "u1")
        storeWithoutMirror(KeyBundle(publicKey: a.publicKey, privateKey: b.privateKey, keyVersion: "1"))
        XCTAssertTrue(KeyImportService.hasStoredKeys())
        XCTAssertNil(sharedKeyring("u1"))
    }

    // MARK: - Accounts

    func testAnotherAccountsKeyIsNotReported() {
        run(.docs, as: "u1")
        KeyImportService.storeKeys(key(1))

        run(.sheets, as: "u2")
        XCTAssertFalse(KeyImportService.hasStoredKeys())
    }

    /// Docs synced u1's key, then signs in as u2. u1's key must not become u2's.
    func testAKeyOwnedByAnotherAccountIsNotPublished() {
        run(.docs, as: "u1")
        KeyImportService.storeKeys(key(1))

        run(.docs, as: "u2")
        _ = KeyImportService.hasStoredKeys()
        XCTAssertNil(sharedKeyring("u2"))
        XCTAssertNotNil(sharedKeyring("u1"))
    }

    /// The same, when u2 already has a key: it replaces u1's in this app.
    func testAKeyOwnedByAnotherAccountIsReplacedByThisAccountsKey() {
        let u1Key = key(1), u2Key = key(1)
        run(.docs, as: "u1")
        KeyImportService.storeKeys(u1Key)
        run(.sheets, as: "u2")
        KeyImportService.storeKeys(u2Key)

        run(.docs, as: "u2")
        XCTAssertTrue(KeyImportService.hasStoredKeys())
        assertHolds(u2Key)
        XCTAssertEqual(sharedKeyring("u1")?.active?.secretKey, Base64URL.decode(u1Key.privateKey))
    }

    // MARK: - Removal and sign-out

    func testRemovingTheKeyInOneAppRemovesItFromTheOthers() {
        run(.docs, as: "u1")
        KeyImportService.storeKeys(key(1))
        run(.sheets, as: "u1")
        XCTAssertTrue(KeyImportService.hasStoredKeys())

        KeyImportService.removeKeys()
        XCTAssertNil(sharedKeyring("u1"))

        run(.docs, as: "u1")
        XCTAssertFalse(KeyImportService.hasStoredKeys())
        XCTAssertNil(KeychainService.load(forKey: KeyImportService.privateKeyKeychainKey),
                     "Docs must drop its copy, not publish it back")

        run(.sheets, as: "u1")
        XCTAssertFalse(KeyImportService.hasStoredKeys())
    }

    func testRemovingWhileSignedOutStillRemovesTheSharedKey() {
        run(.docs, as: "u1")
        KeyImportService.storeKeys(key(1))
        run(.docs, as: nil)
        KeyImportService.removeKeys()
        XCTAssertNil(sharedKeyring("u1"))
    }

    func testSigningOutLeavesTheKeyInPlace() {
        let bundle = key(1)
        run(.docs, as: "u1")
        KeyImportService.storeKeys(bundle)
        run(.sheets, as: "u1")
        XCTAssertTrue(KeyImportService.hasStoredKeys())

        run(.sheets, as: nil)   // what `AuthService.logout()` does to the Keychain
        XCTAssertNotNil(sharedKeyring("u1"))
        run(.docs, as: "u1")
        assertHolds(bundle)
    }

    // MARK: - Opted out

    func testNothingIsSharedWithoutTheEntitlement() {
        KeychainService.installInMemoryBackendForTesting(sharingIdentityAcrossApps: false)
        run(.docs, as: "u1")
        KeyImportService.storeKeys(key(1))
        XCTAssertNil(KeychainService.load(forKey: NeutrinoAppConfig.sharedKeyringAccount(forUserID: "u1"),
                                          scope: .shared))
        run(.sheets, as: "u1")
        XCTAssertFalse(KeyImportService.hasStoredKeys())
    }
}
