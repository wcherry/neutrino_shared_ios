# Share the encryption key across iOS apps that still use the old per-app key storage

**Repo:** `neutrino_shared_ios` (fix) · **Verify in:** `neutrino_docs_ios_mobile`, `neutrino_sheets_ios_mobile` (plus a build of Drive, Photos, Slides, Calendar, Notes and the Mac Drive client)
**Branch:** `feature/shared-keyring-bridge`
**Type:** Bug

## Problem

If you pull the encryption key in one Neutrino iOS app, the other apps on the same device should
find it. They don't.

**Repro**
1. Install Docs, sign in and pull the latest key file.
2. Install Sheets fresh and sign in with the same account.
3. Open any spreadsheet. You get "No encryption key found". Settings › Encryption also says no
   key is present.

## Root cause

`NeutrinoCrypto` has two ways to store the key:

| | Old per-app storage | Shared keyring |
|---|---|---|
| Write | `KeyImportService.storeKeys(_:)` | `KeyImportService.storeKeys(_:userId:)` → `KeyringStore.store` |
| Read | `storedKeys()`, `hasStoredKeys()`, `keyPair(forVersion:)`, `KeyArchive` | `KeyringStore.shared`, `hasStoredKeyring()` |
| Keychain item | `<prefix>.` items, e.g. `ndoc.…`, visible only to that app | `encryption.keyring.<userId>` in `com.neutrino.shared`, visible to every app |

Only some apps have moved to the shared keyring:

| App | Storage it uses |
|---|---|
| Notes | Shared keyring |
| Calendar | Both: it reads the shared keyring first, then its own copy (`AttachmentFiles.swift:49-70`) |
| Drive, Docs, Sheets, Photos, Slides | Old per-app storage only |

Docs stores the key it pulls with `KeyImportService.storeKeys(bundle)`
(`NeutrinoDocs/Services/KeyVaultService.swift:273`), so it lands in `ndoc.*`. Sheets reads
`nsheet.*` (`SheetContentService.swift:575`, `SettingsView.swift:19`) and finds nothing. The
shared keychain group and every app's entitlements are set up correctly. Nothing on the old path
ever writes to the group.

## Fix (Option A): connect the old storage to the shared keyring inside the package

Change only the shared package, so the five apps pick up sharing on their next rebuild with no
app code changes. Moving each app fully onto `KeyringStore` (as Notes did) can still happen later,
one app at a time.

### Writes
1. `KeyImportService.storeKeys(_:)` keeps writing the per-app items, and **also** merges the
   key pair into `KeyringStore.shared` for the signed-in user (`AccessToken.currentUserID()`).
   It keeps the version from `bundle.keyVersion`. `KeyringStore.store` already merges, so it
   doesn't overwrite versions another app wrote.
2. `KeyArchive.store(_:)` (retired key versions, written after `restoreArchivedKeys`) also
   merges those versions into the shared keyring. Without this, a fresh app gets the active key
   but can't open files sealed to an older key version.
3. If no user ID is known yet, the shared write is skipped and logged. The per-app write must
   still succeed; a failed shared write must never fail the import.

### Reads (use the app's own copy first, then the shared keyring)
4. `KeyImportService.storedKeys()`: when the per-app items are missing, return the shared
   keyring's active key pair as a `KeyBundle`, using the same base64url encoding the per-app
   items use.
5. `KeyImportService.activeKeyVersion()`: when the per-app version is missing, use the
   shared keyring's active version.
6. `KeyImportService.keyPair(forVersion:)`: when neither the per-app key nor `KeyArchive` has
   the version, try `KeyringStore.shared.keyPair(forVersion:)` before returning
   `.missingVersion`.
