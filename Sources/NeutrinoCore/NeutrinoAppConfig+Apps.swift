import Foundation
import Security

// MARK: - The apps

/// The shipped configuration for each Neutrino iOS and macOS app.
///
/// These live in the package rather than in each app so adoption is one line — `NeutrinoApp
/// .configure(.drive)` — and, more importantly, so the namespacing contract is checkable. Six
/// apps writing six prefixes cannot be verified when the prefixes live in six repositories; here
/// a test asserts that no two of them collide.
///
/// **Every value below is load-bearing on an installed device.** The prefixes are what the shipped
/// builds already wrote to the Keychain, so changing one does not renamespace an app — it signs its
/// users out and orphans their imported encryption key.
public extension NeutrinoAppConfig {

    /// The Keychain access group every app declares, holding the identity keyring.
    ///
    /// Spelled once so the six configs cannot drift: two apps naming *almost* the same group is a
    /// device where the key is shared with four apps out of six, which looks like a bug in the
    /// fifth. The entitlement writes it as `$(AppIdentifierPrefix)com.neutrino.shared`; the team
    /// prefix is added at runtime — see `KeychainService.bundleSeedPrefix()`.
    ///
    /// Note what opting in costs Notes: the shared item carries
    /// `NeutrinoAppConfig.sharedKeyringAccessibility` (`AfterFirstUnlock`), not Notes' own stricter
    /// `WhenUnlocked`, because one item has one accessibility and Drive's share extension reads it
    /// on a locked device. Notes' tokens are unaffected. Setting this to nil for Notes is the
    /// supported way to decline that trade; it then keeps a private keyring and imports its own.
    static let sharedIdentityGroup = "com.neutrino.shared"

    /// Development builds talk to a server on the same Mac.
    private static var driveDefaultHost: String {
        #if DEBUG
        return "http://localhost:8080"
        #else
        return "https://www.getneutrino.app"
        #endif
    }

    /// Neutrino Drive. The only app with an extension, hence the only App Group.
    static let drive = NeutrinoAppConfig(
        slug: "drive",
        displayName: "Neutrino Drive",
        contentNoun: "files",
        keychainPrefix: "nd",
        oauthClientID: "neutrino-ios",
        defaultHost: Self.driveDefaultHost,
        appGroupIdentifier: "group.com.neutrino.drive",
        keychainAccessGroup: "com.neutrino.drive.shared",
        sharedKeychainAccessGroup: Self.sharedIdentityGroup,
        // Drive had no register screen; its login is the one that grew 2FA.
        supportsRegistration: true,
        supportsTwoFactor: true
    )

    static let docs = NeutrinoAppConfig(
        slug: "docs",
        displayName: "Neutrino Docs",
        contentNoun: "documents",
        keychainPrefix: "ndoc",
        oauthClientID: "neutrino-docs-ios",
        defaultHost: "https://www.getneutrino.app",
        sharedKeychainAccessGroup: Self.sharedIdentityGroup,
        supportsRegistration: true,
        // Docs' sign-in has never been through a 2FA account. The flow is harmless when the
        // account has no second factor, so this flips on once QA has an enrolled test account.
        supportsTwoFactor: false
    )

    static let sheets = NeutrinoAppConfig(
        slug: "sheets",
        displayName: "Neutrino Sheets",
        contentNoun: "spreadsheets",
        keychainPrefix: "nsheet",
        oauthClientID: "neutrino-sheets-ios",
        defaultHost: "https://www.getneutrino.app",
        sharedKeychainAccessGroup: Self.sharedIdentityGroup,
        supportsRegistration: true,
        supportsTwoFactor: false
    )

    static let notes = NeutrinoAppConfig(
        slug: "notes",
        displayName: "Neutrino Notes",
        contentNoun: "notes",
        keychainPrefix: "nn",
        oauthClientID: "neutrino-notes-ios",
        defaultHost: "https://www.getneutrino.app",
        sharedKeychainAccessGroup: Self.sharedIdentityGroup,
        // Notes shipped with the stricter `WhenUnlocked` and has no background transfer path that
        // needs to read a token on a locked device. Adopting this package must not downgrade it.
        keychainAccessibility: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        supportsRegistration: true,
        supportsTwoFactor: false
    )

