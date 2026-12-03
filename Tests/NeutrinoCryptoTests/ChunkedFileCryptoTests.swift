import XCTest
import CryptoKit
import Sodium
@testable import NeutrinoCrypto

/// Chunked file bodies against the platform's canonical vectors.
///
/// `Fixtures/chunked_file_vectors.json` is a copy of
/// `neutrino/web/packages/e2e-crypto/src/__tests__/fixtures/chunked_file_vectors.json`, the only
/// editable one, generated from an independent libsodium implementation
/// (`scripts/sync-chunked-file-vectors.sh` refreshes it). Opening every case here, on the web and in
/// every other client is what keeps them able to read each other's files.
final class ChunkedFileCryptoTests: XCTestCase {

    private struct Vectors: Decodable {
        struct Case: Decodable {
            let name: String
            let shape: String
            let length: Int
            let chunkSize: Int?
            let sha256: String
            let ciphertext: String
        }
        struct Rejected: Decodable {
            let name: String
            let ciphertext: String
            let chunkSize: Int?
            let dek: String?
        }
        let dek: String
        let cases: [Case]
        let rejected: [Rejected]
    }

    private static let vectors: Vectors = {
        let url = Bundle.module.url(forResource: "chunked_file_vectors", withExtension: "json",
                                    subdirectory: "Fixtures")!
        return try! JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }()

    private var dek: Bytes { Bytes(Data(base64Encoded: Self.vectors.dek)!) }
    private func data(_ base64: String) -> Data { Data(base64Encoded: base64)! }
    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private func plaintext(_ length: Int) -> Data {
        Data((0..<length).map { UInt8(truncatingIfNeeded: $0 * 7 + 3) })
    }
    private func temp(_ name: String) -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("chunked-\(UUID().uuidString)-\(name)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: - Vectors

    func testEveryCaseOpens() throws {
        XCTAssertEqual(Self.vectors.cases.count, 16)
        for c in Self.vectors.cases {
            let plain = try DriveFileCrypto.decrypt(data(c.ciphertext), dek: dek, chunkSize: c.chunkSize)
            XCTAssertEqual(plain.count, c.length, c.name)
            XCTAssertEqual(sha256(plain), c.sha256, c.name)
        }
    }

    func testEveryCaseOpensStreamingToDisk() throws {
        for c in Self.vectors.cases {
            let source = temp("in"), destination = temp("out")
            try data(c.ciphertext).write(to: source)
            try DriveFileCrypto.decrypt(from: source, to: destination, dek: dek, chunkSize: c.chunkSize)
            XCTAssertEqual(sha256(try Data(contentsOf: destination)), c.sha256, c.name)
        }
    }

    func testAPhotosBodyOpensWithoutItsMetadata() throws {
        let c = try XCTUnwrap(Self.vectors.cases.first { $0.name == "photos-1mib" })
        XCTAssertEqual(sha256(try DriveFileCrypto.decrypt(data(c.ciphertext), dek: dek)), c.sha256)
        let source = temp("in"), destination = temp("out")
        try data(c.ciphertext).write(to: source)
        try DriveFileCrypto.decrypt(from: source, to: destination, dek: dek)
        XCTAssertEqual(sha256(try Data(contentsOf: destination)), c.sha256)
    }

    func testAPhotosBodyWithoutMetadataStreamsRatherThanLoadingWhole() throws {
        // A body larger than one chunk whose first chunk authenticates as a non-final message is
        // streamed; the same file truncated mid-way still fails, so the probe proves nothing alone.
        let c = try XCTUnwrap(Self.vectors.cases.first { $0.name == "photos-1mib" })
        let full = data(c.ciphertext)
        let source = temp("in"), destination = temp("out")
        try full.prefix(full.count - 3).write(to: source)
        XCTAssertThrowsError(try DriveFileCrypto.decrypt(from: source, to: destination, dek: dek))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testEveryRejectionFailsInMemoryAndStreaming() throws {
        XCTAssertEqual(Self.vectors.rejected.count, 23)
        for r in Self.vectors.rejected {
            let key = r.dek.map { Bytes(Data(base64Encoded: $0)!) } ?? dek
            XCTAssertThrowsError(try DriveFileCrypto.decrypt(data(r.ciphertext), dek: key, chunkSize: r.chunkSize),
                                 r.name)
            XCTAssertThrowsError(try DriveFileCrypto.decrypt(data(r.ciphertext), dek: key), "\(r.name), no metadata")
            let source = temp("in"), destination = temp("out")
            try data(r.ciphertext).write(to: source)
            XCTAssertThrowsError(try DriveFileCrypto.decrypt(from: source, to: destination, dek: key,
                                                             chunkSize: r.chunkSize), "\(r.name), streaming")
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path),
                           "\(r.name): a failed decrypt leaves no partial plaintext behind")
        }
    }

