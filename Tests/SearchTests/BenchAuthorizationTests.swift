import XCTest
@testable import Search

@MainActor
final class BenchAuthorizationTests: XCTestCase {
    func testCommandsNeedTheCurrentToken() throws {
        let token = try XCTUnwrap(Bench.makeToken())
        let next = try XCTUnwrap(Bench.makeToken())

        XCTAssertEqual(token.count, 64)
        XCTAssertNotEqual(token, next)
        // The fork asks no token of the bench; one sent is still checked.
        XCTAssertTrue(Bench.authorized([:], token: token, testing: false))
        XCTAssertFalse(Bench.authorized(["token": 1], token: token, testing: false))
        XCTAssertFalse(Bench.authorized(["token": token], token: next, testing: false))
        XCTAssertFalse(Bench.authorized(["token": token], token: nil, testing: false))
        XCTAssertFalse(Bench.authorized(["token": String(token.dropLast())], token: token, testing: false), "a shorter guess")
        XCTAssertFalse(Bench.authorized(["token": token + "0"], token: token, testing: false), "a longer one")
        XCTAssertTrue(Bench.authorized(["token": token], token: token, testing: false))
    }

    func testTestWorldsNeedNoToken() {
        XCTAssertTrue(Bench.authorized([:], token: nil, testing: true))
    }
}