    static let photos = NeutrinoAppConfig(
        slug: "photos",
        displayName: "Neutrino Photos",
        contentNoun: "photos",
        keychainPrefix: "nphoto",
        oauthClientID: "neutrino-photos-ios",
        defaultHost: "https://www.getneutrino.app",
        sharedKeychainAccessGroup: Self.sharedIdentityGroup,
        supportsRegistration: true,
        supportsTwoFactor: false,
        // Photos is the only app that shows the signed-in account, and the only one whose sign-in
        // already made this call.
        loadsProfileOnLogin: true
    )

    static let slides = NeutrinoAppConfig(
        slug: "slides",
        displayName: "Neutrino Slides",
        contentNoun: "presentations",
        keychainPrefix: "nslide",
        oauthClientID: "neutrino-slides-ios",
        defaultHost: "https://www.getneutrino.app",
        sharedKeychainAccessGroup: Self.sharedIdentityGroup,
        supportsRegistration: true,
        supportsTwoFactor: false
    )

    /// The OAuth client is seeded by `neutrino/migrations/00135_oauth__*`, not by the original
    /// `00095_oauth__*` that registered the other six.
    static let calendar = NeutrinoAppConfig(
        slug: "calendar",
        displayName: "Neutrino Calendar",
        contentNoun: "events",
        keychainPrefix: "ncal",
        oauthClientID: "neutrino-calendar-ios",
        defaultHost: "https://www.getneutrino.app",
        sharedKeychainAccessGroup: Self.sharedIdentityGroup,
        supportsRegistration: true,
        supportsTwoFactor: false
    )

    /// Every shipped app. Exists so the collision test cannot silently miss one that was added
    /// without being registered.
    static let allApps: [NeutrinoAppConfig] = [
        .drive, .docs, .sheets, .notes, .photos, .slides, .calendar,
    ]

    // MARK: - macOS

    /// Neutrino Drive for macOS (`neutrino_drive_mac_desktop`): the menu-bar app, its `launchd`
    /// sync agent and its File Provider extension.
    ///
    /// Shares `"nd"` with iOS Drive on purpose — it is the same product, and the prefix only has to
    /// keep apart apps that can share one keychain. These two never do: each platform's keychain
    /// is its own, and the iOS app running on Apple silicon gets its own group. Which is why this is
    /// not in `allApps`, whose collision test is about co-installed iOS apps.
    ///
    /// `neutrino-desktop` is shared with the Windows client and is seeded by
    /// `neutrino/migrations/00095_oauth__*`.
    ///
    /// The groups are what the three binaries are signed into (`neutrino_drive.entitlements`). On
    /// macOS the App Group id carries the team prefix itself; the keychain group is bare, like every
    /// other, and `KeychainService` adds the prefix at runtime. There is no cross-app identity group
    /// yet — no other Neutrino Mac app exists to share it with — so the keyring is a private item
    /// the app and the sync agent reach through the Drive group.
    ///
    /// The sign-in screen is the app's own and offers neither registration nor a 2FA code field.
    static let macDrive = NeutrinoAppConfig(
        slug: "drive-macos",
        displayName: "Neutrino Drive",
        contentNoun: "files",
        keychainPrefix: "nd",
        oauthClientID: "neutrino-desktop",
        defaultHost: "https://www.getneutrino.app",
        appGroupIdentifier: "46KWJJ63FU.com.neutrino.drive",
        keychainAccessGroup: "com.neutrino.drive",
        sharedKeychainAccessGroup: nil,
        supportsRegistration: false,
        supportsTwoFactor: false
    )

    /// Neutrino Atlas for macOS (`neutrino_atlas_mac_desktop`): the knowledge base, built on
    /// `neutrino_atlaskit`. Its own prefix, `"natlas"`, and its own OAuth client, seeded by
    /// `neutrino/migrations/00150_oauth__*` together with the iOS app's `neutrino-atlas-ios`.
    ///
    /// One binary with no extension or agent, so it needs neither an App Group nor a keychain
    /// group: its items live in its default group, and nothing else has to read them. Like Drive
    /// on the Mac it doesn't share an identity group yet, so the keyring is restored on this Mac
    /// from the recovery kit or a key file.
    static let macAtlas = NeutrinoAppConfig(
        slug: "atlas-macos",
        displayName: "Neutrino Atlas",
        contentNoun: "pages",
        keychainPrefix: "natlas",
        oauthClientID: "neutrino-atlas-mac",
        defaultHost: "https://www.getneutrino.app",
        sharedKeychainAccessGroup: nil,
        supportsRegistration: false,
        supportsTwoFactor: true
    )

    /// Every shipped macOS app.
    static let desktopApps: [NeutrinoAppConfig] = [.macDrive, .macAtlas]
}