    // MARK: - NEB1 writer

    func testNEB1RoundTripsAtTheBoundarySizes() throws {
        for chunk in [DriveFileCrypto.neb1MinChunkSize, 65_536] {
            for size in [0, 1, chunk - 1, chunk, chunk + 1, 2 * chunk, 2 * chunk + 1] {
                let key = DriveFileCrypto.newDEK()
                let plain = plaintext(size)
                let blob = try DriveFileCrypto.encryptNEB1(plain, dek: key, chunkSize: chunk)
                XCTAssertEqual(blob.count, 44 + size + 17 * max(1, (size + chunk - 1) / chunk))
                XCTAssertTrue(blob.starts(with: DriveFileCrypto.neb1Magic))
                XCTAssertEqual(try DriveFileCrypto.decrypt(blob, dek: key), plain, "\(size) at \(chunk)")
            }
        }
    }

    // MARK: - NEB1 alg 0x02 (seekable)

    func testSeekableRoundTripsAtTheBoundarySizes() throws {
        for chunk in [DriveFileCrypto.neb1MinChunkSize, 65_536] {
            for size in [0, 1, chunk - 1, chunk, chunk + 1, 2 * chunk, 2 * chunk + 1] {
                let key = DriveFileCrypto.newDEK()
                let plain = plaintext(size)
                let blob = try DriveFileCrypto.encryptNEB1(plain, dek: key, chunkSize: chunk, alg: .seekable)
                XCTAssertEqual(blob[blob.startIndex + 5], 0x02)
                XCTAssertEqual(blob.count, 44 + size + 16 * max(1, (size + chunk - 1) / chunk))
                XCTAssertEqual(try DriveFileCrypto.decrypt(blob, dek: key), plain, "\(size) at \(chunk)")
            }
        }
    }

    func testTheSeekableFileWriterMatchesTheInMemoryOne() throws {
        let key = DriveFileCrypto.newDEK()
        let plain = plaintext(3 * 4096 + 5)
        let source = temp("in"), sealed = temp("sealed"), opened = temp("opened")
        try plain.write(to: source)
        let written = try DriveFileCrypto.encryptNEB1(from: source, to: sealed, dek: key, chunkSize: 4096, alg: .seekable)
        XCTAssertEqual(written, 44 + plain.count + 16 * 4)
        try DriveFileCrypto.decrypt(from: sealed, to: opened, dek: key)
        XCTAssertEqual(try Data(contentsOf: opened), plain)
    }

