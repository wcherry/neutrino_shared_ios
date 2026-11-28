import Foundation
import CryptoKit
import NeutrinoCore

// MARK: - KeyBundle

public struct KeyBundle: Equatable, Sendable {
    public let publicKey: String
    public let privateKey: String
    /// Which keyring version this keypair *is* — `user_public_keys.version` on the server, and
    /// what a file's key ref names. The web app's mobile key code carries it, so on a rotated
    /// account it is not "1".
    public let keyVersion: String

    public init(publicKey: String, privateKey: String, keyVersion: String) {
        self.publicKey = publicKey
        self.privateKey = privateKey
        self.keyVersion = keyVersion
    }
}

// MARK: - KeyLookup

/// The result of resolving a file's key version against this device.
///
/// Three outcomes, not two, because "this device has no key" and "this device has a key but not
/// *that* one" send the user to different places: the first means import a key, the second means
/// the account rotated and this device's archive is incomplete. Collapsing them into a nil is how
/// a rotation turns into an unexplained decrypt failure.
public enum KeyLookup: Equatable, Sendable {
    case found(publicKey: String, privateKey: String)
    case noKey
    case missingVersion(Int)
}

// MARK: - KeyImportError

public enum KeyImportError: LocalizedError, Equatable {
    case invalidJSON
    case missingFields
    case invalidBase64
    case keyPairMismatch
    /// PEM detected — the web app exports raw/X9.63 Base64, so a PEM file is the wrong export.
    case unsupportedFormat

    public var errorDescription: String? {
        switch self {
        case .invalidJSON:       return "The file is not valid JSON."
        case .missingFields:     return "The key file is missing required fields."
        case .invalidBase64:     return "One or more keys contain invalid Base64 data."
        case .keyPairMismatch:   return "The public key and private key do not form a matching pair."
        case .unsupportedFormat: return "PEM-encoded keys are not supported. Please use raw or X9.63 Base64 encoding."
        }
    }
}

// MARK: - KeyImportService

/// Imports the user's end-to-end encryption key pair from the JSON file the Neutrino web app
/// exports, validates it, and stores it in the Keychain.
///
/// The same key pair serves every Neutrino app — a document encrypted on the web is readable in
/// Docs, and a photo sealed in Photos is readable in Drive — which is precisely why this file had
/// no business being five files. The only thing that ever differed between the copies was the
/// Keychain prefix, now `NeutrinoAppConfig`.
public enum KeyImportService {

    // MARK: - Keychain keys

    public static var publicKeyKeychainKey:  String { NeutrinoApp.current.publicKeyKey }
    public static var privateKeyKeychainKey: String { NeutrinoApp.current.privateKeyKey }
    public static var keyVersionKeychainKey: String { NeutrinoApp.current.keyVersionKey }

    // MARK: - Import

    /// Parses and validates JSON containing a key pair. Throws `KeyImportError` on any failure.
    public static func importKey(from data: Data) throws -> KeyBundle {
        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw KeyImportError.invalidJSON
        }

        // Accepts both the long and short field spellings the web app has used.
        guard let dict = parsed as? [String: String] else { throw KeyImportError.missingFields }
        guard
            let publicKeyString  = dict["public_key"]  ?? dict["pk"],
            let privateKeyString = dict["private_key"] ?? dict["sk"]
        else {
            throw KeyImportError.missingFields
        }
        let keyVersionString = dict["key_version"] ?? dict["v"] ?? "1"

        if publicKeyString.hasPrefix("-----BEGIN") || privateKeyString.hasPrefix("-----BEGIN") {
            throw KeyImportError.unsupportedFormat
        }

        let pubData  = try decodeBase64(publicKeyString)
        let privData = try decodeBase64(privateKeyString)

        guard validateKeyPair(pubData: pubData, privData: privData) else {
            throw KeyImportError.keyPairMismatch
        }