7. `NeutrinoStorage.hasStoredKeys()` (in `NeutrinoCore`): also return true when a shared keyring
   exists **for the signed-in account**. `NeutrinoCore` can't link `NeutrinoCrypto` or
   `NeutrinoAuth`, because the Drive share extension relies on it being Foundation-only. So the
   check is `KeychainService.load(forKey: NeutrinoAppConfig.sharedKeyringAccount(forUserID:), scope: .shared) != nil`,
   with the user ID provided without a new dependency. Options: read the JWT `sub` in Core, or
   let `NeutrinoAuth` register the current user ID with `NeutrinoStorage` when the session
   starts. Pick one in the PR. **Don't** check that `sharedAccounts()` is non-empty: that would
   match a key belonging to a different account signed in on another app.

### Migrating keys already on devices
8. A one-time step on launch (e.g. `KeyImportService.publishSplitStoreToSharedKeyring()`,
   called from the existing post-sign-in path in `NeutrinoUI`/`NeutrinoAuth` so apps need no
   changes): if this app has per-app keys and a user ID, merge them (active key plus `KeyArchive`)
   into the shared keyring. Run it once per install and account, using a `<prefix>.`
   UserDefaults flag. Users who already pulled the key in Docs then get it in Sheets without
   pulling again. On a `.conflict` (a shared keyring with a different identity key), log it and
   leave both copies untouched. Never overwrite.

### Removal and sign-out
9. `KeyImportService.removeKeys()` must also call `KeyringStore.shared.removeKeyringEverywhere()`.
   Otherwise, after "Remove key from this device", the read fallback above would immediately
   find the shared copy, and the button would appear to do nothing. Update the confirmation
   text in the apps' Settings in a follow-up if it doesn't already say the key is removed from
   all Neutrino apps.
10. Sign-out must **not** touch the shared keyring (`KeychainService.delete` scope stays `.app`).

## Out of scope
- Shared sign-in across apps. That needs a backend token exchange and is a separate ticket.
  Sessions stay per-app.
- Moving each app fully onto `KeyringStore`.
- Changing the shared keyring's keychain accessibility (it stays `AfterFirstUnlockThisDeviceOnly`).
- Any change to the key file, keyring or envelope format. This is purely about where the key is
  stored locally, so it is not a wire-format change (CLAUDE.md rule 5 doesn't apply).

## Acceptance criteria
- [ ] Fresh Sheets install, after pulling the key in Docs: opening a spreadsheet works, and
      Settings shows a key is present, with no import prompt.
- [ ] The same in reverse (key pulled in Sheets, then a fresh Docs install).
- [ ] An existing Docs install that pulled its key **before** this change publishes it on its
      first launch after the change. A fresh Sheets install then finds it.
- [ ] A key pulled in Notes (shared-keyring app) is found by Docs and Sheets.
- [ ] Rotated account: Sheets opens a file sealed to an older key version that Docs restored.
- [ ] Two accounts: Docs signed into account A, Sheets signed into account B. Sheets does
      **not** report a key.
- [ ] "Remove key" in Sheets also removes it from Docs. Signing out of Sheets does not.
- [ ] If the shared keychain group is unavailable (entitlement missing), the app keeps working
      exactly as it does today.

## Tests
- `NeutrinoCryptoTests`, using the in-memory keychain backend: a `storeKeys(_:)` write is
  readable through `KeyringStore`; reads fall back to the shared keyring when there are no
  per-app items; `keyPair(forVersion:)` falls back to the shared keyring; `removeKeys()` clears
  both; a different user's keyring is ignored; the migration step runs only once and doesn't
  overwrite on a conflict.
- `NeutrinoCoreTests`: `NeutrinoStorage.hasStoredKeys()` with only a shared keyring present, for
  the matching account and for a different one.
- Run the package tests on **both iOS and macOS** (no macOS CI runners: run them locally and say
  so in the PR).
- Regenerate and build Docs and Sheets against the branch (`xcodegen generate && xcodebuild …`),
  then try the repro on a simulator. Also build Drive (including the share extension, since this
  touches `NeutrinoCore`), Photos, Slides, Calendar, Notes and `neutrino_drive_mac_desktop`.