    func testAnySeekableChunkOpensAlone() throws {
        let c = try XCTUnwrap(Self.vectors.cases.first { $0.name == "neb1-seek-multi" })
        let blob = Bytes(data(c.ciphertext))
        let seeker = try XCTUnwrap(DriveFileCrypto.SeekableChunkDecryptor(
            head: Array(blob.prefix(44)), totalLength: blob.count, dek: dek))
        XCTAssertEqual(seeker.chunkCount, 3)
        XCTAssertEqual(seeker.plaintextLength, 10_000)
        XCTAssertEqual(seeker.chunkIndex(containing: 8191), 1)
        XCTAssertEqual(seeker.chunkIndex(containing: 8192), 2)
        let plain = Bytes(plaintext(10_000))
        for index in [2, 0, 1] {
            let range = seeker.byteRange(ofChunk: index)
            XCTAssertEqual(range.lowerBound, 44 + index * (4096 + 16))
            let chunk = try seeker.decrypt(chunk: Array(blob[range]), index: index)
            XCTAssertEqual(chunk, Array(plain[index * 4096..<min(10_000, (index + 1) * 4096)]))
        }
        // A chunk presented at another position does not open.
        XCTAssertThrowsError(try seeker.decrypt(chunk: Array(blob[seeker.byteRange(ofChunk: 0)]), index: 1))
    }

    func testTheSeekerRefusesWhatItCannotSeek() throws {
        let seq = try XCTUnwrap(Self.vectors.cases.first { $0.name == "neb1-multi" })
        let seqBlob = Bytes(data(seq.ciphertext))
        XCTAssertNil(DriveFileCrypto.SeekableChunkDecryptor(head: Array(seqBlob.prefix(44)),
                                                             totalLength: seqBlob.count, dek: dek))
        let seek = try XCTUnwrap(Self.vectors.cases.first { $0.name == "neb1-seek-multi" })
        let seekBlob = Bytes(data(seek.ciphertext))
        XCTAssertNil(DriveFileCrypto.SeekableChunkDecryptor(head: Array(seekBlob.prefix(44)),
                                                             totalLength: seekBlob.count - 16, dek: dek),
                     "a size the header does not describe")
    }

    func testTheWriterPicksSeekableForMediaOnly() {
        XCTAssertEqual(DriveFileCrypto.neb1Alg(forMimeType: "video/mp4"), .seekable)
        XCTAssertEqual(DriveFileCrypto.neb1Alg(forMimeType: "Video/QuickTime"), .seekable)
        XCTAssertEqual(DriveFileCrypto.neb1Alg(forMimeType: "audio/mpeg"), .seekable)
        XCTAssertEqual(DriveFileCrypto.neb1Alg(forMimeType: "image/heic"), .sequential)
        XCTAssertEqual(DriveFileCrypto.neb1Alg(forMimeType: nil), .sequential)
    }

    func testTheStreamingWriterProducesWhatTheWebReads() throws {
        // Same shape and bytes as the in-memory writer, checked by structure (headers are random).
        let key = DriveFileCrypto.newDEK()
        let plain = plaintext(3 * 4096 + 5)
        let source = temp("plain"), encrypted = temp("enc"), decrypted = temp("dec")
        try plain.write(to: source)
        let written = try DriveFileCrypto.encryptNEB1(from: source, to: encrypted, dek: key, chunkSize: 4096)
        let blob = try Data(contentsOf: encrypted)
        XCTAssertEqual(written, blob.count)
        XCTAssertEqual(blob.count, 44 + plain.count + 17 * 4)
        XCTAssertEqual(Array(blob[0..<20]), DriveFileCrypto.neb1Prefix(chunkSize: 4096, plaintextLength: UInt64(plain.count)))
        try DriveFileCrypto.decrypt(from: encrypted, to: decrypted, dek: key)
        XCTAssertEqual(try Data(contentsOf: decrypted), plain)
    }

    func testTheChunkByChunkWriterMatchesTheWholeOne() throws {
        let key = DriveFileCrypto.newDEK()
        let plain = plaintext(10_000)
        var pieces: [Int] = []
        var blob = Data()
        let count = try DriveFileCrypto.encryptNEB1(plain, dek: key, chunkSize: 4096) { bytes in
            pieces.append(bytes.count)
            blob.append(contentsOf: bytes)
        }
        XCTAssertEqual(pieces, [44, 4096 + 17, 4096 + 17, 1808 + 17], "header, then one chunk at a time")
        XCTAssertEqual(count, blob.count)
        XCTAssertEqual(try DriveFileCrypto.decrypt(blob, dek: key), plain)
    }

