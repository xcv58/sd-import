import AppKit
import ApplicationServices
import SDImportCore
import SwiftUI
import XCTest

@testable import SDImportApp

@MainActor
final class SingleCardReviewCheckboxTests: XCTestCase {
    func testCollapsedInsta360RecordingHasOneCopyCheckbox() async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let firstLens = "VID_20231114_221320_00_001.insv"
        let otherLens = "VID_20231114_221320_10_001.insv"
        let fixture = try SingleCardReviewFixture(files: [(firstLens, date), (otherLens, date)])
        defer { fixture.cleanUp() }
        try await fixture.scan()
        let model = fixture.model
        let first = try XCTUnwrap(model.previewRows.first { $0.filename == firstLens })
        let other = try XCTUnwrap(model.previewRows.first { $0.filename == otherLens })
        XCTAssertEqual(model.previewTotals.copyFiles, 1)

        let suite = "ImportRecordingCheckbox-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set("list", forKey: "SDImport.importPreviewMode")
        defer { defaults.removePersistentDomain(forName: suite) }
        NSApplication.shared.finishLaunching()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 1000),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = suite
        window.contentView = NSHostingView(rootView: ImportPreviewView()
            .defaultAppStorage(defaults)
            .environmentObject(model)
            .environmentObject(fixture.purchaseManager)
            .environment(\.accessibilityEnabled, true))
        window.alphaValue = 0
        window.orderBack(nil)
        window.makeKey()
        defer { window.orderOut(nil) }
        window.displayIfNeeded()

        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let review = try XCTUnwrap(waitForValue {
            let windows = attribute(kAXWindowsAttribute, of: app) as? [AXUIElement] ?? []
            return windows.first { window in
                find(in: window) {
                    attribute(kAXIdentifierAttribute, of: $0) as? String == "import.review.copy-scope"
                } != nil
            }
        })
        try press(in: review, label: L10n.tr("Choose files"))
        let checkbox = "import.review.choose-file.\(first.id)"
        try press(in: review, identifier: checkbox)
        assertSelectionValue(0, in: review, identifier: checkbox)
        XCTAssertEqual(model.previewRows.filter(\.willCopy).count, 0)
        try press(in: review, identifier: checkbox)
        assertSelectionValue(1, in: review, identifier: checkbox)
        XCTAssertEqual(Set(model.previewRows.filter(\.willCopy).map(\.filename)), [firstLens, otherLens])

        let disclosure = try XCTUnwrap(waitForValue {
            find(in: review) { attribute(kAXRoleAttribute, of: $0) as? String == kAXDisclosureTriangleRole }
        })
        XCTAssertEqual(AXUIElementPerformAction(disclosure, kAXPressAction as CFString), .success)
        XCTAssertNotNil(waitForValue {
            find(in: review) {
                attribute(kAXRoleAttribute, of: $0) as? String == kAXButtonRole
                    && (attribute(kAXDescriptionAttribute, of: $0) as? String)?.contains(otherLens) == true
            }
        })
        XCTAssertNil(find(in: review) {
            attribute(kAXIdentifierAttribute, of: $0) as? String == "import.review.choose-file.\(other.id)"
        })
    }

    func testImportButtonAndStatusAreSeparateAccessibilityElements() async throws {
        let fixture = try SingleCardReviewFixture(files: [("Photo.jpg", Date(timeIntervalSince1970: 1_700_000_000))])
        defer { fixture.cleanUp() }
        try await fixture.scan()

        NSApplication.shared.finishLaunching()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 1000),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "ImportReviewAccessibility-\(UUID().uuidString)"
        window.contentView = NSHostingView(rootView: ImportPreviewView()
            .environmentObject(fixture.model)
            .environmentObject(fixture.purchaseManager)
            .environment(\.accessibilityEnabled, true))
        window.alphaValue = 0
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        window.displayIfNeeded()

        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let review = try XCTUnwrap(waitForValue {
            let windows = attribute(kAXWindowsAttribute, of: app) as? [AXUIElement] ?? []
            return windows.first { attribute(kAXTitleAttribute, of: $0) as? String == window.title }
        })
        let button = try XCTUnwrap(waitForValue {
            find(in: review) {
                attribute(kAXIdentifierAttribute, of: $0) as? String == "import.review.copy"
            }
        })
        XCTAssertEqual(attribute(kAXRoleAttribute, of: button) as? String, kAXButtonRole)
        let labels = [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
            .compactMap { attribute($0, of: button) as? String }
        XCTAssertTrue(labels.contains(L10n.tr("Import 1 File")), "Import should have its own label: \(labels)")
        let status = L10n.tr("Ready to import")
        XCTAssertFalse(labels.contains { $0.contains(status) })
        XCTAssertNotNil(find(in: review) { element in
            [kAXDescriptionAttribute, kAXValueAttribute].contains {
                (attribute($0, of: element) as? String)?.contains(status) == true
            }
        })
        try press(in: review, identifier: "import.review.copy")
        try await fixture.waitForWork()
        XCTAssertEqual(fixture.model.currentImportReceipt?.result.importedFiles, 1)
    }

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
        let review = try XCTUnwrap(waitForValue {
            let windows = attribute(kAXWindowsAttribute, of: app) as? [AXUIElement] ?? []
            return windows.first { attribute(kAXTitleAttribute, of: $0) as? String == window.title }
        }, "The test's review window must be accessible")
        let checkbox = try XCTUnwrap(waitForValue { supportFilesCheckbox(in: review) },
                                    "Missing support-files checkbox in the review")
        XCTAssertEqual(attribute(kAXRoleAttribute, of: checkbox) as? String, kAXCheckBoxRole)
        XCTAssertEqual(attribute(kAXValueAttribute, of: checkbox) as? Int, 0)
        XCTAssertEqual(AXUIElementPerformAction(checkbox, kAXPressAction as CFString), .success)
        let checked: AXUIElement? = waitForValue {
            guard let updated = supportFilesCheckbox(in: review),
                  attribute(kAXValueAttribute, of: updated) as? Int == 1 else { return nil }
            return updated
        }
        XCTAssertNotNil(checked, "Pressing the support-files checkbox must leave it checked")
        XCTAssertEqual(Set(model.previewRows.filter(\.willCopy).map(\.filename)), ["Clip.mp4", "Clip.xml"])
    }

    func testChooseFilesAndCollapseDatesInList() async throws {
        try await assertCopySelection(previewMode: "list")
    }

    func testChooseFilesAndCollapseDatesInGrid() async throws {
        try await assertCopySelection(previewMode: "grid")
    }

    func testOptionalSupportFileSelectionInList() async throws {
        try await assertSupportFileSelection(previewMode: "list")
    }

    func testOptionalSupportFileSelectionInGrid() async throws {
        try await assertSupportFileSelection(previewMode: "grid")
    }

    func testCollapseAllShowsDatesBeyondFirstPage() async throws {
        let older = Date(timeIntervalSince1970: 1_700_000_000)
        let recent = older.addingTimeInterval(300_000)
        let recentFiles = (0..<101).map { ("Recent-\($0).jpg", recent) }
        let fixture = try SingleCardReviewFixture(files: recentFiles + [("Older.jpg", older)])
        defer { fixture.cleanUp() }
        try await fixture.scan()
        let model = fixture.model
        let olderRow = try XCTUnwrap(model.previewRows.first { $0.filename == "Older.jpg" })
        let recentRow = try XCTUnwrap(model.previewRows.first { $0.filename == "Recent-0.jpg" })

        try withCopySelectionReview(fixture, previewMode: "grid") { review in
            try press(in: review, label: L10n.tr("Choose files"))
            let recentDate = "import.review.choose-date.\(recentRow.date)"
            let olderDate = "import.review.choose-date.\(olderRow.date)"
            assertSelectionValue(1, in: review, identifier: recentDate)
            XCTAssertNil(find(in: review, identifier: olderDate))
            try press(in: review, identifier: "import.review.date-disclosure-all")
            assertSelectionValue(1, in: review, identifier: olderDate)
            XCTAssertEqual(model.previewTotals.copyFiles, 102)

            // A whole-date checkbox still controls every file, including files on later pages.
            try press(in: review, identifier: recentDate)
            assertSelectionValue(0, in: review, identifier: recentDate)
            XCTAssertEqual(model.previewRows.filter(\.willCopy).map(\.id), [olderRow.id])
            try press(in: review, identifier: "import.review.date-disclosure.\(olderRow.date)")
            assertSelectionValue(1, in: review, identifier: "import.review.choose-file.\(olderRow.id)")

            let olderTile = "import.review.grid-item.\(olderRow.id)"
            let quickLook = "import.review.quick-look"
            try press(in: review, identifier: olderTile)
            XCTAssertNotNil(waitForValue { () -> Bool? in
                guard let action = find(in: review, identifier: quickLook) else { return nil }
                return attribute(kAXEnabledAttribute, of: action) as? Bool == true ? true : nil
            })
            try press(in: review, identifier: "import.review.date-disclosure.\(recentRow.date)")
            XCTAssertNotNil(waitForValue { () -> Bool? in
                guard find(in: review, identifier: olderTile) == nil,
                      let action = find(in: review, identifier: quickLook),
                      attribute(kAXEnabledAttribute, of: action) as? Bool == false else { return nil }
                return true
            })
            XCTAssertEqual(model.previewRows.filter(\.willCopy).map(\.id), [olderRow.id])
        }
    }

    private func assertSupportFileSelection(previewMode: String) async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let fixture = try SingleCardReviewFixture(files: [
            ("Clip.mp4", date),
            ("Clip.srt", date),
            ("Clip.xml", date.addingTimeInterval(300_000))
        ])
        defer { fixture.cleanUp() }
        try await fixture.scan()
        let model = fixture.model
        model.includesCameraSupportFiles = true
        let video = try XCTUnwrap(model.previewRows.first { $0.filename == "Clip.mp4" })
        let srt = try XCTUnwrap(model.previewRows.first { $0.filename == "Clip.srt" })
        let xml = try XCTUnwrap(model.previewRows.first { $0.filename == "Clip.xml" })
        XCTAssertEqual(video.date, srt.date)
        XCTAssertNotEqual(video.date, xml.date)
        XCTAssertNotNil(video.visualGroupID)
        XCTAssertEqual(video.visualGroupID, xml.visualGroupID)
        XCTAssertEqual(video.visualGroupID, srt.visualGroupID)

        try withCopySelectionReview(fixture, previewMode: previewMode) { review in
            let videoDate = "import.review.choose-date.\(video.date)"
            let xmlDate = "import.review.choose-date.\(xml.date)"
            @MainActor func queuedFiles() -> Set<String> { Set(model.previewRows.filter(\.willCopy).map(\.filename)) }

            try press(in: review, label: L10n.tr("Choose files"))
            XCTAssertEqual(queuedFiles(), ["Clip.mp4", "Clip.srt", "Clip.xml"])
            XCTAssertNotNil(waitForValue {
                find(in: review) { element in
                    guard attribute(kAXRoleAttribute, of: element) as? String == kAXButtonRole,
                          let label = attribute(kAXDescriptionAttribute, of: element) as? String else { return false }
                    return label.contains(xml.filename) && label.contains(video.filename)
                }
            }, "The XML's own preview should identify its associated video")
            try press(in: review, identifier: videoDate)
            XCTAssertEqual(queuedFiles(), ["Clip.xml"])
            assertSelectionValue(1, in: review, identifier: xmlDate)
            try press(in: review, identifier: videoDate)
            XCTAssertEqual(queuedFiles(), ["Clip.mp4", "Clip.srt", "Clip.xml"])
            try press(in: review, identifier: "import.review.choose-file.\(srt.id)")
            XCTAssertEqual(queuedFiles(), ["Clip.mp4", "Clip.xml"])
            try press(in: review, identifier: "import.review.choose-file.\(xml.id)")
            XCTAssertEqual(queuedFiles(), ["Clip.mp4"])
            assertSelectionValue(2, in: review, identifier: videoDate)
            assertSelectionValue(0, in: review, identifier: xmlDate)
        }

        model.importCurrentJob()
        try await fixture.waitForWork()
        let receipt = try XCTUnwrap(model.currentImportReceipt)
        XCTAssertEqual(receipt.files.filter { $0.copyStatus == .copied }.map(\.filename), ["Clip.mp4"])
    }

    private func assertCopySelection(previewMode: String) async throws {
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        let fixture = try SingleCardReviewFixture(files: [
            ("First.jpg", first), ("Second.jpg", first),
            ("Other.jpg", first.addingTimeInterval(300_000)),
            ("Second.dng", first.addingTimeInterval(600_000))
        ])
        defer { fixture.cleanUp() }
        try await fixture.scan()
        let model = fixture.model
        let other = try XCTUnwrap(model.previewRows.first { $0.filename == "Other.jpg" })
        let second = try XCTUnwrap(model.previewRows.first { $0.filename == "Second.jpg" })
        let raw = try XCTUnwrap(model.previewRows.first { $0.filename == "Second.dng" })
        XCTAssertNotEqual(raw.date, second.date)

        try withCopySelectionReview(fixture, previewMode: previewMode) { review in
            try assertPairCopySelection(model: model, in: review, previewMode: previewMode, other: other, second: second, raw: raw)
        }
    }

    private func withCopySelectionReview(
        _ fixture: SingleCardReviewFixture, previewMode: String, perform: (AXUIElement) throws -> Void
    ) throws {
        let suite = "ImportCopySelectionTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(previewMode, forKey: "SDImport.importPreviewMode")
        defer { defaults.removePersistentDomain(forName: suite) }
        NSApplication.shared.finishLaunching()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 1000),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.title = suite
        window.contentView = NSHostingView(rootView: ImportPreviewView()
            .defaultAppStorage(defaults)
            .environmentObject(fixture.model)
            .environmentObject(fixture.purchaseManager)
            .environment(\.accessibilityEnabled, true))
        window.alphaValue = 0
        window.orderBack(nil)
        window.makeKey()
        defer { window.orderOut(nil) }
        window.displayIfNeeded()

        let app = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let review = try XCTUnwrap(waitForValue {
            let windows = attribute(kAXWindowsAttribute, of: app) as? [AXUIElement] ?? []
            return windows.first { window in
                find(in: window) {
                    attribute(kAXIdentifierAttribute, of: $0) as? String == "import.review.copy-scope"
                } != nil
            }
        }, "The \(previewMode) review window must be accessible")
        try perform(review)
    }

    private func assertPairCopySelection(
        model: AppModel, in review: AXUIElement, previewMode: String,
        other: ImportPreviewRow, second: ImportPreviewRow, raw: ImportPreviewRow
    ) throws {
        func assertQueued(_ names: Set<String>, line: UInt = #line) {
            let actual = waitForValue {
                let queued = Set(model.previewRows.filter(\.willCopy).map(\.filename))
                return queued == names ? queued : nil
            }
            XCTAssertEqual(
                actual, names, "Actual queue: \(model.previewRows.filter(\.willCopy).map(\.filename))", line: line
            )
        }

        try press(in: review, label: L10n.tr("Choose files"))
        try press(in: review, identifier: "import.review.date-disclosure-all")
        let otherCheckbox = "import.review.choose-file.\(other.id)"
        let pairCheckbox = "import.review.choose-file.\(second.id)"
        assertSelectionValue(1, in: review, identifier: "import.review.choose-date.\(other.date)")
        XCTAssertNotNil(waitForValue {
            find(in: review, identifier: otherCheckbox) == nil && find(in: review, identifier: pairCheckbox) == nil
                ? true : nil
        }, "Collapse All should hide both dates' file checkboxes")
        assertQueued(["First.jpg", "Second.jpg", "Second.dng", "Other.jpg"])
        try press(in: review, identifier: "import.review.choose-date.\(other.date)")
        assertQueued(["First.jpg", "Second.jpg", "Second.dng"])
        XCTAssertNil(find(in: review) {
            attribute(kAXIdentifierAttribute, of: $0) as? String == "import.review.choose-date.\(raw.date)"
        }, "The date groups must keep the pair together")
        try press(in: review, identifier: "import.review.choose-date.\(second.date)")
        assertQueued([])
        try press(in: review, identifier: "import.review.choose-date.\(second.date)")
        assertQueued(["First.jpg", "Second.jpg", "Second.dng"])
        try press(in: review, identifier: "import.review.date-disclosure.\(other.date)")
        assertSelectionValue(0, in: review, identifier: otherCheckbox)
        XCTAssertNil(find(in: review, identifier: pairCheckbox))
        try press(in: review, identifier: "import.review.date-disclosure.\(other.date)")
        try press(in: review, label: L10n.tr("Expand All"))
        assertSelectionValue(1, in: review, identifier: pairCheckbox)
        assertSelectionValue(0, in: review, identifier: otherCheckbox)
        if previewMode == "list" {
            let group = try XCTUnwrap(waitForValue {
                find(in: review) {
                    attribute(kAXRoleAttribute, of: $0) as? String == kAXDisclosureTriangleRole
                        && (attribute(kAXDescriptionAttribute, of: $0) as? String)?.contains("Second") == true
                }
            }, "The pair must be expandable in List")
            XCTAssertEqual(AXUIElementPerformAction(group, kAXPressAction as CFString), .success)
            XCTAssertNotNil(waitForValue {
                find(in: review) {
                    attribute(kAXRoleAttribute, of: $0) as? String == kAXButtonRole
                        && (attribute(kAXDescriptionAttribute, of: $0) as? String)?.contains(raw.filename) == true
                }
            }, "The expanded RAW row must still be available for preview")
        }
        XCTAssertNil(find(in: review) {
            attribute(kAXIdentifierAttribute, of: $0) as? String == "import.review.choose-file.\(raw.id)"
        }, "The pair must have only one copy checkbox")
        try press(in: review, identifier: "import.review.choose-file.\(second.id)")
        assertQueued(["First.jpg"])
        assertSelectionValue(2, in: review, identifier: "import.review.choose-date.\(second.date)")
        try press(in: review, identifier: otherCheckbox)
        assertQueued(["First.jpg", "Other.jpg"])
        assertSelectionValue(1, in: review, identifier: otherCheckbox)
        try press(in: review, label: L10n.tr("All new files"))
        assertQueued(["First.jpg", "Second.jpg", "Second.dng", "Other.jpg"])
        try press(in: review, label: L10n.tr("Choose files"))
        assertQueued(["First.jpg", "Other.jpg"])
        assertSelectionValue(2, in: review, identifier: "import.review.choose-date.\(second.date)")
        assertSelectionValue(0, in: review, identifier: pairCheckbox)
    }

    private func assertSelectionValue(
        _ expected: Int, in review: AXUIElement, identifier: String, line: UInt = #line
    ) {
        let checkbox = waitForValue {
            find(in: review) {
                attribute(kAXIdentifierAttribute, of: $0) as? String == identifier
                    && attribute(kAXValueAttribute, of: $0) as? Int == expected
            }
        }
        XCTAssertNotNil(checkbox, "Expected checkbox state \(expected) for \(identifier)", line: line)
        if let checkbox {
            XCTAssertEqual(attribute(kAXRoleAttribute, of: checkbox) as? String, kAXCheckBoxRole, line: line)
        }
    }

    private func press(in review: AXUIElement, identifier: String? = nil, label: String? = nil) throws {
        let target = try XCTUnwrap(waitForValue {
            find(in: review) { element in
                if let identifier { return attribute(kAXIdentifierAttribute, of: element) as? String == identifier }
                return attribute(kAXRoleAttribute, of: element) as? String == kAXButtonRole
                    && [kAXTitleAttribute, kAXDescriptionAttribute].contains {
                        attribute($0, of: element) as? String == label
                    }
            }
        }, "Missing \(identifier ?? label ?? "control") in the review window")
        XCTAssertEqual(AXUIElementPerformAction(target, kAXPressAction as CFString), .success)
    }

    private func find(in element: AXUIElement, matching: (AXUIElement) -> Bool) -> AXUIElement? {
        if matching(element) { return element }
        let children = attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] ?? []
        for child in children {
            if let result = find(in: child, matching: matching) { return result }
        }
        return nil
    }

    private func find(in element: AXUIElement, identifier: String) -> AXUIElement? {
        find(in: element) { attribute(kAXIdentifierAttribute, of: $0) as? String == identifier }
    }

    private func waitForValue<Value>(_ find: () -> Value?) -> Value? {
        let deadline = ContinuousClock.now + .seconds(3)
        repeat {
            if let element = find() { return element }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
        } while ContinuousClock.now < deadline
        return nil
    }

    private func supportFilesCheckbox(in element: AXUIElement) -> AXUIElement? {
        find(in: element) {
            attribute(kAXIdentifierAttribute, of: $0) as? String == "import.review.includeSupportFiles"
        }
    }

    private func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}
