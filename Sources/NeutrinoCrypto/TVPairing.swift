import Foundation
import Sodium
import NeutrinoCore

// MARK: - TVPairing
//
// Setting up a TV from a phone, in one scan (`neutrino/agent_docs/photos-tv.md`). This is the
// phone's half; the TV's is `TvPairing.kt` in neutrino_shared_android, and `tvPairing.ts` in
// neutrino's e2e-crypto package for LG TVs.
//
// `Pairing` needs both devices to scan and a TV has no camera, so only the first code is shown and
// the reply goes back over the local network:
//
//   1. TV     shows { one-time public key, nonce, PKCE challenge, its address }
//   2. phone  scans it, asks the server for an authorization code for that challenge
//   3. phone  seals { server, code, nonce, keyring } to the TV's key and POSTs it to the TV
//   4. TV     opens it, redeems the code, and asks the person there to confirm the account
//
// The keyring never reaches the server. Plain HTTP is enough for step 3: the body opens only with a
// key read off the TV's own screen.
//
// What this half must get right is *who it seals to*. A scanned code is just text and could have been
// made by anybody, so the offer is refused unless it names a TV client this package knows and only
// private IPv4 addresses, which keeps a code from outside the network from collecting the key.

/// What the TV shows.
public struct TVPairingOffer: Codable, Equatable, Sendable {
    public let t: String
    public let v: Int
    /// base64url one-time X25519 public key.
    public let pk: String
    /// base64url nonce, returned only inside the sealed package.
    public let n: String
    /// PKCE S256 challenge; the verifier stays on the TV.
    public let cc: String
    /// The OAuth client the TV signs in as.
    public let cid: String
    /// `ip:port`.
    public let addr: [String]
    /// What the TV calls itself. Shown to the user, and chosen by whoever made the code.
    public let name: String

    public static let type = "neutrino-tv-offer"
}

public enum TVPairingError: LocalizedError, Equatable {
    case notATVCode
    case unknownApp
    case notLocal
    case noKey
    case sealFailed
    case unreachable
    case refused

    public var errorDescription: String? {
        switch self {
        case .notATVCode:
            return "That is not a Neutrino TV code. Open Neutrino Photos on the TV and scan the code it shows."
        case .unknownApp:
            return "That code is for an app this version doesn't know. Update Photos and try again."
        case .notLocal:
            return "That code doesn't point to a TV on your network, so your key was not sent."
        case .noKey:
            return "This phone doesn't have your encryption key. Add it in Settings › Encryption first."
        case .sealFailed:
            return "Couldn't prepare your key for the TV."
        case .unreachable:
            return "Couldn't reach the TV. Check that this phone and the TV are on the same Wi-Fi, that it isn't a guest network, and that Photos is allowed under Settings › Privacy & Security › Local Network."
        case .refused:
            return "The TV didn't accept the reply. Its code may have changed; scan it again."
        }
    }
}

public enum TVPairing {

    /// The clients a phone will hand its key to. Each must exist in the server's `oauth_clients`.
    public static let clientIDs: Set<String> = ["neutrino-photos-tv", "neutrino-photos-lg"]

    static let responseType = "neutrino-tv-response"

    // MARK: Reading the code

    public static func parseOffer(_ raw: String) throws -> TVPairingOffer {
        guard let offer = try? JSONDecoder().decode(TVPairingOffer.self, from: Data(raw.utf8)),
              offer.t == TVPairingOffer.type, offer.v == 1,
              Base64URL.decode(offer.pk)?.count == 32,
              Base64URL.decode(offer.n)?.count == 16,
              Base64URL.decode(offer.cc)?.count == 32
        else { throw TVPairingError.notATVCode }
        guard clientIDs.contains(offer.cid) else { throw TVPairingError.unknownApp }
        guard (1...8).contains(offer.addr.count), offer.addr.allSatisfy(isPrivateEndpoint) else {
            throw TVPairingError.notLocal
        }
        return offer
    }

    /// `a.b.c.d:port` with a private address, spelled exactly that way.
    ///
    /// Parsed by hand rather than by `URL`: anything looser (`10.1:80`, `0x0a.0.0.1`, a hostname, a
    /// userinfo part) is a way to look private here and connect somewhere else.
    static func isPrivateEndpoint(_ endpoint: String) -> Bool {
        let parts = endpoint.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, let port = decimal(parts[1], max: 65535), port > 0 else { return false }
        let octets = parts[0].split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        let ip = octets.compactMap { decimal($0, max: 255) }
        guard ip.count == 4 else { return false }
        switch (ip[0], ip[1]) {
        case (10, _), (192, 168): return true
        case (172, 16...31):      return true
        default:                  return false
        }
    }

    private static func decimal(_ text: Substring, max: Int) -> Int? {
        guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }),
              text.count == 1 || text.first != "0",
              let value = Int(text), value <= max else { return nil }
        return value
    }

    // MARK: Sealing the reply

    private struct Package: Encodable {
        let v = 1
        let n: String
        let server: String
        let code: String
        let keyring: SerializedKeyring
    }

    private struct Response: Encodable {
        let t = TVPairing.responseType
        let v = 1
        let ct: String
    }

    /// The body for `POST /pair`.
    public static func seal(keyring: Keyring, code: String, server: String,
                            to offer: TVPairingOffer) throws -> Data {
        guard let recipient = Base64URL.decode(offer.pk) else { throw TVPairingError.notATVCode }
        var plaintext = [UInt8](try JSONEncoder().encode(
            Package(n: offer.n, server: server, code: code, keyring: KeyringCoder.serialize(keyring))))
        defer { for i in plaintext.indices { plaintext[i] = 0 } }
        guard let sealed = Sodium().box.seal(message: plaintext, recipientPublicKey: recipient) else {
            throw TVPairingError.sealFailed
        }
        return try JSONEncoder().encode(Response(ct: Base64URL.encode(sealed)))
    }

    // MARK: This phone's keys

    /// Every key version this device holds for `userID`, whichever of the two storage models the app
    /// is on (see `Keyring.swift`). The split store first: it is what an app on that model reads, and
    /// one on the keyring model has none.
    @MainActor
    public static func deviceKeyring(forUserID userID: String) throws -> Keyring {
        if case .keys(let keyring) = SharedKeyringMirror.readLocal(userID: userID) { return keyring }
        if let keyring = KeyringStore.shared.load(), keyring.userId == userID { return keyring }
        throw TVPairingError.noKey
    }

    // MARK: Delivery

    /// Posts the sealed reply to the TV, trying each address it gave.
    ///
    /// No redirects: the address was checked, and following one would send the reply somewhere that
    /// was not. No proxy either, since the point is a direct connection.
    public static func deliver(_ body: Data, to offer: TVPairingOffer,
                               configuration: URLSessionConfiguration = .ephemeral) async throws {
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 10
        configuration.connectionProxyDictionary = [:]
        let session = URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var wasRefused = false
        for endpoint in offer.addr where isPrivateEndpoint(endpoint) {
            guard let url = URL(string: "http://\(endpoint)/pair") else { continue }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            do {
                let (_, response) = try await session.upload(for: request, from: body)
                if (response as? HTTPURLResponse)?.statusCode == 204 { return }
                wasRefused = true
            } catch {
                try Task.checkCancellation()
            }
        }
        throw wasRefused ? TVPairingError.refused : TVPairingError.unreachable
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }
}