    func testTheFileSourceChunkByChunkWriterMatches() throws {
        let key = DriveFileCrypto.newDEK()
        let plain = plaintext(10_000)
        let source = temp("plain")
        try plain.write(to: source)
        var pieces: [Int] = []
        var blob = Data()
        let count = try DriveFileCrypto.encryptNEB1(from: source, dek: key, chunkSize: 4096) { bytes in
            pieces.append(bytes.count)
            blob.append(contentsOf: bytes)
        }
        XCTAssertEqual(pieces, [44, 4096 + 17, 4096 + 17, 1808 + 17], "header, then one chunk at a time")
        XCTAssertEqual(count, blob.count)
        XCTAssertEqual(try DriveFileCrypto.decrypt(blob, dek: key), plain)
    }

    func testTheFileSourceWriterRefusesAFileThatShrinksUnderneathIt() throws {
        let key = DriveFileCrypto.newDEK()
        let source = temp("plain")
        try plaintext(10_000).write(to: source)
        var chunks = 0
        XCTAssertThrowsError(try DriveFileCrypto.encryptNEB1(from: source, dek: key, chunkSize: 4096) { _ in
            chunks += 1
            // After the header and the first chunk, cut the file short.
            if chunks == 2 { try FileHandle(forWritingTo: source).truncate(atOffset: 5000) }
        })
    }

    func testTheWriterRefusesAChunkSizeOutsideTheRange() {
        let key = DriveFileCrypto.newDEK()
        XCTAssertThrowsError(try DriveFileCrypto.encryptNEB1(plaintext(10), dek: key, chunkSize: 4095))
        XCTAssertThrowsError(try DriveFileCrypto.encryptNEB1(plaintext(10), dek: key,
                                                             chunkSize: DriveFileCrypto.neb1MaxChunkSize + 1))
    }

    func testATamperedNEB1BlobIsNotRetriedAsAnotherShape() throws {
        let key = DriveFileCrypto.newDEK()
        var blob = try DriveFileCrypto.encryptNEB1(plaintext(10_000), dek: key, chunkSize: 4096)
        blob[blob.count - 1] ^= 0x01
        XCTAssertThrowsError(try DriveFileCrypto.decrypt(blob, dek: key))
        XCTAssertThrowsError(try DriveFileCrypto.decryptNEB1(blob, dek: key)) { error in
            XCTAssertEqual(error as? DriveFileCrypto.ChunkedFailure, .authentication)
        }
    }

    func testAMalformedHeaderIsStructural() throws {
        let key = DriveFileCrypto.newDEK()
        var blob = try DriveFileCrypto.encryptNEB1(plaintext(100), dek: key)
        blob[4] = 0x09
        XCTAssertThrowsError(try DriveFileCrypto.decryptNEB1(blob, dek: key)) { error in
            XCTAssertEqual(error as? DriveFileCrypto.ChunkedFailure, .header)
        }
    }

    func testEveryCaseOpensFromASliceOfALargerBuffer() throws {
        // A body cut out of something bigger — a multipart part, a `dropFirst` — has indices that
        // do not start at 0. Reading it as if they did trapped on NEB1.
        for c in Self.vectors.cases {
            let padded = Data(repeating: 0xEE, count: 7) + data(c.ciphertext) + Data(repeating: 0xEE, count: 3)
            let slice = padded.subdata(in: 0..<padded.count)[7..<(padded.count - 3)]
            XCTAssertNotEqual(slice.startIndex, 0)
            let plain = try DriveFileCrypto.decrypt(slice, dek: dek, chunkSize: c.chunkSize)
            XCTAssertEqual(sha256(plain), c.sha256, c.name)
        }
    }

