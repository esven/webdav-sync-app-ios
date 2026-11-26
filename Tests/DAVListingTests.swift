import XCTest
@testable import SyncCore

final class DAVListingTests: XCTestCase {
    func testDecodingAndPropertyStatus() throws {
        let entries = try listing("/share/Files/Sommerk%C3%BCche%20%23.jpg")
        XCTAssertEqual(entries.map(\.path.display), ["Files/Sommerküche #.jpg"])
        XCTAssertEqual(entries.first?.strongTag, "\"live\"")
    }

    func testRejectsForeignAndEscapedPaths() {
        XCTAssertThrowsError(try listing("https://other.test/share/Files/example"))
        XCTAssertThrowsError(try listing("/share/Files/a%2Fb"))
        XCTAssertThrowsError(try listing("/share/Files/../example"))
        XCTAssertThrowsError(try listing("/share/Files/nested/second"))
    }

    func testSelectingNestedFolderPreservesPortUsernameAndCertificate() throws {
        let account = try Account(address: "https://nas.test:5006/Daten%20%231", username: "user",
                                  certificateFingerprint: String(repeating: "a", count: 64))
        let selectedPath = try RelativePath(["Sommerküche", "50% #?"])
        let selected = try account.selecting(selectedPath)
        let previouslyEntered = try Account(address: "https://nas.test:5006/Daten%20%231/Sommerk%C3%BCche/50%25%20%23%3F/",
                                            username: "user")
        XCTAssertEqual(selected.id, previouslyEntered.id)
        XCTAssertEqual(selected.certificateFingerprint, account.certificateFingerprint)
        XCTAssertEqual(account.url(for: selectedPath, collection: true).absoluteString,
                       previouslyEntered.endpoint.absoluteString + "/")
        XCTAssertEqual(try account.selecting(RelativePath()), account)
    }

    private func listing(_ href: String) throws -> [RemoteEntry] {
        let xml = """
        <D:multistatus xmlns:D="DAV:"><D:response>
          <D:href>\(href)</D:href>
          <D:propstat><D:prop><D:getetag>"ignored"</D:getetag></D:prop>
                     <D:status>HTTP/1.1 404 Not Found</D:status></D:propstat>
          <D:propstat><D:prop><D:resourcetype/><D:getetag>"live"</D:getetag></D:prop>
                     <D:status>HTTP/1.1 200 OK</D:status></D:propstat>
        </D:response></D:multistatus>
        """
        return try DAVListing.parse(Data(xml.utf8), requestURL: XCTUnwrap(URL(string: "https://nas.test/share/Files/")),
                                    collection: RelativePath(["Files"]), depth: "1")
    }
}
