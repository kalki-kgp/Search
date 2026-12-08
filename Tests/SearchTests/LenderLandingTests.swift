import XCTest
@testable import Search

/// Where the signing browser runs a site's passkey request: every address is
/// on the site's own origin, robots.txt first as before, and there is
/// something after it for sites that send robots.txt elsewhere, as AWS's
/// sign-in does (to aws.amazon.com, so its passkey sheet never came up).
@MainActor
final class LenderLandingTests: XCTestCase {
    func testEveryLandingIsOnTheOrigin() {
        let origin = "https://us-west-2.signin.aws.amazon.com"
        let landings = Lender.landings(for: origin)
        XCTAssertGreaterThan(landings.count, 1)
        for landing in landings {
            let url = URL(string: landing)
            XCTAssertEqual(url?.scheme, "https", landing)
            XCTAssertEqual(url?.host, "us-west-2.signin.aws.amazon.com", landing)
        }
    }

    func testRobotsFirstThenSomewhereElseOnTheSite() {
        let landings = Lender.landings(for: "https://github.com")
        XCTAssertEqual(landings.first, "https://github.com/robots.txt")
        XCTAssertTrue(landings.dropFirst().contains("https://github.com/favicon.ico"))
    }

    func testAPortStaysWithTheOrigin() {
        for landing in Lender.landings(for: "https://localhost:8443") {
            XCTAssertEqual(URL(string: landing)?.port, 8443, landing)
        }
    }
}