    func testTheWriterTakesASliceOfALargerBuffer() throws {
        let key = DriveFileCrypto.newDEK()
        let plain = plaintext(10_000)
        let padded = Data(repeating: 0xEE, count: 5) + plain
        let slice = padded.subdata(in: 0..<padded.count)[5...]
        XCTAssertNotEqual(slice.startIndex, 0)
        XCTAssertEqual(try DriveFileCrypto.decrypt(DriveFileCrypto.encryptNEB1(slice, dek: key, chunkSize: 4096),
                                                   dek: key), plain)
        var streamed = Data()
        try DriveFileCrypto.encryptNEB1(slice, dek: key, chunkSize: 4096) { streamed.append(contentsOf: $0) }
        XCTAssertEqual(try DriveFileCrypto.decrypt(streamed, dek: key), plain)
    }

    // MARK: - Incremental reader (ChunkedStreamDecryptor)

    /// Feeds `blob` to a decryptor in pieces of `piece` bytes, returning the plaintext, or nil when
    /// the decryptor does not take the body as chunked.
    private func incremental(_ blob: Data, key: Bytes, chunkSize: Int?, piece: Int) throws -> Data? {
        guard let reader = DriveFileCrypto.ChunkedStreamDecryptor(
            head: Bytes(blob.prefix(DriveFileCrypto.neb1HeaderBytes)), totalLength: blob.count,
            dek: key, photosChunkSize: chunkSize) else { return nil }
        var out = Data()
        var offset = 0
        while offset < blob.count {
            let end = min(blob.count, offset + piece)
            out.append(try reader.append(blob.subdata(in: offset..<end)))
            offset = end
        }
        try reader.finish()
        XCTAssertEqual(reader.plaintextProduced, reader.plaintextLength)
        return out
    }

    func testEveryChunkedCaseOpensIncrementallyWhateverThePieceSize() throws {
        for c in Self.vectors.cases where c.shape != "v0" {
            for piece in [1, 7, 17, 4096, 1 << 20, Int.max / 2] {
                // Byte-at-a-time over a 1 MiB body is a million calls; once is enough to prove it.
                if piece == 1, c.length > 20_000 { continue }
                let plain = try XCTUnwrap(try incremental(data(c.ciphertext), key: dek, chunkSize: c.chunkSize,
                                                          piece: piece), "\(c.name) is chunked")
                XCTAssertEqual(plain.count, c.length, "\(c.name), pieces of \(piece)")
                XCTAssertEqual(sha256(plain), c.sha256, "\(c.name), pieces of \(piece)")
            }
        }
    }

    func testTheIncrementalReaderKnowsTheLengthBeforeAnyChunk() throws {
        for c in Self.vectors.cases where c.shape != "v0" {
            let blob = data(c.ciphertext)
            let reader = try XCTUnwrap(DriveFileCrypto.ChunkedStreamDecryptor(
                head: Bytes(blob.prefix(DriveFileCrypto.neb1HeaderBytes)), totalLength: blob.count,
                dek: dek, photosChunkSize: c.chunkSize), c.name)
            XCTAssertEqual(reader.plaintextLength, c.length, c.name)
            XCTAssertEqual(reader.shape, c.shape.hasPrefix("neb1") ? .neb1 : .photosChunked(chunkSize: c.chunkSize!), c.name)
        }
    }

    func testAV0BodyIsNotTakenAsChunked() throws {
        for c in Self.vectors.cases where c.shape == "v0" {
            let blob = data(c.ciphertext)
            XCTAssertNil(DriveFileCrypto.ChunkedStreamDecryptor(
                head: Bytes(blob.prefix(DriveFileCrypto.neb1HeaderBytes)), totalLength: blob.count, dek: dek),
                c.name)
        }
    }

