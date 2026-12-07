import Foundation
import os
import Sodium
import NeutrinoCore

/// Who else must be able to open a file uploaded into a folder, and sealing a new file to them.
///
/// `GET /api/v1/drive/folders/{id}/key-recipients` lists everyone apart from the caller whose key a
/// new file's DEK has to be sealed to, so they can open it: a folder link covering the folder
/// (wcherry/neutrino#321), a personal access token's agent (#361), and the folder's owner when the
/// uploader is someone else. Every writing client seals to that whole list after an encrypted
/// upload, as the web does, so it never needs to know what each kind is.
///
/// Best effort, as on the web. The file is already stored and the uploader can open it. A copy that
/// didn't reach a link or an agent shows up in that recipient's `unkeyed-files`, which the owner's
/// web client works through. Failing an upload over it would lose the file to save a convenience.
public enum FolderKeyRecipients {

    public struct Recipient: Decodable, Equatable, Sendable {
        /// The subject the copy is filed under: a user id, `guest:{link}` or `pat:{token}`.
        public let recipientId: String
        /// `owner`, `link` or `agent`. Sealing treats them all alike.
        public let kind: String
        /// Curve25519 public key, base64url.
        public let publicKey: String
        public let keyVersion: Int

        public init(recipientId: String, kind: String, publicKey: String, keyVersion: Int) {
            self.recipientId = recipientId
            self.kind = kind
            self.publicKey = publicKey
            self.keyVersion = keyVersion
        }
    }

    private struct RecipientsResponse: Decodable {
        let recipients: [Recipient]
    }

    private struct ShareBody: Encodable {
        let recipientId: String
        let encryptedFileKey: String
        let keyVersion: Int
    }

    private static var logger: Logger {
        Logger(subsystem: NeutrinoApp.current.logSubsystem, category: "FolderKeyRecipients")
    }

    /// How long a folder's list is reused, so a batch of uploads into one folder asks once.
    static let cacheLifetime: TimeInterval = 60

    private static let cache = RecipientCache()

    /// Sends a request: an app passes its own transport (a test double, a transfer service), or
    /// a `URLSession` through the overloads that take one.
    public typealias Send = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static func send(_ session: URLSession) -> Send {
        { request in try await session.data(for: request) }
    }

    /// The folder's key recipients, from the cache when it was asked within `cacheLifetime`.
    public static func recipients(folderID: String, baseURL: String, token: String,
                                  session: URLSession = .shared) async throws -> [Recipient] {
        try await recipients(folderID: folderID, baseURL: baseURL, token: token, send: send(session))
    }

    /// `recipients(folderID:baseURL:token:session:)` over the caller's own transport.
    public static func recipients(folderID: String, baseURL: String, token: String,
                                  send: Send) async throws -> [Recipient] {
        if let hit = await cache.get(folderID, now: Date()) { return hit }
        guard let url = URL(string: baseURL + "/api/v1/drive/folders/\(folderID)/key-recipients") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await send(request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        let list = try JSONDecoder().decode(RecipientsResponse.self, from: data).recipients
        await cache.put(folderID, list, now: Date())
        return list
    }

    /// Seals a newly uploaded file's DEK to each of its folder's key recipients and files each copy
    /// with `POST /api/v1/drive/files/{id}/key/share`.
    ///
    /// Never throws: a failure is logged and the next recipient is tried. A file at the Drive root
    /// (`folderID` nil) has no recipients to seal to.
    ///
    /// - Returns: how many recipients the key reached.
    @discardableResult
    public static func sealNewFile(fileID: String, dek: Bytes, folderID: String?,
                                   baseURL: String, token: String,
                                   session: URLSession = .shared) async -> Int {
        await sealNewFile(fileID: fileID, dek: dek, folderID: folderID, baseURL: baseURL,
                          token: token, send: send(session))
    }

    /// `sealNewFile(fileID:dek:folderID:baseURL:token:session:)` over the caller's own transport.
    @discardableResult
    public static func sealNewFile(fileID: String, dek: Bytes, folderID: String?,
                                   baseURL: String, token: String, send: Send) async -> Int {
        guard let folderID, !folderID.isEmpty else { return 0 }
        let list: [Recipient]
        do {
            list = try await recipients(folderID: folderID, baseURL: baseURL, token: token,
                                        send: send)
        } catch {
            logger.error("could not list key recipients (non-fatal): \(String(describing: error), privacy: .public)")
            return 0
        }

        var sealed = 0
        for recipient in list {
            do {
                guard let key = Data(base64URLEncoded: recipient.publicKey) else {
                    throw DriveFileCryptoError.encryptionFailed
                }
                let body = ShareBody(
                    recipientId: recipient.recipientId,
                    encryptedFileKey: try DriveFileCrypto.seal(dek: dek, toPublicKey: Bytes(key)),
                    keyVersion: recipient.keyVersion
                )
                guard let url = URL(string: baseURL + "/api/v1/drive/files/\(fileID)/key/share") else {
                    throw URLError(.badURL)
                }
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONEncoder().encode(body)
                let (_, response) = try await send(request)
                guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                    throw URLError(.badServerResponse)
                }
                sealed += 1
            } catch {
                logger.error("could not seal a file key to a \(recipient.kind, privacy: .public) recipient (non-fatal): \(String(describing: error), privacy: .public)")
            }
        }
        return sealed
    }

    /// Forgets every cached list. For tests, and for sign-out.
    public static func clearCache() async {
        await cache.clear()
    }
}

private actor RecipientCache {
    private var entries: [String: (at: Date, list: [FolderKeyRecipients.Recipient])] = [:]

    func get(_ folderID: String, now: Date) -> [FolderKeyRecipients.Recipient]? {
        guard let hit = entries[folderID],
              now.timeIntervalSince(hit.at) < FolderKeyRecipients.cacheLifetime else { return nil }
        return hit.list
    }

    func put(_ folderID: String, _ list: [FolderKeyRecipients.Recipient], now: Date) {
        entries[folderID] = (now, list)
    }

    func clear() {
        entries = [:]
    }
}
