import XCTest
@testable import SyncCore

final class SyncPlannerTests: XCTestCase {
    func testFirstSyncAndTwoSidedChanges() {
        XCTAssertEqual(plan(.init(device: "a", nas: nil)), .upload)
        XCTAssertEqual(plan(.init(device: nil, nas: "b")), .download)
        XCTAssertEqual(plan(.init(device: "a", nas: "b")), .conflict)
        let previous = Pair(device: "a", nas: "b")
        XCTAssertEqual(plan(.init(device: "c", nas: "b"), previous), .upload)
        XCTAssertEqual(plan(.init(device: "a", nas: "c"), previous), .download)
        XCTAssertEqual(plan(.init(device: "c", nas: "d"), previous), .conflict)
        XCTAssertEqual(plan(.init(device: "c", nas: "d"), previous, resolution: .nas), .download)
    }

    func testDeletionsAndEdits() {
        let previous = Pair(device: "a", nas: "b")
        XCTAssertEqual(plan(.init(device: nil, nas: "b"), previous), .download)
        XCTAssertEqual(plan(.init(device: "a", nas: nil), previous), .upload)
        XCTAssertEqual(plan(.init(device: nil, nas: "b"), previous, deletes: true), .removeNAS)
        XCTAssertEqual(plan(.init(device: "a", nas: nil), previous, deletes: true), .removeDevice)
        XCTAssertEqual(plan(.init(device: nil, nas: "c"), previous, deletes: true), .conflict)
    }

    func testOneWayAndMatchingContent() {
        XCTAssertEqual(plan(.init(device: nil, nas: "b"), direction: .upload), .unchanged)
        XCTAssertEqual(plan(.init(device: "a", nas: nil), direction: .download), .unchanged)
        let previous = Pair(device: "a", nas: "b")
        XCTAssertEqual(plan(.init(device: "a", nas: "c"), previous, direction: .upload), .conflict)
        XCTAssertEqual(plan(.init(device: "c", nas: "b"), previous, direction: .download), .conflict)
        XCTAssertEqual(SyncPlanner.action(current: .init(device: "a", nas: "b"), previous: nil,
                                        direction: .both, resolution: .ask, propagateDeletions: false,
                                        sameContents: true), .unchanged)
    }

    func testPathAndAccountValidation() throws {
        XCTAssertThrowsError(try RelativePath([".."]))
        XCTAssertThrowsError(try RelativePath(["a/b"]))
        XCTAssertThrowsError(try Account(address: "http://nas/test", username: "user"))
        XCTAssertThrowsError(try Account(address: "https://nas/%2e%2e/test", username: "user"))
        XCTAssertThrowsError(try Account(address: "https://nas/test", username: "user:bad"))
        XCTAssertEqual(try Account(address: "https://NAS:443/Test/", username: "user").endpoint.absoluteString,
                       "https://nas/Test")
    }

    func testCertificateExceptionPreservesAccountIdentityAndHTTPSOrigin() throws {
        let stored = Data(#"{"endpoint":"https://nas.test:5006/share","username":"user"}"#.utf8)
        let existing = try JSONDecoder().decode(Account.self, from: stored)
        XCTAssertNil(existing.certificateFingerprint)
        let approved = try Account(address: existing.endpoint.absoluteString, username: existing.username,
                                   certificateFingerprint: String(repeating: "a", count: 64))
        XCTAssertEqual(approved.id, existing.id)
        XCTAssertEqual(try JSONDecoder().decode(Account.self, from: JSONEncoder().encode(approved)), approved)

        func space(host: String = "NAS.TEST", port: Int = 5006, protocolName: String = "https") -> URLProtectionSpace {
            URLProtectionSpace(host: host, port: port, protocol: protocolName,
                               realm: nil, authenticationMethod: NSURLAuthenticationMethodServerTrust)
        }
        XCTAssertTrue(approved.matchesHTTPS(space()))
        XCTAssertFalse(approved.matchesHTTPS(space(host: "other.test")))
        XCTAssertFalse(approved.matchesHTTPS(space(port: 443)))
        XCTAssertFalse(approved.matchesHTTPS(space(protocolName: "http")))
    }

    private func plan(_ current: Pair, _ previous: Pair? = nil, direction: Direction = .both,
                      resolution: Resolution = .ask, deletes: Bool = false) -> FileAction {
        SyncPlanner.action(current: current, previous: previous, direction: direction,
                           resolution: resolution, propagateDeletions: deletes)
    }
}