    func testEveryRejectionFailsIncrementally() throws {
        for r in Self.vectors.rejected {
            let key = r.dek.map { Bytes(Data(base64Encoded: $0)!) } ?? dek
            for piece in [13, 4096] {
                // Refusing the header (nil) or throwing on a chunk or at the end are all failures;
                // handing back the whole plaintext and finishing cleanly is the one wrong answer.
                XCTAssertThrowsError(try {
                    guard try incremental(data(r.ciphertext), key: key, chunkSize: r.chunkSize,
                                          piece: piece) != nil else { throw DriveFileCryptoError.decryptionFailed }
                }(), "\(r.name), pieces of \(piece)")
            }
        }
    }

    func testABodyCutShortDoesNotFinish() throws {
        for name in ["neb1-multi", "photos-multi"] {
            let c = try XCTUnwrap(Self.vectors.cases.first { $0.name == name })
            let blob = data(c.ciphertext)
            let reader = try XCTUnwrap(DriveFileCrypto.ChunkedStreamDecryptor(
                head: Bytes(blob.prefix(DriveFileCrypto.neb1HeaderBytes)), totalLength: blob.count,
                dek: dek, photosChunkSize: c.chunkSize))
            let partial = try reader.append(blob.prefix(blob.count - 5))
            // Only whole, authenticated chunks came out, and the last one is still owed.
            XCTAssertLessThan(partial.count, c.length, name)
            XCTAssertFalse(reader.isComplete, name)
            XCTAssertThrowsError(try reader.finish(), name)
        }
    }

    func testTheIncrementalReaderRefusesBytesPastTheEnd() throws {
        let c = try XCTUnwrap(Self.vectors.cases.first { $0.name == "neb1-single" })
        let blob = data(c.ciphertext)
        let reader = try XCTUnwrap(DriveFileCrypto.ChunkedStreamDecryptor(
            head: Bytes(blob.prefix(DriveFileCrypto.neb1HeaderBytes)), totalLength: blob.count, dek: dek))
        XCTAssertThrowsError(try reader.append(blob + Data([0])))
    }

    func testThePhotosProbeTellsAChunkedBodyFromAV0One() throws {
        let photos = data(try XCTUnwrap(Self.vectors.cases.first { $0.name == "photos-1mib" }).ciphertext)
        XCTAssertTrue(DriveFileCrypto.ChunkedStreamDecryptor.isPhotosChunked(
            prefix: Bytes(photos), totalLength: photos.count, dek: dek))
        // A v0 body of the same size: its first 1 MiB is not a message of its own.
        let v0 = try DriveFileCrypto.encrypt(plaintext(1_048_583), dek: dek)
        XCTAssertFalse(DriveFileCrypto.ChunkedStreamDecryptor.isPhotosChunked(
            prefix: Bytes(v0), totalLength: v0.count, dek: dek))
        // Too short to hold a whole first chunk: not Photos-chunked, as the file reader decides.
        XCTAssertFalse(DriveFileCrypto.ChunkedStreamDecryptor.isPhotosChunked(
            prefix: Bytes(photos.prefix(100)), totalLength: photos.count, dek: dek))
    }

    func testAPhotosBodysLengthFollowsFromItsSize() {
        let lengths = DriveFileCrypto.ChunkedStreamDecryptor.photosLengths
        XCTAssertEqual(lengths(24 + 17, 256)?.plaintext, 0)
        XCTAssertEqual(lengths(24 + 256 + 17, 256)?.chunks, 1)
        XCTAssertEqual(lengths(24 + 2 * (256 + 17) + 100 + 17, 256)?.plaintext, 612)
        // A tail shorter than one chunk's overhead is not a body of this chunk size.
        XCTAssertNil(lengths(24 + 256 + 17 + 10, 256))
        XCTAssertNil(lengths(24 + 3, 256))
    }

    // MARK: - v0 unchanged

    func testV0StillRoundTrips() throws {
        let key = DriveFileCrypto.newDEK()
        for size in [1, 4096, 2 * 1024 * 1024 + 3] {
            let plain = plaintext(size)
            XCTAssertEqual(try DriveFileCrypto.decrypt(DriveFileCrypto.encrypt(plain, dek: key), dek: key), plain)
        }
    }
}
