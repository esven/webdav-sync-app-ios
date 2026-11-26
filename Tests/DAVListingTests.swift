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
