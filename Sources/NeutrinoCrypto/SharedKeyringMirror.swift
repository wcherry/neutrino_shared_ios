import Foundation
import os
import NeutrinoCore
import NeutrinoAuth

// MARK: - SharedKeyringMirror
//
// Keeps a split-store app's key in step with the cross-app keyring.
//
// Five apps (Drive, Docs, Sheets, Photos, Slides) still keep their key in the split store: three
// `<prefix>.` items plus `KeyArchive`, private to the app. Notes keeps it in the shared keyring,
// one item every Neutrino app can read. Before this, a key pulled in Docs was invisible to Sheets.
//
// The split store is not replaced, it is *mirrored*. Those apps read their key items directly in
// a dozen places — `DocContentService.sealDEK`, Drive's `SealedKeyCrypto` and its share extension,
// Photos' `MediaContentService` — so a fallback inside `KeyImportService`'s readers would reach
// some of them and miss the rest. Instead:
//
//   up     a write to the split store (`storeKeys`, `KeyArchive.store`, a version repair) is
//          merged into the shared keyring straight away.
//   down   `KeyImportService.hasStoredKeys()`, `storedKeys()` and `keyPair(forVersion:)` — the
//          calls every app makes before touching a key — first bring the split store up to date
//          from the shared keyring. Throttled, so a call in a SwiftUI `body` costs nothing extra.
//
// After that every existing read path sees the key, without an app change.
//
// ## Ownership
//
// The split store does not record which account its key is for; the keyring does. The mirror
// records it beside the split store (`<prefix>.encryption.sharedKeyringOwner`) once the two are in
// step, and leans on it in three places:
//
//   * a removal elsewhere propagates. Owner is this user and the shared item has gone: another app
//     removed the key, so this one forgets its copy too, rather than publishing it straight back.
//   * a key for another account is never published as this one's. Owner is someone else: the
//     local key is theirs, so it is replaced from this account's keyring or left alone.
//   * a key from before the mirror (no owner) is published once, as the signed-in account's — the
//     migration that makes an already-imported key reach the other apps.
//
// The owner marker is a Keychain item, not a default, so it survives a reinstall exactly as long
// as the key items it describes do. A default would be wiped with the app and leave a reinstalled
// app holding an "unowned" key it would re-publish over a removal.

enum SharedKeyringMirror {

    /// Why a reconcile is running, which decides who wins a disagreement.
    enum Trigger {
        /// The split store was just written on purpose — a key imported, restored, re-filed. It is
        /// published even over an owner marker, and a re-filed key replaces its old number.
        case explicitWrite
        /// A routine check. The shared keyring is authoritative for a key already in step with it;
        /// an unowned key is merged, and on a disagreement nothing is touched.
        case routine
    }

    /// How long a routine check is good for. Long enough that a `body` re-evaluating does not keep
    /// hitting the Keychain; short enough that a key imported in another app shows up here while
    /// the user is still switching between them.
    static let routineInterval: TimeInterval = 30

    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastChecked: [String: Date] = [:]

    private static var logger: Logger {
        Logger(subsystem: NeutrinoApp.current.logSubsystem, category: "SharedKeyringMirror")
    }

    static var ownerKey: String { NeutrinoApp.current.key("encryption.sharedKeyringOwner") }

    // MARK: - Entry points

    /// A routine check, unless one ran for this account within `routineInterval`.
    static func reconcileIfDue() {
        guard KeychainService.sharesIdentityAcrossApps,
              let userID = AccessToken.currentUserID() else { return }
        lock.lock()
        defer { lock.unlock() }
        if let last = lastChecked[userID], Date().timeIntervalSince(last) < routineInterval { return }
        lastChecked[userID] = Date()
        reconcileLocked(userID: userID, trigger: .routine)
    }

    /// Reconcile now, whatever the throttle says.
    static func reconcile(_ trigger: Trigger) {
        guard KeychainService.sharesIdentityAcrossApps else { return }
        guard let userID = AccessToken.currentUserID() else {
            if trigger == .explicitWrite {
                // The import itself succeeded; it reaches the other apps on the first routine check
                // after sign-in, as an unowned key.
                logger.info("reconcile: no signed-in account; the key stays in this app for now")
            }
            return
        }
        lock.lock()
        defer { lock.unlock() }
        lastChecked[userID] = Date()
        reconcileLocked(userID: userID, trigger: trigger)
    }

    /// Forget every throttle, so the next routine check runs. For a write to the shared keyring
    /// made through `KeyringStore` in this process, which the mirror did not see.
    static func markStale() {
        lock.lock()
        lastChecked.removeAll()
        lock.unlock()
    }

