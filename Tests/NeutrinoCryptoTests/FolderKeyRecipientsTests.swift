import XCTest
import Sodium
@testable import NeutrinoCrypto
import NeutrinoCore

/// Fan-out after an encrypted upload: the DEK is sealed to every key recipient the server names
/// for the folder (a link, an agent, the owner), and a failure never fails the upload.
final class FolderKeyRecipientsTests: XCTestCase {
    private let sodium = Sodium()
    private var session: URLSession!

    override func setUp() async throws {
        NeutrinoApp.configure(.drive)
        MockURLProtocol.reset()
        session = MockURLProtocol.makeSession()
        await FolderKeyRecipients.clearCache()
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        await FolderKeyRecipients.clearCache()
    }

    private func b64url(_ bytes: Bytes) -> String {
        sodium.utils.bin2base64(bytes, variant: .URLSAFE_NO_PADDING)!
    }

    func testSealsTheDEKToEveryRecipientSoEachCanOpenIt() async throws {
        let agent = sodium.box.keyPair()!
        let link = sodium.box.keyPair()!
        let recipients = """
        {"recipients":[
          {"recipientId":"pat:t1","kind":"agent","publicKey":"\(b64url(agent.publicKey))","keyVersion":1,"folderId":"reports"},
          {"recipientId":"guest:l1","kind":"link","publicKey":"\(b64url(link.publicKey))","keyVersion":1}
        ]}
        """
        MockURLProtocol.route([
            ("/key-recipients", 200, Data(recipients.utf8)),
            ("/key/share", 200, Data("{}".utf8)),
        ])
        let dek = DriveFileCrypto.newDEK()

        let sealed = await FolderKeyRecipients.sealNewFile(
            fileID: "f1", dek: dek, folderID: "sub", baseURL: "https://n.test", token: "tok",
            session: session)

        XCTAssertEqual(sealed, 2)
        let shares = (0..<MockURLProtocol.requestCount).compactMap { i -> (URLRequest, Data)? in
            let r = MockURLProtocol.requests[i]
            return r.url?.path == "/api/v1/drive/files/f1/key/share" ? (r, MockURLProtocol.bodies[i]) : nil
        }
        XCTAssertEqual(shares.count, 2)
        XCTAssertEqual(shares[0].0.httpMethod, "POST")
        XCTAssertEqual(shares[0].0.value(forHTTPHeaderField: "Authorization"), "Bearer tok")

        let body = try JSONSerialization.jsonObject(with: shares[0].1) as! [String: Any]
        XCTAssertEqual(body["recipientId"] as? String, "pat:t1")
        XCTAssertEqual(body["keyVersion"] as? Int, 1)
        let opened = try DriveFileCrypto.openDEK(body["encryptedFileKey"] as! String,
                                                 publicKey: agent.publicKey, secretKey: agent.secretKey)
        XCTAssertEqual(opened, dek)
    }

    func testAFailingRecipientDoesNotStopTheOthers() async throws {
        let a = sodium.box.keyPair()!, b = sodium.box.keyPair()!
        let recipients = """
        {"recipients":[
          {"recipientId":"pat:gone","kind":"agent","publicKey":"\(b64url(a.publicKey))","keyVersion":1},
          {"recipientId":"pat:ok","kind":"agent","publicKey":"\(b64url(b.publicKey))","keyVersion":1}
        ]}
        """
        var shareCount = 0
        MockURLProtocol.handler = { request in
            let path = request.url!.path
            if path.hasSuffix("/key-recipients") {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                        Data(recipients.utf8))
            }
            shareCount += 1
            let status = shareCount == 1 ? 403 : 200
            return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!,
                    Data("{}".utf8))
        }

        let sealed = await FolderKeyRecipients.sealNewFile(
            fileID: "f1", dek: DriveFileCrypto.newDEK(), folderID: "sub",
            baseURL: "https://n.test", token: "tok", session: session)
        XCTAssertEqual(sealed, 1)
    }

    func testNothingIsAskedForAFileAtTheDriveRootAndAnUnreachableServerIsNotFatal() async {
        MockURLProtocol.respond(json: "{}", statusCode: 500)
        let atRoot = await FolderKeyRecipients.sealNewFile(
            fileID: "f1", dek: DriveFileCrypto.newDEK(), folderID: nil,
            baseURL: "https://n.test", token: "tok", session: session)
        XCTAssertEqual(atRoot, 0)
        XCTAssertEqual(MockURLProtocol.requestCount, 0)

        let failed = await FolderKeyRecipients.sealNewFile(
            fileID: "f1", dek: DriveFileCrypto.newDEK(), folderID: "sub",
            baseURL: "https://n.test", token: "tok", session: session)
        XCTAssertEqual(failed, 0)
    }

    func testABatchIntoOneFolderAsksForItsRecipientsOnce() async throws {
        MockURLProtocol.route([("/key-recipients", 200, Data(#"{"recipients":[]}"#.utf8))])
        for id in ["a", "b", "c"] {
            await FolderKeyRecipients.sealNewFile(
                fileID: id, dek: DriveFileCrypto.newDEK(), folderID: "sub",
                baseURL: "https://n.test", token: "tok", session: session)
        }
        XCTAssertEqual(MockURLProtocol.requestCount, 1)
    }
}
