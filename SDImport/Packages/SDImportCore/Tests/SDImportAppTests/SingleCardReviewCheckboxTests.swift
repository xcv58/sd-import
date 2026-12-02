import AppKit
import ApplicationServices
import SwiftUI
import XCTest

@testable import SDImportApp

@MainActor
final class SingleCardReviewCheckboxTests: XCTestCase {
    func testPressingUncheckedSupportFilesCheckboxAddsXMLToQueue() async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let fixture = try SingleCardReviewFixture(files: [
            ("Clip.mp4", date), ("Clip.xml", date.addingTimeInterval(300_000))
        ])
        defer { fixture.cleanUp() }
        try await fixture.scan()
        let model = fixture.model
        XCTAssertEqual(model.previewRows.filter(\.willCopy).map(\.filename), ["Clip.mp4"])

        NSApplication.shared.finishLaunching()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 1000),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "SingleCardReviewCheckboxTests-\(UUID().uuidString)"
        window.contentView = NSHostingView(rootView: ImportPreviewView()
            .environmentObject(model)
            .environmentObject(fixture.purchaseManager)
            .environment(\.accessibilityEnabled, true))
        // Keep the test window available to accessibility without showing it or taking focus.
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        window.displayIfNeeded()

        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let review = try XCTUnwrap(waitForElement {
            let windows = attribute(kAXWindowsAttribute, of: app) as? [AXUIElement] ?? []
            return windows.first { attribute(kAXTitleAttribute, of: $0) as? String == window.title }
        }, "The test's review window must be accessible")
        let checkbox = try XCTUnwrap(waitForElement { supportFilesCheckbox(in: review) },
                                    "Missing support-files checkbox in the review")
        XCTAssertEqual(attribute(kAXRoleAttribute, of: checkbox) as? String, kAXCheckBoxRole)
        XCTAssertEqual(attribute(kAXValueAttribute, of: checkbox) as? Int, 0)
        XCTAssertEqual(AXUIElementPerformAction(checkbox, kAXPressAction as CFString), .success)
        let checked = waitForElement {
            guard let updated = supportFilesCheckbox(in: review),
                  attribute(kAXValueAttribute, of: updated) as? Int == 1 else { return nil }
            return updated
        }
        XCTAssertNotNil(checked, "Pressing the support-files checkbox must leave it checked")
        XCTAssertEqual(Set(model.previewRows.filter(\.willCopy).map(\.filename)), ["Clip.mp4", "Clip.xml"])
    }

    private func waitForElement(_ find: () -> AXUIElement?) -> AXUIElement? {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            if let element = find() { return element }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
        } while ContinuousClock.now < deadline
        return nil
    }

    private func supportFilesCheckbox(in element: AXUIElement) -> AXUIElement? {
        if attribute(kAXIdentifierAttribute, of: element) as? String == "import.review.includeSupportFiles" {
            return element
        }
        let children = attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] ?? []
        for child in children {
            if let checkbox = supportFilesCheckbox(in: child) { return checkbox }
        }
        return nil
    }

    private func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}
