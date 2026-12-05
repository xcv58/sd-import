import AppKit
import ApplicationServices
import QuickLookUI
import SDImportCore
import SwiftUI
import XCTest

@testable import SDImportApp

@MainActor
final class ImportFileBrowserQuickLookTests: XCTestCase {
    func testListPreviewsTheClickedFileWithSpace() throws {
        try assertClickThenSpace(mode: "list")
    }

    func testGridPreviewsTheClickedFileWithSpace() throws {
        try assertClickThenSpace(mode: "grid")
    }

    private func assertClickThenSpace(mode: String) throws {
        let suite = "ImportFileBrowserQuickLookTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(mode, forKey: "SDImport.importPreviewMode")
        defer { defaults.removePersistentDomain(forName: suite) }

        let fixtureDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: fixtureDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fixtureDirectory) }
        let photo = fixtureDirectory.appendingPathComponent("Photo.jpg")
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 3,
            hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        for x in 0..<8 {
            for y in 0..<8 {
                bitmap.setColor(.systemTeal, atX: x, y: y)
            }
        }
        try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:])).write(to: photo)

        let app = NSApplication.shared
        app.finishLaunching()
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 960, height: 560),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.title = suite
        var selection: Int64?
        var previews: [Int64] = []
        let quickLook = ImportQuickLookController()
        let panel = try XCTUnwrap(QLPreviewPanel.shared())
        let initialAlpha = panel.alphaValue
        panel.alphaValue = 0
        defer {
            quickLook.dismiss()
            panel.alphaValue = initialAlpha
        }
        window.contentView = NSHostingView(rootView: BrowserFixture(
            photo: photo,
            didSelect: { selection = $0 },
            showQuickLook: { row in
                previews.append(row.id)
                quickLook.present(row: row, among: [row])
            }
        )
        .defaultAppStorage(defaults)
        .environment(\.accessibilityEnabled, true))
        window.alphaValue = 0
        window.orderBack(nil)
        window.makeKey()
        defer { window.orderOut(nil) }
        window.displayIfNeeded()

        let axApp = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        let review = try XCTUnwrap(waitForValue {
            let windows = self.attribute(kAXWindowsAttribute, of: axApp) as? [AXUIElement] ?? []
            return windows.first { self.fileButton(in: $0, mode: mode) != nil }
        }, "Missing file browser in \(mode) view")
        let item = try XCTUnwrap(fileButton(in: review, mode: mode))
        let point = try clickLocation(of: item, in: window)
        let clickTime = ProcessInfo.processInfo.systemUptime
        for eventType: NSEvent.EventType in [.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: eventType, location: point, modifierFlags: [], timestamp: clickTime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            app.sendEvent(event)
        }
        XCTAssertEqual(waitForValue { selection }, 42, "The click must select the file")
        XCTAssertTrue(previews.isEmpty, "A single click only selects the file")
        let inspectorID = "import.review.file-inspector"
        XCTAssertNil(element(in: review, withID: inspectorID), "Selecting a file must leave File Details closed")
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
            isARepeat: false, keyCode: 49
        ))
        app.sendEvent(event)
        XCTAssertEqual(waitForValue { previews.first }, 42, "Space must preview the selected file")
        XCTAssertEqual(waitForValue { () -> URL? in
            guard panel.isVisible, let item = panel.currentPreviewItem as? NSURL else { return nil }
            return item as URL
        }, photo, "Quick Look must show the clicked photo")

        quickLook.dismiss()
        let detailsButton = try XCTUnwrap(element(in: review, withID: "import.review.file-details"))
        XCTAssertEqual(AXUIElementPerformAction(detailsButton, kAXPressAction as CFString), .success)
        XCTAssertNotNil(waitForValue { element(in: review, withID: inspectorID) })
        XCTAssertEqual(selection, 42, "Showing details must keep the selected file")
    }

    private func element(in element: AXUIElement, withID identifier: String) -> AXUIElement? {
        if attribute(kAXIdentifierAttribute, of: element) as? String == identifier { return element }
        let children = attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] ?? []
        return children.lazy.compactMap { self.element(in: $0, withID: identifier) }.first
    }

    private func waitForValue<Value>(_ find: () -> Value?) -> Value? {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            if let value = find() { return value }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
        } while ContinuousClock.now < deadline
        return nil
    }

    private func fileButton(in element: AXUIElement, mode: String) -> AXUIElement? {
        let hint = attribute(kAXHelpAttribute, of: element) as? String
        let identifier = attribute(kAXIdentifierAttribute, of: element) as? String
        if mode == "grid", identifier == "import.review.grid-item.42" {
            return element
        }
        if mode == "list", identifier == nil, hint == L10n.tr("Press Space for Quick Look") {
            return element
        }
        let children = attribute(kAXChildrenAttribute, of: element) as? [AXUIElement] ?? []
        return children.lazy.compactMap { self.fileButton(in: $0, mode: mode) }.first
    }

    private func clickLocation(of element: AXUIElement, in window: NSWindow) throws -> NSPoint {
        let position = try XCTUnwrap(attribute(kAXPositionAttribute, of: element))
        let dimensions = try XCTUnwrap(attribute(kAXSizeAttribute, of: element))
        var point = CGPoint.zero
        var size = CGSize.zero
        XCTAssertTrue(AXValueGetValue(position as! AXValue, .cgPoint, &point))
        XCTAssertTrue(AXValueGetValue(dimensions as! AXValue, .cgSize, &size))
        return window.convertPoint(fromScreen: CGPoint(
            x: point.x + size.width / 2, y: (NSScreen.screens.first?.frame.maxY ?? 0) - point.y - size.height / 2
        ))
    }

    private func attribute(_ name: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}

private struct BrowserFixture: View {
    @State private var selection = ImportFileBrowser.Selection()
    @State private var showsFileDetails = false
    let photo: URL
    let didSelect: (Int64?) -> Void
    let showQuickLook: (ImportPreviewRow) -> Void

    var body: some View {
        ScrollView {
            LazyVStack {
                ImportFileBrowser(
                    selection: $selection, rows: [row], copyCount: 1,
                    reimportAction: { _ in nil }, showQuickLook: showQuickLook,
                    showsFileDetails: $showsFileDetails
                )
            }
        }
        .inspector(isPresented: $showsFileDetails) {
            ImportFileInspector(row: selection.rowID == row.id ? row : nil,
                                quickLookAction: { showQuickLook(row) }, setReimportSelection: nil)
                .frame(minWidth: 260)
        }
        .onChange(of: selection.rowID) { _, rowID in didSelect(rowID) }
    }

    private var row: ImportPreviewRow {
        ImportPreviewRow(
            id: 42, filename: photo.lastPathComponent, date: "2026-01-01", modificationDateString: "",
            mediaKind: .photo, sourcePath: photo.path, destinationPath: nil, disposition: .copy,
            visualGroupID: nil, visualGroupKind: nil, willCopy: true, size: 12, reimportRequested: false
        )
    }
}
