import AppKit
import XCTest
@testable import Search

/// Zoom is the tab's own (Tab.ownZoom), not its site's: it comes back with
/// the tab from the session and from ⇧⌘T, and no other tab takes it.
@MainActor
final class TabZoomTests: XCTestCase {
    override class func setUp() {
        TestWorld.enter()
        super.setUp()
    }

    func testTheSessionBringsBackEachTabsOwnZoom() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let zoomed = "https://zoom-a.example/"
        let plain = "https://zoom-a.example/other"
        let shape = try JSONDecoder().decode(Session.Shape.self, from: JSONSerialization.data(withJSONObject: [
            "tabs": [["url": zoomed, "title": "Zoomed", "zoom": 1.5], ["url": plain, "title": "Plain"]],
            "active": 1,
        ]))
        let browser = makeBrowser()
        defer { browser.closeAll() }
        browser.record.rows[browser.spaceID.uuidString] = shape
        let row = browser.loadRow(browser.spaceID)
        let restored = try XCTUnwrap(row.tabs.first { $0.address?.absoluteString == zoomed })
        XCTAssertEqual(restored.ownZoom, 1.5)
        XCTAssertNil(restored.built, "restoring the zoom must not wake the tab")
        XCTAssertNil(try XCTUnwrap(row.tabs.first { $0.address?.absoluteString == plain }).ownZoom,
                     "the other tab of the same site keeps the size in Settings")
    }

    func testAnOlderSessionHasNoZoomAndAZoomRoundTrips() throws {
        let legacy = try JSONDecoder().decode(Session.Entry.self, from: JSONSerialization.data(
            withJSONObject: ["url": "https://legacy-zoom.example/", "title": "Legacy"]))
        XCTAssertNil(legacy.zoom)
        let data = try JSONEncoder().encode([legacy])
        let written = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        XCTAssertNil(written[0]["zoom"], "no zoom of its own, nothing written")

        var zoomed = legacy
        zoomed.zoom = 1.25
        let back = try JSONDecoder().decode([Session.Entry].self, from: JSONEncoder().encode([zoomed]))
        XCTAssertEqual(back[0].zoom, 1.25)
    }

    func testAReopenedTabKeepsItsOwnZoom() throws {
        let browser = makeBrowser()
        defer { browser.closeAll() }
        let tabs = browser.tabs
        tabs[1].ownZoom = 1.5
        browser.close(tabs[1])
        browser.reopen()
        XCTAssertEqual(try XCTUnwrap(browser.tabs.first { $0.address == tabs[1].address }).ownZoom, 1.5)

        browser.close(try XCTUnwrap(browser.tabs.first { $0.address == tabs[2].address }))
        browser.reopen()
        XCTAssertNil(try XCTUnwrap(browser.tabs.first { $0.address == tabs[2].address }).ownZoom)
    }

    private func makeBrowser() -> Browser {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let browser = Browser(record: WindowRecord())
        browser.leaveFiles()
        browser.closeAll()
        browser.record.rows = [:]
        browser.parked = [:]
        browser.tabGroups = []
        browser.prefs.usesTabGroups = false
        for number in 1...3 {
            browser.newTab()
            browser.tabs.last?.restore(url: URL(string: "https://zoom-\(number).example/")!, title: "Tab \(number)")
        }
        return browser
    }
}
