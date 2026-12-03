import Foundation
import Sodium

// MARK: - ChunkedStreamDecryptor

extension DriveFileCrypto {

    /// Decrypts a chunked file body — NEB1, or the legacy Photos-chunked shape — from ciphertext
    /// handed over in pieces of any size, as it arrives from the network (neutrino#318).
    ///
    /// ``decrypt(from:to:dek:chunkSize:)`` needs the whole ciphertext on disk first. This is for a
    /// reader that wants plaintext *while* the download is still running, such as a player that
    /// starts a large video before the end of it has arrived. Every chunk is authenticated before
    /// its plaintext is returned, so nothing handed out is unverified; a forged, reordered or
    /// truncated body throws at the first chunk that does not check out, and ``finish()`` throws
    /// if the body stopped short of its final chunk.
    ///
    /// Feed it the body from byte 0, header included, in order. It holds at most one chunk of
    /// ciphertext between calls.
    ///
    /// A v0 body (one push) is not chunked and has nothing to hand out before its single MAC at
    /// the very end, so ``init(head:totalLength:dek:photosChunkSize:)`` returns nil for one.
    public final class ChunkedStreamDecryptor {

        private static let sodium = Sodium()

        /// Which chunked shape the body is.
        public enum Shape: Equatable, Sendable {
            case neb1
            case photosChunked(chunkSize: Int)
        }

        public let shape: Shape
        /// The decrypted length, known before any chunk is read: NEB1 authenticates it in its
        /// header, and a Photos-chunked body's follows from its size and chunk size.
        public let plaintextLength: Int
        /// Plaintext bytes handed out so far.
        public private(set) var plaintextProduced = 0
        /// Whether the final chunk has been read and authenticated.
        public private(set) var isComplete = false

        /// The secretstream, for `alg 0x01` and Photos-chunked bodies; nil for `alg 0x02`, whose
        /// chunks each open alone through `seekableHeader`.
        private let pull: SecretStream.XChaCha20Poly1305.PullStream?
        private let seekableHeader: NEB1Header?
        private let tagBytes: Int
        private let additionalData: Bytes?
        /// Plaintext bytes per chunk (the last may be shorter). A caller that feeds the body a chunk's
        /// worth at a time — `chunkSize + 17` bytes, or `+ 16` for NEB1 `alg 0x02` — gets each chunk
        /// out as soon as it is complete.
        public let chunkSize: Int
        private let chunkCount: Int
        private let totalLength: Int
        /// Header bytes still to come past: it was read at init, so it is dropped from the stream.
        private var headerToSkip: Int
        /// Ciphertext bytes received so far, header included.
        private var received = 0
        /// Received but not yet decrypted: never more than one chunk plus the last piece.
        private var pending = Data()
        private var chunkIndex = 0
        private let dek: Bytes

        /// Recognises a chunked body from its first bytes.
        ///
        /// - Parameters:
        ///   - head: the body's first bytes — at least ``DriveFileCrypto/neb1HeaderBytes`` (44) for
        ///     NEB1, at least ``DriveFileCrypto/headerBytes`` (24) for Photos-chunked.
        ///   - totalLength: the whole body's size, which NEB1's header must agree with.
        ///   - photosChunkSize: the chunk size of a body known to be Photos-chunked (from its
        ///     metadata, or from ``isPhotosChunked(prefix:totalLength:dek:)``); nil when it is not.
        /// - Returns: nil for anything that is neither NEB1 nor, when `photosChunkSize` is given, a
        ///   well-formed Photos-chunked body of that size — that is, for a v0 body.
        public init?(head: Bytes, totalLength: Int, dek: Bytes, photosChunkSize: Int? = nil) {
            if head.starts(with: neb1Magic),
               let header = try? NEB1Header(head, totalLength: UInt64(totalLength)),
               header.alg == .seekable {
                self.shape = .neb1
                self.plaintextLength = header.plaintextLength
                self.pull = nil
                self.seekableHeader = header
                self.tagBytes = header.alg.tagBytes
                self.dek = dek
                self.additionalData = nil
                self.chunkSize = header.chunkSize
                self.chunkCount = header.chunkCount
                self.headerToSkip = neb1HeaderBytes
                self.totalLength = totalLength
                return
            }
            if head.starts(with: neb1Magic),
               let header = try? NEB1Header(head, totalLength: UInt64(totalLength)),
               let pull = Self.sodium.secretStream.xchacha20poly1305.initPull(secretKey: dek,
                                                                        header: header.streamHeader) {
                self.shape = .neb1
                self.plaintextLength = header.plaintextLength
                self.pull = pull
                self.seekableHeader = nil
                self.tagBytes = chunkOverheadBytes
                self.dek = dek
                self.additionalData = header.prefix
                self.chunkSize = header.chunkSize
                self.chunkCount = header.chunkCount
                self.headerToSkip = neb1HeaderBytes
                self.totalLength = totalLength
                return
            }
            guard let size = photosChunkSize, (1...neb1MaxChunkSize).contains(size),
                  head.count >= headerBytes,
                  let lengths = Self.photosLengths(totalLength: totalLength, chunkSize: size),
                  let pull = Self.sodium.secretStream.xchacha20poly1305.initPull(
                    secretKey: dek, header: Array(head[0..<headerBytes])) else {
                return nil
            }
            self.shape = .photosChunked(chunkSize: size)
            self.plaintextLength = lengths.plaintext
            self.pull = pull
            self.seekableHeader = nil
            self.tagBytes = chunkOverheadBytes
            self.dek = dek
            self.additionalData = nil
            self.chunkSize = size
            self.chunkCount = lengths.chunks
            self.headerToSkip = headerBytes
            self.totalLength = totalLength
        }