        // The original strings are kept verbatim: they are what the server issued, and re-encoding
        // them risks a round-trip that no longer matches the registered public key.
        return KeyBundle(publicKey: publicKeyString,
                         privateKey: privateKeyString,
                         keyVersion: keyVersionString)
    }

    // MARK: - Storage

    /// Persists a validated bundle to the Keychain, in the split store.
    ///
    /// The three-item form: this bundle is the *active* keypair, and retired versions live beside
    /// it in `KeyArchive`. An app on the keyring model wants `storeKeys(_:userId:)` instead — see
    /// the note on the two models in `Keyring.swift`.
    ///
    /// Also published to the cross-app keyring (see `SharedKeyringMirror`), so the other Neutrino
    /// apps on this device have the key without importing it again. That part never fails the
    /// import: the split store above is what this app reads.
    public static func storeKeys(_ bundle: KeyBundle) {
        KeychainService.save(bundle.publicKey,  forKey: publicKeyKeychainKey)
        KeychainService.save(bundle.privateKey, forKey: privateKeyKeychainKey)
        KeychainService.save(bundle.keyVersion, forKey: keyVersionKeychainKey)
        SharedKeyringMirror.reconcile(.explicitWrite)
    }

    /// Adopt an imported keypair as this device's keyring and store it.
    ///
    /// Adopted rather than replaced: the imported key is the identity everything in that account is
    /// already sealed to, so minting a fresh one here would orphan every file.
    ///
    /// `bundle.keyVersion` is honoured, not ignored. It used to be, because the only thing that set
    /// it was the deleted key vault, where the field held the *envelope format* version — a
    /// different quantity that happened to share the name. The mobile key code sets it from the
    /// keyring entry it exported, so on a rotated account it is the real version and filing the key
    /// under 1 would make every recent file unopenable.
    ///
    /// This installs the active entry only. The account's retired versions come from
    /// `KeyFileService.restoreArchivedKeys(using:)`, which the caller runs next — it needs the key
    /// stored here to open them.
    @MainActor
    @discardableResult
    public static func storeKeys(_ bundle: KeyBundle, userId: String) -> Bool {
        guard let publicKey = Base64URL.decode(bundle.publicKey),
              let secretKey = Base64URL.decode(bundle.privateKey)
        else { return false }
        let keyring = KeyringCoder.fromKeyPair(userId: userId,
                                               publicKey: publicKey,
                                               secretKey: secretKey,
                                               version: Int(bundle.keyVersion) ?? 1)
        return KeyringStore.shared.store(keyring)
    }

    /// True when all three entries are present — "automatic key loading" is simply that the
    /// services read them straight from the Keychain on demand, so there is nothing to load.
    ///
    /// Delegates to `NeutrinoStorage` so an extension that cannot link this module (and its
    /// libsodium dependency) still gets the same answer from the same implementation.
    ///
    /// Split store only. An app on the keyring model asks `hasStoredKeyring()` — these two read
    /// different Keychain items and a keyring app calling this gets `false` with a key installed.
    ///
    /// First brings the split store up to date from the cross-app keyring, so a key imported in
    /// another Neutrino app is here by the time the answer is given. Throttled — see
    /// `SharedKeyringMirror.reconcileIfDue()`.
    public static func hasStoredKeys() -> Bool {
        SharedKeyringMirror.reconcileIfDue()
        return NeutrinoStorage.hasStoredKeys()
    }

    /// True when this device holds a keyring.
    ///
    /// The keyring-model counterpart of `hasStoredKeys()`. Named apart rather than folded into it
    /// because nothing in the package knows which model the running app is on, and a single
    /// function that guessed would answer "do you have a key?" wrongly in whichever direction it
    /// guessed — which is the question that decides whether the user is sent to enrolment.
    @MainActor
    public static func hasStoredKeyring() -> Bool {
        KeyringStore.shared.hasKeyring
    }

    /// Reads the stored bundle back, or nil when any part is missing.
    public static func storedKeys() -> KeyBundle? {
        SharedKeyringMirror.reconcileIfDue()
        guard let publicKey  = KeychainService.load(forKey: publicKeyKeychainKey),
              let privateKey = KeychainService.load(forKey: privateKeyKeychainKey),
              let keyVersion = KeychainService.load(forKey: keyVersionKeychainKey) else {
            return nil
        }
        return KeyBundle(publicKey: publicKey, privateKey: privateKey, keyVersion: keyVersion)
    }

    /// The version new work is sealed to.
    ///
    /// Defaults to 1 for a key stored before the field meant anything — which is also what the
    /// server defaults `file_key_refs.key_version` to, so the two agree about a pre-rotation
    /// account.
    public static func activeKeyVersion() -> Int {
        Int(KeychainService.load(forKey: keyVersionKeychainKey) ?? "") ?? 1
    }

    // MARK: - Version resolution

    /// The keypair that opens a DEK sealed to `version`.
    ///
    /// Checks the active key first — it is the one nearly every read wants — and falls back to the
    /// retired keys `KeyFileService` pulled down. A version that is in neither is reported by
    /// number rather than as a bare failure, because "this document needs key version 2" is
    /// actionable and "could not decrypt" is not.
    public static func keyPair(forVersion version: Int) -> KeyLookup {
        let lookup = localKeyPair(forVersion: version)
        if case .found = lookup { return lookup }
        // Another app may hold the version this one lacks — a rotation it saw first. Worth a
        // Keychain round trip on a miss, which is otherwise an error screen.
        SharedKeyringMirror.reconcile(.routine)
        return localKeyPair(forVersion: version)
    }

    private static func localKeyPair(forVersion version: Int) -> KeyLookup {
        guard let active = storedKeys() else { return .noKey }
        if activeKeyVersion() == version {
            return .found(publicKey: active.publicKey, privateKey: active.privateKey)
        }
        if let archived = KeyArchive.keyPair(forVersion: version) {
            return .found(publicKey: archived.publicKey, privateKey: archived.privateKey)
        }
        return .missingVersion(version)
    }

    /// Forget the split store — the active keypair and the retired keys beside it — and the
    /// cross-app keyring it is mirrored to.
    ///
    /// Device-wide, for the same reason as `removeKeyring()`: the other Neutrino apps read the
    /// same key, so removing it here and leaving it there would make the button untrue. The other
    /// split-store apps drop their own copies on their next check (see `SharedKeyringMirror`).
    ///
    /// Split store only; a keyring app wants `removeKeyring()`. Calling the wrong one leaves the
    /// key in place and reports success, which is the worst possible outcome for a button labelled
    /// "remove my key from this device".
    public static func removeKeys() {
        KeychainService.delete(forKey: publicKeyKeychainKey)
        KeychainService.delete(forKey: privateKeyKeychainKey)
        KeychainService.delete(forKey: keyVersionKeychainKey)
        // The retired keys are worth no less than the active one and are opened by the same
        // person; forgetting the identity has to forget all of it.
        KeyArchive.clear()
        SharedKeyringMirror.removeShared()
    }

    /// Forget this device's keyring — every version at once, since they are one item, and every
    /// app at once, since they share it.
    ///
    /// The keyring survives only where else it is held: another paired device, or the printed
    /// recovery kit. There is no server copy to fetch back.
    ///
    /// Device-wide rather than app-wide because that is what the button above it says. A user who
    /// removes their key in Notes and finds Drive still holding it has been told something untrue,
    /// and the copy they were not told about is the one nobody thinks to remove later.
    @MainActor
    public static func removeKeyring() {
        KeyringStore.shared.removeKeyringEverywhere()
    }

    // MARK: - Validation

    /// True when the two halves form a real key pair. Tries X25519, then Ed25519, then P-256.
    private static func validateKeyPair(pubData: Data, privData: Data) -> Bool {
        // X25519: derive the public key from the private one and compare.
        //
        // Constructing a Curve25519 key never throws for any 32-byte input — raw keys are just
        // clamped scalars — so a non-matching result here has to fall through to the other key
        // types rather than return false immediately.
        if let priv = try? Curve25519.KeyAgreement.PrivateKey(rawRepresentation: privData),
           priv.publicKey.rawRepresentation == pubData {
            return true
        }
        if let priv = try? Curve25519.Signing.PrivateKey(rawRepresentation: privData),
           priv.publicKey.rawRepresentation == pubData {
            return true
        }
        // P-256 exposes no way to derive the public key from a raw private one, so the pairing is
        // proved by signing with one half and verifying with the other.
        let p256priv = (try? P256.Signing.PrivateKey(rawRepresentation: privData))
                    ?? (try? P256.Signing.PrivateKey(x963Representation: privData))
        let p256pub  = (try? P256.Signing.PublicKey(rawRepresentation: pubData))
                    ?? (try? P256.Signing.PublicKey(x963Representation: pubData))
        if let priv = p256priv, let pub = p256pub,
           let signature = try? priv.signature(for: Data(validationPayload.utf8)) {
            return pub.isValidSignature(signature, for: Data(validationPayload.utf8))
        }
        return false
    }

    private static let validationPayload = "neutrino-key-validation"

    /// Converts Base64URL to standard Base64 and decodes.
    private static func decodeBase64(_ input: String) throws -> Data {
        guard let decoded = Data(base64URLEncoded: input) else {
            throw KeyImportError.invalidBase64
        }
        return decoded
    }
}
