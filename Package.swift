// swift-tools-version: 5.9
import PackageDescription

// The code every Neutrino iOS app shares: account identity, the OAuth flow, the E2EE key
// lifecycle, and the sign-in screens. The macOS Drive client uses the first three as well.
//
// Two platforms. NeutrinoCore, NeutrinoAuth, NeutrinoCrypto and NeutrinoOOXML build for both;
// NeutrinoUI and NeutrinoPrint are UIKit and iOS-flavoured SwiftUI, so their sources are wrapped in
// `#if os(iOS)` and compile to empty modules on macOS. A platform conditional anywhere in here must
// leave iOS behaviour exactly as it was — seven shipped apps rebuild against this.
//
// Four layers, because they have four different dependency footprints — and one of them has to
// stay linkable from a share extension, which must not pull in SwiftUI:
//
//   NeutrinoCore    Foundation only. Config, Keychain, storage, wire models.
//   NeutrinoAuth    + the OAuth/PKCE flow and device registration.
//   NeutrinoCrypto  + libsodium. The identity keypair and everything sealed to it.
//   NeutrinoUI      + SwiftUI. Login, register, key import, lock screen.
//   NeutrinoOOXML   Foundation + Compression. Zip and XML plumbing, and the `.docx` reader.
//   NeutrinoPrint   UIKit + SwiftUI. Paginating, dressing and printing a document.
//
// NeutrinoOOXML deliberately depends on nothing else here: it is a file format, not a client.
// NeutrinoPrint likewise: printing needs no account and no keys, so it stays out of NeutrinoUI's
// crypto footprint. Each app turns its own document into a `PrintJob`; the pages, header, page
// numbers and print dialog are the same everywhere.
//
// What earns its place in it is the plumbing every OOXML format needs — `Zip/` and `XML/` — which
// is what Sheets links it for and what Slides will link it for. A single app's format mapping does
// not: the `.xlsx` reader and writer live in `neutrino_sheets_ios_mobile` next to the editor that
// is their only caller, because a package six apps rebuild against on save should carry nothing
// only one of them uses. `Docx/` predates that line and is the same question, still open.
let package = Package(
    name: "NeutrinoShared",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "NeutrinoCore",   targets: ["NeutrinoCore"]),
        .library(name: "NeutrinoAuth",   targets: ["NeutrinoAuth"]),
        .library(name: "NeutrinoCrypto", targets: ["NeutrinoCrypto"]),
        .library(name: "NeutrinoUI",     targets: ["NeutrinoUI"]),
        .library(name: "NeutrinoOOXML",  targets: ["NeutrinoOOXML"]),
        .library(name: "NeutrinoPrint",  targets: ["NeutrinoPrint"]),
        // For the UI tests of the apps, never for an app.
        .library(name: "NeutrinoAudit",  targets: ["NeutrinoAudit"]),
    ],
    dependencies: [
        .package(url: "https://github.com/jedisct1/swift-sodium", from: "0.9.1"),
    ],
    targets: [
        // The privacy manifest covers the whole package: every app that links any of it links this.
        .target(name: "NeutrinoCore", resources: [.copy("PrivacyInfo.xcprivacy")]),
        .target(name: "NeutrinoAuth", dependencies: ["NeutrinoCore"]),
        .target(
            name: "NeutrinoCrypto",
            dependencies: [
                "NeutrinoCore",
                "NeutrinoAuth",
                .product(name: "Sodium", package: "swift-sodium"),
                // The C API, for the one call swift-sodium does not wrap: an XChaCha20-Poly1305-IETF
                // encryption under a nonce the caller chooses (NEB1 `alg 0x02`, DriveFileCrypto).
                .product(name: "Clibsodium", package: "swift-sodium"),
            ]
        ),
        .target(name: "NeutrinoUI", dependencies: ["NeutrinoCore", "NeutrinoAuth", "NeutrinoCrypto"]),
        .target(name: "NeutrinoOOXML"),
        .target(name: "NeutrinoPrint"),
        .target(name: "NeutrinoAudit"),

        .testTarget(name: "NeutrinoCoreTests",   dependencies: ["NeutrinoCore"]),
        .testTarget(name: "NeutrinoAuthTests",   dependencies: ["NeutrinoAuth", "NeutrinoCore"]),
        .testTarget(
            name: "NeutrinoCryptoTests",
            dependencies: ["NeutrinoCrypto", "NeutrinoCore"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(name: "NeutrinoOOXMLTests",  dependencies: ["NeutrinoOOXML"]),
        .testTarget(name: "NeutrinoPrintTests",  dependencies: ["NeutrinoPrint"]),
    ]
)