    /// Remove the shared keyring for whichever account this app's key belongs to.
    ///
    /// The other half of `KeyImportService.removeKeys()`. Uses the owner marker when there is no
    /// session, so a removal made while signed out still addresses the right item instead of
    /// leaving the key behind for the next routine check to copy straight back down.
    static func removeShared() {
        guard KeychainService.sharesIdentityAcrossApps else { return }
        lock.lock()
        defer { lock.unlock() }
        let owner = KeychainService.load(forKey: ownerKey)
        for userID in Set([AccessToken.currentUserID(), owner].compactMap { $0 }) {
            KeychainService.delete(forKey: NeutrinoAppConfig.sharedKeyringAccount(forUserID: userID),
                                   scope: .shared)
        }
        KeychainService.delete(forKey: ownerKey)
        lastChecked.removeAll()
        KeyringStore.sharedItemChanged()
        logger.info("removeShared: shared keyring removed")
    }

    // MARK: - Reconcile

    private static func reconcileLocked(userID: String, trigger: Trigger) {
        let local: Keyring?
        switch readLocal(userID: userID) {
        case .unshareable:
            logger.error("reconcile: this app's key is not an X25519 pair; not sharing it")
            return
        case .empty:
            local = nil
        case .keys(let keyring):
            local = keyring
        }

        let shared: Keyring?
        switch readShared(userID: userID) {
        case .unavailable:
            // Unreadable is not absent. Treating it as absent would read as "removed elsewhere"
            // and delete this app's key.
            logger.error("reconcile: shared keyring unreadable; leaving both copies alone")
            return
        case .missing:
            shared = nil
        case .keyring(let keyring):
            shared = keyring
        }

        let owner = KeychainService.load(forKey: ownerKey)

        switch (local, shared) {
        case (nil, nil):
            return

        case (let local?, nil):
            if trigger == .explicitWrite || owner == nil {
                if writeShared(local) {
                    setOwner(userID)
                    logger.info("reconcile: published this app's key (\(local.entries.count, privacy: .public) version(s))")
                }
            } else if owner == userID {
                wipeLocal()
                logger.info("reconcile: key was removed in another app; removed it here too")
            }
            // Owned by another account: not this account's key to publish, and nothing to adopt.

        case (nil, let shared?):
            writeLocal(shared)
            setOwner(userID)
            logger.info("reconcile: adopted the shared key (\(shared.entries.count, privacy: .public) version(s))")

        case (let local?, let shared?):
            let merged: Keyring
            if trigger == .explicitWrite {
                guard let result = preferring(local, over: shared) else {
                    // Two different keys under one version number. One is wrong — a vault unlock
                    // whose version lookup failed files its key as v1 — and nothing here can tell
                    // which, so neither copy loses anything. Dropping the owner marks this app's
                    // key as its own: a routine check will not overwrite it with the shared one.
                    KeychainService.delete(forKey: ownerKey)
                    logger.error("reconcile: imported key and shared key disagree on a version; keeping both")
                    return
                }
                merged = result
            } else if owner == nil {
                guard let union = KeyringStore.merge(shared, with: local) else {
                    logger.error("reconcile: this app's key and the shared key disagree; leaving both alone")
                    return
                }
                merged = union
            } else {
                // In step before (owner is this account) or holding someone else's key: either way
                // the shared keyring is this account's truth.
                merged = shared
            }

            if !sameKeys(merged, shared) { _ = writeShared(merged) }
            if !sameKeys(merged, local) {
                writeLocal(merged)
                logger.info("reconcile: updated this app's key from the shared keyring")
            }
            setOwner(userID)
        }
    }

    /// The union of both, with `local` deciding the number of any key both hold.
    ///
    /// A shared entry holding a secret key that `local` files under another number is dropped:
    /// that is the version repair, and a key filed as v1 by mistake and re-filed as v3 must not
    /// survive in the shared copy as both.
    ///
    /// Nil when the two hold *different* keys under one number. Never resolved by dropping one —
    /// a secret key discarded here may be the only copy on this device of the one that opens a
    /// file.
    static func preferring(_ local: Keyring, over shared: Keyring) -> Keyring? {
        let secrets = Set(local.entries.map(\.secretKey))
        let kept = shared.entries.filter { !secrets.contains($0.secretKey) }
        return KeyringStore.merge(Keyring(userId: local.userId, entries: kept), with: local)
    }

    /// The keyring with exactly one active entry, the highest version.
    static func normalized(_ keyring: Keyring) -> Keyring {
        KeyringStore.merge(keyring, with: keyring) ?? keyring
    }

    /// Same versions, same secret keys, same active version.
    static func sameKeys(_ a: Keyring?, _ b: Keyring?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        func shape(_ k: Keyring) -> [Int: [UInt8]] {
            Dictionary(k.entries.map { ($0.version, $0.secretKey) }, uniquingKeysWith: { x, _ in x })
        }
        return shape(a) == shape(b) && a.active?.version == b.active?.version
    }