        /// A Photos-chunked body's plaintext length and chunk count, from its size alone: every
        /// chunk but the last is `chunkSize + 17` bytes, and the last is at least 17.
        static func photosLengths(totalLength: Int, chunkSize: Int) -> (plaintext: Int, chunks: Int)? {
            let body = totalLength - headerBytes
            let stride = chunkSize + chunkOverheadBytes
            guard body >= chunkOverheadBytes else { return nil }
            let full = body / stride
            let rest = body % stride
            if rest == 0 { return (full * chunkSize, full) }
            guard rest >= chunkOverheadBytes else { return nil }
            return (full * chunkSize + rest - chunkOverheadBytes, full + 1)
        }

        /// Whether a body with no metadata is Photos-chunked, from its first
        /// `24 + 1 MiB + 17` bytes: a genuine Photos body's first chunk opens as a non-final message,
        /// while a v0 body's cannot — its only tag is at the very end. The same probe
        /// ``decrypt(from:to:dek:chunkSize:)`` makes, for a reader that only has the start.
        public static func isPhotosChunked(prefix: Bytes, totalLength: Int, dek: Bytes) -> Bool {
            let probeLength = headerBytes + photosChunkSize + chunkOverheadBytes
            guard totalLength > probeLength, prefix.count >= probeLength,
                  let probe = Self.sodium.secretStream.xchacha20poly1305.initPull(
                    secretKey: dek, header: Array(prefix[0..<headerBytes])),
                  let (_, tag) = probe.pull(cipherText: Array(prefix[headerBytes..<probeLength])) else {
                return false
            }
            return tag == .MESSAGE
        }

        /// Takes the next ciphertext bytes, in order, and returns whatever plaintext they complete —
        /// zero or more whole chunks, each authenticated. Throws
        /// ``DriveFileCryptoError/decryptionFailed`` for a chunk that does not authenticate, carries
        /// the wrong tag or length, or bytes past the end of the body; after a throw it is spent.
        public func append(_ ciphertext: Data) throws -> Data {
            guard received + ciphertext.count <= totalLength else { throw DriveFileCryptoError.decryptionFailed }
            received += ciphertext.count
            pending.append(ciphertext)

            if headerToSkip > 0 {
                let skip = min(headerToSkip, pending.count)
                pending.removeFirst(skip)
                headerToSkip -= skip
                guard headerToSkip == 0 else { return Data() }
            }

            var out = Data()
            while chunkIndex < chunkCount {
                let want = min(chunkSize, plaintextLength - chunkIndex * chunkSize)
                let need = want + tagBytes
                guard pending.count >= need else { break }
                let cipher = Bytes(pending.prefix(need))
                pending.removeFirst(need)
                let last = chunkIndex == chunkCount - 1
                let plain: Bytes
                if let seekableHeader {
                    guard let opened = try? DriveFileCrypto.openSeekableChunk(
                        cipher, header: seekableHeader, index: chunkIndex, dek: dek) else {
                        chunkIndex = chunkCount
                        throw DriveFileCryptoError.decryptionFailed
                    }
                    plain = opened
                } else {
                    guard let pull, let (opened, tag) = pull.pull(cipherText: cipher, ad: additionalData),
                          opened.count == want,
                          tag == (last ? .FINAL : .MESSAGE) else {
                        chunkIndex = chunkCount
                        throw DriveFileCryptoError.decryptionFailed
                    }
                    plain = opened
                }
                out.append(contentsOf: plain)
                plaintextProduced += plain.count
                chunkIndex += 1
                if last { isComplete = true }
            }
            return out
        }

        /// Throws unless the whole body has been read and its final chunk authenticated — the
        /// check that catches a body cut short.
        public func finish() throws {
            guard isComplete, received == totalLength, pending.isEmpty else {
                throw DriveFileCryptoError.decryptionFailed
            }
        }
    }
}
