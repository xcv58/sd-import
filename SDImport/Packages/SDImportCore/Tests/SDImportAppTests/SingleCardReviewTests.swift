import Foundation
import SDImportCommerce
import SDImportCore
import Testing

@testable import SDImportApp

@MainActor
struct SingleCardReviewTests {
    @Test("Single-card Footage Backup offers support files and copies them only after opt-in",
          arguments: [false, true])
    func optionalCameraSupportFiles(optIn: Bool) async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let card = root.appendingPathComponent("Card", isDirectory: true)
        let destination = root.appendingPathComponent("Library", isDirectory: true)
        try manager.createDirectory(at: card, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        let video = "C0001.MP4"
        let xml = "C0001.XML"
        let orphanProxy = "orphan.lrv"
        for name in [video, xml, orphanProxy] {
            let url = card.appendingPathComponent(name)
            try Data(name.utf8).write(to: url)
            let date = Date(timeIntervalSince1970: name == xml ? 1_700_300_000 : 1_700_000_000)
            try manager.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
        }

        let suite = "SingleCardReviewTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = AppModel(
            purchaseManager: PurchaseManager(distribution: .direct, startsStoreTask: false),
            defaults: defaults, startsBootstrap: false
        )
        model.bootstrap(at: root.appendingPathComponent("State"), startsRuntimeServices: false)
        model.selectSourcePath(card.path)
        model.selectPhotosPath(destination.path)
        model.selectVideosPath(destination.path)
        model.useFolderGrouping(.oneShootFolder)
        model.location = "Trip"
        model.ejectAfterSuccessfulImport = false
        model.scan()
        try await waitForWork(model)
        try #require(model.importUIPhase == .review)
        #expect(model.importMediaSelection == .videosOnly)
        #expect(model.previewSupportFileCount == 1)
        #expect(!model.includesCameraSupportFiles)
        #expect(model.previewRows.filter(\.willCopy).map(\.filename) == [video])
        let videoDate = try #require(model.previewRows.first(where: { $0.filename == video })?.date)
        let xmlDate = try #require(model.previewRows.first(where: { $0.filename == xml })?.date)
        try #require(videoDate != xmlDate)

        if optIn {
            model.includesCameraSupportFiles = true
            #expect(model.includesCameraSupportFiles)
            #expect(model.previewSupportFileCount == 1)
            #expect(model.previewRows.first(where: { $0.filename == xml })?.disposition == .supportFile)
            #expect(model.previewSessions.map(\.date) == [videoDate, xmlDate])
            model.includesCameraSupportFiles = false
            #expect(!model.includesCameraSupportFiles)
            #expect(model.previewRows.filter(\.willCopy).map(\.filename) == [video])
            #expect(model.previewSessions.map(\.date) == [videoDate])
            model.includesCameraSupportFiles = true
        }

        model.importCurrentJob()
        try await waitForWork(model)
        let receipt = try #require(model.currentImportReceipt)
        #expect(receipt.result.failedFiles == 0)
        let copied = receipt.files.filter { $0.copyStatus == .copied }
        let expectedFiles: Set<String> = optIn ? [video, xml] : [video]
        let folderName = optIn ? "\(videoDate) to \(xmlDate) Trip" : "\(videoDate) Trip"
        let folder = destination.appendingPathComponent(folderName, isDirectory: true)
        #expect(Set(copied.map(\.filename)) == expectedFiles)
        #expect(Set(try manager.contentsOfDirectory(atPath: folder.path)) == expectedFiles)
        for file in copied {
            let path = try #require(file.finalDestinationPath)
            let url = URL(fileURLWithPath: path)
            #expect(try Data(contentsOf: url) == Data(file.filename.utf8))
        }
    }

    private func waitForWork(_ model: AppModel) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while model.isWorking, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!model.isWorking)
    }
}