    // MARK: - The split store

    enum LocalRead {
        case empty
        case keys(Keyring)
        /// A key whose halves are not an X25519 pair. Never shared, never overwritten.
        case unshareable
    }

    /// This app's split store, as a keyring.
    ///
    /// Every half is checked: the keyring format carries only the secret key and derives the
    /// public one, so a pair that does not derive is a key the shared format cannot represent.
    static func readLocal(userID: String) -> LocalRead {
        guard let publicKey = KeychainService.load(forKey: KeyImportService.publicKeyKeychainKey),
              let privateKey = KeychainService.load(forKey: KeyImportService.privateKeyKeychainKey)
        else { return .empty }
        let activeVersion = KeyImportService.activeKeyVersion()

        guard let active = entry(version: activeVersion, publicKey: publicKey,
                                 privateKey: privateKey, retired: false) else {
            return .unshareable
        }
        var entries = [active]
        for archived in KeyArchive.load() where archived.version != activeVersion {
            guard let retired = entry(version: archived.version, publicKey: archived.publicKey,
                                      privateKey: archived.privateKey, retired: true) else {
                return .unshareable
            }
            entries.append(retired)
        }
        return .keys(normalized(Keyring(userId: userID, entries: entries)))
    }

    private static func entry(version: Int, publicKey: String, privateKey: String,
                              retired: Bool) -> KeyringEntry? {
        guard let secret = Base64URL.decode(privateKey),
              secret.count == KeyringCoder.secretKeyBytes,
              let derived = KeyringCoder.publicKey(fromSecret: secret),
              Base64URL.decode(publicKey) == derived
        else { return nil }
        let now = ISO8601DateFormatter().string(from: Date())
        return KeyringEntry(version: version, publicKey: derived, secretKey: secret,
                            createdAt: now, retiredAt: retired ? now : nil)
    }

    /// Replace the split store with `keyring`: the active entry in the three items, the rest in
    /// the archive. Archive first, so an interrupted write leaves the old active key in place
    /// rather than a new active key with the wrong history.
    private static func writeLocal(_ keyring: Keyring) {
        guard let active = keyring.active else { return }
        let retired = keyring.entries.filter { !$0.isActive }.map {
            StoredKeyPair(version: $0.version,
                          publicKey: Base64URL.encode($0.publicKey),
                          privateKey: Base64URL.encode($0.secretKey))
        }
        KeyArchive.storeLocally(retired)
        KeychainService.save(Base64URL.encode(active.publicKey),
                             forKey: KeyImportService.publicKeyKeychainKey)
        KeychainService.save(Base64URL.encode(active.secretKey),
                             forKey: KeyImportService.privateKeyKeychainKey)
        KeychainService.save(String(active.version),
                             forKey: KeyImportService.keyVersionKeychainKey)
    }

    private static func wipeLocal() {
        KeychainService.delete(forKey: KeyImportService.publicKeyKeychainKey)
        KeychainService.delete(forKey: KeyImportService.privateKeyKeychainKey)
        KeychainService.delete(forKey: KeyImportService.keyVersionKeychainKey)
        KeyArchive.clear()
        KeychainService.delete(forKey: ownerKey)
    }

    private static func setOwner(_ userID: String) {
        guard KeychainService.load(forKey: ownerKey) != userID else { return }
        KeychainService.save(userID, forKey: ownerKey)
    }

    // MARK: - The shared keyring

    enum SharedRead {
        case missing
        case keyring(Keyring)
        /// Present but unreadable, undecodable, or for a different account.
        case unavailable
    }

    static func readShared(userID: String) -> SharedRead {
        let account = NeutrinoAppConfig.sharedKeyringAccount(forUserID: userID)
        switch KeychainService.exists(forKey: account, scope: .shared) {
        case nil:   return .unavailable
        case false: return .missing
        case true:  break
        }
        guard let json = KeychainService.load(forKey: account, scope: .shared),
              let data = json.data(using: .utf8),
              let keyring = try? KeyringCoder.decodeJSON(data),
              keyring.userId == userID
        else { return .unavailable }
        return .keyring(keyring)
    }

    private static func writeShared(_ keyring: Keyring) -> Bool {
        guard let data = try? KeyringCoder.encodeJSON(keyring),
              let json = String(data: data, encoding: .utf8) else { return false }
        let ok = KeychainService.save(json,
                                      forKey: NeutrinoAppConfig.sharedKeyringAccount(forUserID: keyring.userId),
                                      scope: .shared)
        if ok {
            KeyringStore.sharedItemChanged()
        } else {
            logger.error("reconcile: shared keyring write failed")
        }
        return ok
    }
}
