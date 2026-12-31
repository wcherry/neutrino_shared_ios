import Foundation
import Sodium

/// A file's cover thumbnail, sealed with the file's own key so the server can't see it
/// (`neutrino/agent_docs/sealed-thumbnails.md`): the letters `NTH1`, then what
/// ``DriveFileCrypto/encrypt(_:dek:)`` makes of the image.
public enum SealedThumbnail {

    private static let magic = Data("NTH1".utf8)

    /// Whether `data` is a sealed thumbnail, not a picture anyone can open.
    public static func isSealed(_ data: Data) -> Bool { data.starts(with: magic) }

    public static func seal(_ image: Data, dek: Bytes) throws -> Data {
        try magic + DriveFileCrypto.encrypt(image, dek: dek)
    }

    public static func open(_ sealed: Data, dek: Bytes) throws -> Data {
        guard isSealed(sealed) else { throw DriveFileCryptoError.decryptionFailed }
        return try DriveFileCrypto.decrypt(Data(sealed.dropFirst(magic.count)), dek: dek)
    }

    /// The picture behind a thumbnail response: as it came, or opened with the reader's own copy of
    /// the file's key. The server sends that in headers; an older one is asked for it by `fetchKey`.
    public static func picture(_ data: Data, response: HTTPURLResponse,
                               fetchKey: () async throws -> (sealed: String, keyVersion: Int)?) async throws -> Data {
        guard isSealed(data) else { return data }
        var key = response.value(forHTTPHeaderField: "x-file-key")
            .map { ($0, Int(response.value(forHTTPHeaderField: "x-file-key-version") ?? "") ?? 1) }
        if key == nil { key = try await fetchKey() }
        guard let (sealed, version) = key else { throw DriveFileCryptoError.decryptionFailed }
        return try open(data, dek: KeyImportService.openSealedDEK(sealed, keyVersion: version).dek)
    }
}
