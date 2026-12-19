import Foundation
import os
import SDImportCommerce
@testable import SDImportCore
import Testing

@testable import SDImportApp

@MainActor
struct SingleCardReviewTests {
    @Test("Replacing a reviewed source cannot copy or register the replacement under the original fingerprint",
          arguments: [false, true])
    func replacedSourceRequiresRescan(afterPreflight: Bool) async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let pending = OSAllocatedUnfairLock(initialState: Optional<URL>.none)
        let fixture = try SingleCardReviewFixture(files: [("A.jpg", date)], observeCopyProgress: { progress in
            guard progress.currentDestinationPath != nil else { return }
            pending.withLock { url in
                guard let source = url, progress.currentSourcePath == source.path else { return }
                url = nil
                do {
                    try replace(source, with: Data("B.jpg".utf8))
                } catch {
                    Issue.record("Could not replace the source before opening it: \(error)")
                }
            }
        })
        defer { fixture.cleanUp() }
        let model = fixture.model
        try await fixture.scan()
        let jobID = try #require(model.currentSummary?.jobID)
        let row = try #require(model.previewRows.first)
        let original = URL(fileURLWithPath: row.sourcePath)
        let bytes = try Data(contentsOf: original)
        @Sendable func replace(_ source: URL, with data: Data) throws {
            try data.write(to: source, options: .atomic)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        }
        if afterPreflight {
            pending.withLock { $0 = original }
        } else {
            try replace(original, with: Data("B.jpg".utf8))
        }
        model.importCurrentJob(fromCLI: true)
        try await fixture.waitForWork()
        #expect(try Data(contentsOf: original) == Data("B.jpg".utf8))
        #expect(model.importUIPhase == .review)
        #expect(model.needsRescan(jobID))
        #expect(!model.canImportPlannedFiles)
        let rejectedPath = try #require(row.destinationPath)
        #expect(!FileManager.default.fileExists(atPath: rejectedPath))

        try replace(original, with: bytes)
        try await fixture.scan()
        try #require(model.photosPath == fixture.destination.path)
        #expect(model.previewTotals.copyFiles == 1)
        let plannedPath = try #require(model.previewRows.first?.destinationPath)
        try #require(plannedPath.hasPrefix(fixture.destination.path + "/"))
        model.importCurrentJob(fromCLI: true)
        try await fixture.waitForWork()
        #expect(model.currentResult?.importedFiles == 1)
        #expect(try Data(contentsOf: URL(fileURLWithPath: plannedPath)) == bytes)
    }

    @Test("A failed CLI direct write is immediately visible and retryable in History")
    func failedCLIWritePublishesHistory() async throws {
        let fixture = try SingleCardReviewFixture(files: [("A.jpg", Date())], makeCopyEngine: { source in
            CopyEngine(sourceDirectory: source, canRenameExclusively: { _ in false }, writeBytes: { _, _, _ in
                errno = ENOSPC
                return -1
            })
        })
        defer { fixture.cleanUp() }
        let model = fixture.model
        try await fixture.scan()
        let jobID = try #require(model.currentSummary?.jobID)
        model.importCurrentJob(fromCLI: true)
        try await fixture.waitForWork()
        #expect(model.importUIPhase == .failed)
        let job = try #require(model.jobs.first { $0.id == jobID })
        #expect(job.status == .failed)
        #expect(job.fromCLI == true)
        #expect(job.canRetryImport)
        #expect(model.currentImportCounts.failed == job.failedFiles)
    }

    @Test("Idle CLI status keeps the copies committed before cancellation until the next job")
    func cancelledCLIImportKeepsCounts() async throws {
        let fixture = try SingleCardReviewFixture(
            files: [("A.jpg", Date()), ("B.jpg", Date())],
            observeCopyProgress: { progress in
                if progress.importedFiles == 1 && progress.currentSourcePath == nil {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        )
        defer { fixture.cleanUp() }
        let model = fixture.model
        try await fixture.scan()
        let jobID = try #require(model.currentSummary?.jobID)
        model.importCurrentJob(fromCLI: true)
        try await fixture.waitForWork()
        #expect(model.importUIPhase == .cancelled)
        #expect(model.currentResult == nil)
        #expect(model.importProgress == nil)
        let job = try #require(model.jobs.first { $0.id == jobID })
        #expect(job.importedFiles == 1)
        #expect(model.currentImportCounts.copied == job.importedFiles)
        model.importAnotherCard()
        #expect(model.currentImportCounts.copied == 0)
    }

    @Test("Cancelling during the final capacity check keeps a fresh CLI job unstarted")
    func cancelledCapacityCheckDoesNotStartCopying() async throws {
        let cancel = OSAllocatedUnfairLock(initialState: false)
        let fixture = try SingleCardReviewFixture(
            files: [("A.jpg", Date())],
            destinationCapacity: { path in
                if !Thread.isMainThread, cancel.withLock({ $0 }) {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
                return try DestinationSpaceChecker.fileSystemCapacity(for: path)
            }
        )
        defer { fixture.cleanUp() }
        let model = fixture.model
        try await fixture.scan()
        let jobID = try #require(model.currentSummary?.jobID)
        cancel.withLock { $0 = true }
        model.importCurrentJob(fromCLI: true)
        try await fixture.waitForWork()
        let job = try #require(model.jobs.first { $0.id == jobID })
        #expect(model.importUIPhase == .cancelled)
        #expect(job.status == .cancelled)
        #expect(job.fromCLI == true)
        #expect(job.startedAt == nil)
        #expect(job.canRetryImport)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
    }

    @Test("An interrupted recording retry preserves the committed copy and totals", arguments: [false, true])
    func interruptedRecordingRetryFinalizesHistory(replaceOriginal: Bool) async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let lenses = ["VID_20231114_221320_00_001.insv", "VID_20231114_221320_10_001.insv"]
        let skippedSource = OSAllocatedUnfairLock(initialState: Optional<URL>.none)
        let fixture = try SingleCardReviewFixture(
            files: lenses.map { ($0, date) },
            observeCopyProgress: { progress in
                // Interrupt just after a lens commits, before the next file or the final lens check.
                guard progress.status == "copying", progress.copiedBytes > 0,
                      progress.currentSourcePath == nil else { return }
                if let url = skippedSource.withLock({ $0 }) {
                    do {
                        try Data("changed".utf8).write(to: url, options: .atomic)
                    } catch {
                        Issue.record("Could not replace the original lens: \(error)")
                    }
                } else {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        )
        defer { fixture.cleanUp() }
        let model = fixture.model
        model.saveImportDraftAsDefaults()
        try await fixture.scan()
        let first = try #require(model.currentSummary?.jobID)
        model.importCurrentJob(fromCLI: true)
        try await fixture.waitForWork()
        try #require(model.importUIPhase == .cancelled)
        try #require(model.selectedJobFiles.filter { $0.copyStatus == .copied }.count == 1)

        let source = URL(fileURLWithPath: model.cardPath)
        model.rescanSource(startingAt: source.path, recoveringJobID: first) { _ in source }
        try await fixture.waitForWork()
        let retry = try #require(model.currentSummary?.jobID)
        try #require(retry != first)
        try #require(model.previewRows.filter { $0.disposition == .alreadyExists }.count == 1)
        try #require(model.previewRows.filter(\.willCopy).count == 1)
        let paths = model.previewRows.compactMap(\.destinationPath)
        try #require(paths.count == 2 && paths.allSatisfy { $0.hasPrefix(fixture.destination.path + "/") })
        if replaceOriginal {
            let existing = try #require(model.previewRows.first { $0.disposition == .alreadyExists })
            skippedSource.withLock { $0 = URL(fileURLWithPath: existing.sourcePath) }
        }
        model.importCurrentJob(fromCLI: true)
        try await fixture.waitForWork()
        let job = try #require(model.jobs.first { $0.id == retry })
        if replaceOriginal {
            #expect(model.importUIPhase == .review)
            #expect(model.needsRescan(retry))
            #expect(job.status == .importedWithErrors)
        } else {
            #expect(model.importUIPhase == .cancelled)
            #expect(job.status == .cancelled)
        }
        #expect(job.canRetryImport)
        #expect(job.importedFiles == 1)
        #expect(model.currentImportCounts.copied == 1)
        for path in paths {
            let url = URL(fileURLWithPath: path)
            #expect(try Data(contentsOf: url) == Data(url.lastPathComponent.utf8))
        }
    }

    @Test("A manual scan offer expires on unmount even when a replacement has matching identifiers")
    func manualMountOfferExpiresWhenVolumeUnmounts() throws {
        func card() -> MountedVolume {
            MountedVolume(
                id: "/Volumes/Fixture Card", name: "Fixture Card",
                mountURL: URL(fileURLWithPath: "/Volumes/Fixture Card"), volumeUUID: nil,
                isRemovable: true, wholeDiskIdentifier: "disk5"
            )
        }
        let original = card()
        let replacement = card()
        #expect(replacement.isSameMount(as: original))
        #expect(!replacement.hasVerifiedMediaContinuity(with: original))
        let fixture = try SingleCardReviewFixture(files: [])
        defer { fixture.cleanUp() }
        let model = fixture.model

        model.withManualMountOffer(for: original) { isStillOffered in
            #expect(isStillOffered())
            model.invalidateScansAtUnmount(URL(fileURLWithPath: "/Volumes/Other Card"))
            #expect(isStillOffered())
            model.invalidateScansAtUnmount(original.mountURL)
            #expect(!isStillOffered())
        }
        var replacementOffered = false
        model.withManualMountOffer(for: replacement) { replacementOffered = $0() }
        #expect(replacementOffered)
    }

    @Test("Customize Dates follows file choices and restores a hidden folder label")
    func dateEditorFollowsFileSelection() async throws {
        let photoDate = Date(timeIntervalSince1970: 1_700_000_000)
        let videoDate = photoDate.addingTimeInterval(172_800)
        let fixture = try SingleCardReviewFixture(files: [
            ("First.jpg", photoDate), ("Second.jpg", photoDate), ("Clip.mp4", videoDate)
        ], folderGrouping: .byDay)
        defer { fixture.cleanUp() }
        try await fixture.scan()
        let model = fixture.model
        let first = try #require(model.previewRows.first { $0.filename == "First.jpg" })
        let second = try #require(model.previewRows.first { $0.filename == "Second.jpg" })
        let dateIndex = try #require(model.previewSessions.firstIndex { $0.date == first.date })
        model.previewSessions[dateIndex].label = "Portraits"

        model.changeImportFileSelection([first.id], change: .exclude)
        #expect(model.previewSessions.first { $0.date == first.date }?.photoCount == 1)
        #expect(model.previewTotals.copyFiles == 2)
        model.changeImportFileSelection([second.id], change: .exclude)
        #expect(!model.previewSessions.contains { $0.date == first.date })
        #expect(model.previewRows.filter(\.willCopy).map(\.filename) == ["Clip.mp4"])
        #expect(model.previewDestinations.allSatisfy { !$0.path.contains("Portraits") })
        #expect(model.canCustomizeDates)
        let remainingIndex = try #require(model.previewSessions.firstIndex { $0.date != first.date })
        model.previewSessions[remainingIndex].label = "Clips"
        #expect(model.previewRows.first { $0.filename == "Clip.mp4" }?.destinationPath?.contains("Clips") == true)

        model.changeImportFileSelection([second.id], change: .include)
        let restored = try #require(model.previewSessions.first { $0.date == first.date })
        #expect(restored.label == "Portraits")
        #expect(restored.photoCount == 1)
        #expect(model.previewRows.first { $0.id == second.id }?.destinationPath?.contains("Portraits") == true)
    }

    enum DuplicateRemoval: CaseIterable {
        case never, beforeCheckbox, afterCheckbox
    }

    @Test("Editing an unrelated checkbox preserves destination matches and requires review if they disappear",
          arguments: DuplicateRemoval.allCases)
    func preservesDestinationMatchAfterEditingAnotherFile(removal: DuplicateRemoval) async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let fixture = try SingleCardReviewFixture(files: [
            ("Match.jpg", date), ("Keep.jpg", date), ("LeaveOut.jpg", date)
        ], folderGrouping: .byDay)
        defer { fixture.cleanUp() }
        try await fixture.scan()
        let model = fixture.model
        let initial = try #require(model.previewRows.first { $0.filename == "Match.jpg" })
        let existingCopy = URL(fileURLWithPath: try #require(initial.destinationPath))
        let manager = FileManager.default
        try manager.createDirectory(at: existingCopy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.copyItem(at: URL(fileURLWithPath: initial.sourcePath), to: existingCopy)
        try manager.setAttributes([.modificationDate: date], ofItemAtPath: existingCopy.path)
        try await fixture.scan()
        let duplicate = try #require(model.previewRows.first { $0.filename == "Match.jpg" })
        try #require(duplicate.disposition == .alreadyExists)

        let unchecked = try #require(model.previewRows.first { $0.filename == "LeaveOut.jpg" })
        if removal == .beforeCheckbox { try manager.removeItem(at: existingCopy) }
        model.changeImportFileSelection([unchecked.id], change: .exclude)
        if removal != .beforeCheckbox {
            #expect(model.previewRows.first { $0.id == duplicate.id }?.disposition == .alreadyExists)
        }
        #expect(model.previewRows.filter(\.willCopy).map(\.filename) == ["Keep.jpg"])

        if removal == .afterCheckbox { try manager.removeItem(at: existingCopy) }
        model.importCurrentJob()
        try await fixture.waitForWork()
        if removal != .never {
            #expect(model.currentImportReceipt == nil)
            #expect(model.folderAccessFeedback?.text == L10n.tr("The import plan changed. Review it before copying."))
            let missing = try #require(model.previewRows.first { $0.id == duplicate.id })
            #expect(missing.willCopy)
            model.importCurrentJob()
            try await fixture.waitForWork()
            let receipt = try #require(model.currentImportReceipt)
            #expect(Set(receipt.files.filter { $0.copyStatus == .copied }.map(\.filename)) == ["Keep.jpg", "Match.jpg"])
        } else {
            let receipt = try #require(model.currentImportReceipt)
            #expect(receipt.files.filter { $0.copyStatus == .copied }.map(\.filename) == ["Keep.jpg"])
            let skipped = ImportReceiptTotals(files: receipt.files).skippedBreakdown
            #expect(skipped.alreadyPresent == 1)
            #expect(skipped.leftOutBySelection == 1)
        }
    }

    enum SkippedOriginal: CaseIterable {
        case existingDestination, importHistory, userExcluded
    }

    @Test("Recheck changed duplicates but ignore user-excluded originals", arguments: SkippedOriginal.allCases)
    func rechecksSkippedOriginalDuringCopy(_ scenario: SkippedOriginal) async throws {
        let changed = OSAllocatedUnfairLock(initialState: Optional<URL>.none)
        let fixture = try SingleCardReviewFixture(
            files: [("Match.jpg", Date(timeIntervalSince1970: 1_700_000_000))],
            observeCopyProgress: { progress in
                guard progress.currentSourcePath?.hasSuffix("/Keep.jpg") == true else { return }
                changed.withLock { url in
                    guard let original = url else { return }
                    url = nil
                    do {
                        try Data("Other.jpg".utf8).write(to: original, options: .atomic)
                    } catch {
                        Issue.record("Could not replace the duplicate: \(error)")
                    }
                }
            }
        )
        defer { fixture.cleanUp() }
        let model = fixture.model
        try await fixture.scan()
        let match = try #require(model.previewRows.first)
        let original = URL(fileURLWithPath: match.sourcePath)
        let copy = URL(fileURLWithPath: try #require(match.destinationPath))
        try #require(copy.path.hasPrefix(fixture.destination.path + "/"))
        if scenario == .existingDestination {
            try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: original, to: copy)
        } else if scenario == .importHistory {
            model.importCurrentJob()
            try await fixture.waitForWork()
            try #require(model.currentResult?.importedFiles == 1)
        }
        let keep = original.deletingLastPathComponent().appendingPathComponent("Keep.jpg")
        try Data("Keep.jpg".utf8).write(to: keep)
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_700_000_000)],
                                              ofItemAtPath: keep.path)
        try await fixture.scan()
        let jobID = try #require(model.currentSummary?.jobID)
        let duplicate = try #require(model.previewRows.first { $0.filename == "Match.jpg" })
        switch scenario {
        case .existingDestination: try #require(duplicate.disposition == .alreadyExists)
        case .importHistory: try #require(duplicate.disposition == .known(.localLedger))
        case .userExcluded:
            try #require(duplicate.willCopy)
            model.changeImportFileSelection([duplicate.id], change: .exclude)
            try #require(model.previewRows.first { $0.id == duplicate.id }?.isExcludedByFileSelection == true)
        }
        changed.withLock { $0 = original }
        model.importCurrentJob(fromCLI: true)
        try await fixture.waitForWork()
        #expect(try Data(contentsOf: original) == Data("Other.jpg".utf8))
        #expect(model.selectedJobFiles.filter { $0.copyStatus == .copied }.map(\.filename) == ["Keep.jpg"])
        if scenario == .userExcluded {
            #expect(model.currentResult?.importedFiles == 1)
            #expect(!FileManager.default.fileExists(atPath: copy.path))
        } else {
            #expect(try Data(contentsOf: copy) == Data("Match.jpg".utf8))
            #expect(model.importUIPhase == .review)
            #expect(model.needsRescan(jobID))
            #expect(model.currentResult == nil)
        }
    }

    @Test("A verified duplicate that disappears during copy is absent from the receipt")
    func rechecksDestinationMatchDuringCopy() async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let removal = OSAllocatedUnfairLock(initialState: Optional<URL>.none)
        let fixture = try SingleCardReviewFixture(
            files: [("Match.jpg", date), ("Keep.jpg", date), ("LeaveOut.jpg", date)],
            observeCopyProgress: { progress in
                guard progress.currentSourcePath?.hasSuffix("/Keep.jpg") == true else { return }
                removal.withLock { path in
                    guard let existing = path else { return }
                    path = nil
                    do {
                        try FileManager.default.removeItem(at: existing)
                    } catch {
                        Issue.record("Could not remove the previously verified copy: \(error)")
                    }
                }
            }
        )
        defer { fixture.cleanUp() }
        try await fixture.scan()
        let model = fixture.model
        let match = try #require(model.previewRows.first { $0.filename == "Match.jpg" })
        let destination = URL(fileURLWithPath: try #require(match.destinationPath))
        let manager = FileManager.default
        try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try manager.copyItem(atPath: match.sourcePath, toPath: destination.path)
        try manager.setAttributes([.modificationDate: date], ofItemAtPath: destination.path)
        try await fixture.scan()
        try #require(model.previewRows.first { $0.filename == "Match.jpg" }?.disposition == .alreadyExists)
        let unwanted = try #require(model.previewRows.first { $0.filename == "LeaveOut.jpg" })
        model.changeImportFileSelection([unwanted.id], change: .exclude)
        removal.withLock { $0 = destination }

        model.importCurrentJob()
        try await fixture.waitForWork()

        #expect(!manager.fileExists(atPath: destination.path))
        #expect(model.currentImportReceipt == nil)
        #expect(model.folderAccessFeedback?.text == L10n.tr("The import plan changed. Review it before copying."))
        #expect(model.selectedJobFiles.filter { $0.copyStatus == .copied }.map(\.filename) == ["Keep.jpg"])
        #expect(ImportReceiptTotals(files: model.selectedJobFiles).skippedBreakdown.alreadyPresent == 0)
    }

    @Test("An unavailable separate destination blocks only the media it would receive",
          arguments: [false, true])
    func ignoresUnavailableDestinationAfterUncheckingItsFiles(excludesVideo: Bool) async throws {
        let photo = "Photo.jpg"
        let video = "Video.mp4"
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let fixture = try SingleCardReviewFixture(files: [(photo, date), (video, date)], folderGrouping: .byDay)
        defer { fixture.cleanUp() }
        let manager = FileManager.default
        let videos = fixture.destination.appendingPathComponent("Videos", isDirectory: true)
        let photos = fixture.destination.appendingPathComponent("Photos", isDirectory: true)
        for folder in [photos, videos] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let model = fixture.model
        model.selectPhotosPath(photos.path)
        model.selectVideosPath(videos.path)
        try await fixture.scan()
        model.useImportMediaSelection(.photosAndVideos)
        model.useDestinationLayout(.separateMediaFolders)
        try #require(model.canImportPlannedFiles)

        let unusedRoot = excludesVideo ? videos : photos
        let keptRoot = excludesVideo ? photos : videos
        try manager.removeItem(at: unusedRoot)
        try Data("Unavailable folder".utf8).write(to: unusedRoot)
        model.validatePaths()
        #expect(!model.canImportPlannedFiles)

        let excluded = try #require(model.previewRows.first { $0.filename == (excludesVideo ? video : photo) })
        let keptFilename = excludesVideo ? photo : video
        model.changeImportFileSelection([excluded.id], change: .exclude)
        #expect(model.importMediaSelection == .photosAndVideos)
        #expect(model.previewRows.filter(\.willCopy).map(\.filename) == [keptFilename])
        #expect(model.canImportPlannedFiles)
        #expect(model.importReadinessMessage == nil)

        model.importCurrentJob()
        try await fixture.waitForWork()
        let receipt = try #require(model.currentImportReceipt)
        let copied = receipt.files.filter { $0.copyStatus == .copied }
        #expect(copied.map(\.filename) == [keptFilename])
        let copiedPath = try #require(copied.first?.finalDestinationPath)
        #expect(copiedPath.hasPrefix(keptRoot.path + "/"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: copiedPath)) == Data(keptFilename.utf8))
    }

    @Test("Single-card Footage Backup offers support files and copies them only after opt-in",
          arguments: [false, true])
    func optionalCameraSupportFiles(optIn: Bool) async throws {
        let video = "C0001.MP4"
        let xml = "C0001.XML"
        let firstDay = Date(timeIntervalSince1970: 1_700_000_000)
        let fixture = try SingleCardReviewFixture(files: [
            (video, firstDay), (xml, firstDay.addingTimeInterval(300_000)), ("orphan.lrv", firstDay)
        ])
        defer { fixture.cleanUp() }
        let model = fixture.model
        try await fixture.scan()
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
        try await fixture.waitForWork()
        let receipt = try #require(model.currentImportReceipt)
        #expect(receipt.result.failedFiles == 0)
        let copied = receipt.files.filter { $0.copyStatus == .copied }
        let expectedFiles: Set<String> = optIn ? [video, xml] : [video]
        let folderName = optIn ? "\(videoDate) to \(xmlDate) Trip" : "\(videoDate) Trip"
        let folder = fixture.destination.appendingPathComponent(folderName, isDirectory: true)
        #expect(Set(copied.map(\.filename)) == expectedFiles)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) == expectedFiles)
        for file in copied {
            let path = try #require(file.finalDestinationPath)
            let url = URL(fileURLWithPath: path)
            #expect(try Data(contentsOf: url) == Data(file.filename.utf8))
        }
    }

    @Test("A small original JPEG is copied alongside an unrelated video")
    func copiesOriginalJPEGOnMixedCard() async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let fixture = try SingleCardReviewFixture(files: [("DSC_2411.JPG", date), ("CLIP_0001.MP4", date)])
        defer { fixture.cleanUp() }
        let model = fixture.model
        try await fixture.scan()
        #expect(model.importMediaSelection == .photosAndVideos)
        #expect(model.previewSupportFileCount == 0)
        #expect(Set(model.previewRows.filter(\.willCopy).map(\.filename)) == ["DSC_2411.JPG", "CLIP_0001.MP4"])

        model.importCurrentJob()
        try await fixture.waitForWork()

        let receipt = try #require(model.currentImportReceipt)
        #expect(receipt.result.failedFiles == 0)
        #expect(Set(receipt.files.filter { $0.copyStatus == .copied }.map(\.filename)) == ["DSC_2411.JPG", "CLIP_0001.MP4"])
        for file in receipt.files {
            let path = try #require(file.finalDestinationPath)
            #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data(file.filename.utf8))
        }
    }

    @Test("Sony thumbnails copy only when camera support files are included",
          arguments: [false, true], [false, true])
    func sonyThumbnailSupportFiles(optIn: Bool, selectsM4ROOT: Bool) async throws {
        let video = "C0001.MP4"
        let thumbnail = "C0001T01.JPG"
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let fixture = try SingleCardReviewFixture(files: [
            ("PRIVATE/M4ROOT/CLIP/\(video)", date),
            ("PRIVATE/M4ROOT/THMBNL/\(thumbnail)", date)
        ])
        defer { fixture.cleanUp() }
        let model = fixture.model
        if selectsM4ROOT {
            let root = URL(fileURLWithPath: model.cardPath).appendingPathComponent("PRIVATE/M4ROOT")
            model.selectSourcePath(root.path)
        }
        try await fixture.scan()
        #expect(model.importMediaSelection == .videosOnly)
        #expect(model.previewSupportFileCount == 1)
        #expect(model.previewRows.filter(\.willCopy).map(\.filename) == [video])

        if optIn {
            model.includesCameraSupportFiles = true
            #expect(model.previewRows.first { $0.filename == thumbnail }?.disposition == .supportFile)
        }
        model.importCurrentJob()
        try await fixture.waitForWork()

        let receipt = try #require(model.currentImportReceipt)
        let copied = receipt.files.filter { $0.copyStatus == .copied }
        let expected: Set<String> = optIn ? [video, thumbnail] : [video]
        #expect(Set(copied.map(\.filename)) == expected)
        #expect(receipt.result.failedFiles == 0)
    }

    @Test("Selecting either member of a RAW and JPEG pair applies to both copies", arguments: ["dng", "CR3"])
    func copiesRawAndJPEGAsAPair(rawExtension: String) async throws {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let rawName = "Pair.\(rawExtension)"
        let fixture = try SingleCardReviewFixture(files: [("Pair.jpg", date), (rawName, date)])
        defer { fixture.cleanUp() }
        try await fixture.scan()
        let model = fixture.model
        let jpeg = try #require(model.previewRows.first { $0.filename == "Pair.jpg" })
        let raw = try #require(model.previewRows.first { $0.filename == rawName })
        model.changeImportFileSelection([raw.id], change: .exclude)
        #expect(model.previewTotals.copyFiles == 0)
        model.changeImportFileSelection([jpeg.id], change: .include)
        #expect(model.previewTotals.copyFiles == 2)

        model.importCurrentJob()
        try await fixture.waitForWork()

        let receipt = try #require(model.currentImportReceipt)
        #expect(Set(receipt.files.filter { $0.copyStatus == .copied }.map(\.filename)) == ["Pair.jpg", rawName])
    }

    @Test("Date customization keeps RAW and JPEG together when their recorded dates differ")
    func dateCustomizationKeepsPhotoPairIntact() async throws {
        let rawDate = Date(timeIntervalSince1970: 1_700_000_000)
        let jpegDate = rawDate.addingTimeInterval(86_400)
        let fixture = try SingleCardReviewFixture(
            files: [("Pair.dng", rawDate), ("Other.jpg", rawDate), ("Pair.jpg", jpegDate)], folderGrouping: .byDay
        )
        defer { fixture.cleanUp() }
        try await fixture.scan()
        let model = fixture.model
        let other = try #require(model.previewRows.first { $0.filename == "Other.jpg" })
        let jpeg = try #require(model.previewRows.first { $0.filename == "Pair.jpg" })
        try #require(other.date != jpeg.date)
        let otherSession = try #require(model.previewSessions.firstIndex { $0.date == other.date })
        model.previewSessions[otherSession].includePhotos = false
        #expect(Set(model.previewRows.filter(\.willCopy).map(\.filename)) == ["Pair.dng", "Pair.jpg"])

        model.changeImportFileSelection([jpeg.id], change: .exclude)
        #expect(model.previewTotals.copyFiles == 0)
        model.changeImportFileSelection([jpeg.id], change: .include)
        model.importCurrentJob()
        try await fixture.waitForWork()

        let receipt = try #require(model.currentImportReceipt)
        let copied = receipt.files.filter { $0.copyStatus == .copied }
        #expect(Set(copied.map(\.filename)) == ["Pair.dng", "Pair.jpg"])
        #expect(Set(copied.compactMap(\.destinationDirectory)).count == 1)
    }

    @Test("Pair choices honor explicit JPEG re-import and preserve an existing destination copy", arguments: [false, true])
    func reimportsOnlyMissingMemberAfterClearingPair(priorCopyMissing: Bool) async throws {
        let jpeg = "Pair.jpg"
        let raw = "Pair.dng"
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let fixture = try SingleCardReviewFixture(files: [(jpeg, date)])
        defer { fixture.cleanUp() }
        try await fixture.scan()
        let model = fixture.model
        model.importCurrentJob()
        try await fixture.waitForWork()
        let firstCopyPath = try #require(model.currentImportReceipt?.files.first?.finalDestinationPath)
        if priorCopyMissing {
            try FileManager.default.removeItem(atPath: firstCopyPath)
        }
        let rawURL = URL(fileURLWithPath: model.cardPath).appendingPathComponent(raw)
        try Data(raw.utf8).write(to: rawURL)
        try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: rawURL.path)
        try await fixture.scan()

        let knownJPEG = try #require(model.previewRows.first { $0.filename == jpeg })
        let newRAW = try #require(model.previewRows.first { $0.filename == raw })
        try #require(knownJPEG.disposition == .known(.localLedger))
        try #require(newRAW.willCopy)
        #expect(model.previewTotals.knownFiles == 1)
        model.changeImportFileSelection([newRAW.id], change: .exclude)
        #expect(model.previewTotals.copyFiles == 0)
        model.setReimportSelection([knownJPEG.id], requested: true)
        try await fixture.waitForWork()

        let jpegPlan = try #require(model.previewRows.first { $0.id == knownJPEG.id })
        #expect(model.previewTotals.knownFiles == 0)
        #expect(jpegPlan.reimportRequested)
        #expect(model.previewRows.first { $0.id == newRAW.id }?.isExcludedByFileSelection == true)
        if priorCopyMissing {
            try #require(jpegPlan.willCopy, "Re-import must queue the missing JPEG even after the RAW was left out")
        } else {
            try #require(jpegPlan.disposition == .alreadyExists)
            model.changeImportFileSelection([newRAW.id], change: .include)
        }

        model.importCurrentJob()
        try await fixture.waitForWork()
        let receipt = try #require(model.currentImportReceipt)
        #expect(receipt.files.filter { $0.copyStatus == .copied }.map(\.filename) == [priorCopyMissing ? jpeg : raw])
        #expect(try Data(contentsOf: URL(fileURLWithPath: firstCopyPath)) == Data(jpeg.utf8))
    }

    @Test("Re-importing an Insta360 lens restores the whole recording after clearing it", arguments: [false, true])
    func reimportsClearedInsta360Recording(priorCopyMissing: Bool) async throws {
        let firstLens = "VID_20231114_221320_00_001.insv"
        let secondLens = "VID_20231114_221320_10_001.insv"
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let fixture = try SingleCardReviewFixture(files: [(firstLens, date)], folderGrouping: .byDay)
        defer { fixture.cleanUp() }
        try await fixture.scan()
        let model = fixture.model
        model.importCurrentJob()
        try await fixture.waitForWork()
        let firstCopyPath = try #require(model.currentImportReceipt?.files.first?.finalDestinationPath)
        if priorCopyMissing {
            try FileManager.default.removeItem(atPath: firstCopyPath)
        }
        let secondLensURL = URL(fileURLWithPath: model.cardPath).appendingPathComponent(secondLens)
        try Data(secondLens.utf8).write(to: secondLensURL)
        try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: secondLensURL.path)
        try await fixture.scan()

        let newLens = try #require(model.previewRows.first { $0.filename == secondLens })
        try #require(newLens.willCopy)
        #expect(model.previewTotals.copyFiles == 1)
        #expect(model.previewTotals.knownFiles == 0)
        model.changeImportFileSelection([newLens.id], change: .exclude)
        #expect(model.previewTotals.copyFiles == 0)
        let knownLens = try #require(model.previewRows.first { $0.filename == firstLens })
        try #require(knownLens.canReimport)
        model.setReimportSelection([knownLens.id], requested: true)
        try await fixture.waitForWork()

        let restored = try #require(model.previewRows.first { $0.id == knownLens.id })
        #expect(restored.reimportRequested)
        #expect(restored.disposition == (priorCopyMissing ? .copy : .alreadyExists))
        let partner = try #require(model.previewRows.first { $0.id == newLens.id })
        try #require(partner.willCopy)
        #expect(!partner.reimportRequested)

        model.importCurrentJob()
        try await fixture.waitForWork()
        let receipt = try #require(model.currentImportReceipt)
        let expectedFiles: Set<String> = priorCopyMissing ? [firstLens, secondLens] : [secondLens]
        #expect(Set(receipt.files.filter { $0.copyStatus == .copied }.map(\.filename)) == expectedFiles)
        #expect(try Data(contentsOf: URL(fileURLWithPath: firstCopyPath)) == Data(firstLens.utf8))
        try await fixture.scan()
        #expect(model.previewTotals.skippedFiles == 1)
        #expect(model.previewTotals.knownFiles == 1)
    }

    @Test("Date and file choices determine exactly which files are copied")
    func copiesOnlyTheChosenFiles() async throws {
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        let fixture = try SingleCardReviewFixture(files: [
            ("KeepFirst.jpg", first), ("SkipFirst.jpg", first),
            ("SkipMiddle.jpg", first.addingTimeInterval(300_000)),
            ("Support.xml", first.addingTimeInterval(300_000)),
            ("KeepLast.jpg", first.addingTimeInterval(600_000))
        ])
        defer { fixture.cleanUp() }
        let model = fixture.model
        try await fixture.scan()
        #expect(model.previewTotals.copyFiles == 4)
        let rows = model.previewRows
        let days = Set(rows.map(\.date)).sorted()
        try #require(days.count == 3)
        let omit = try #require(rows.first { $0.filename == "SkipFirst.jpg" })

        model.changeImportFileSelection(Set(rows.map(\.id)), change: .exclude)
        #expect(model.previewTotals.copyFiles == 0)
        #expect(!model.canImportPlannedFiles)
        #expect(model.previewRows.count(where: \.isExcludedByFileSelection) == 4)
        for day in [days[0], days[2]] {
            model.changeImportFileSelection(Set(rows.filter { $0.date == day }.map(\.id)), change: .include)
        }
        #expect(model.previewTotals.copyFiles == 3)
        model.changeImportFileSelection([omit.id], change: .exclude)
        #expect(model.previewSessions.map(\.date) == [days[0], days[2]])

        model.applyCustomImportFileSelection(false)
        #expect(model.previewTotals.copyFiles == 4)
        #expect(model.previewSessions.map(\.date) == days)
        model.applyCustomImportFileSelection(true)
        #expect(model.previewSessions.map(\.date) == [days[0], days[2]])

        model.folderGrouping = .byDay
        model.folderGroupingDidChange()
        let planned = model.previewRows.filter(\.willCopy)
        #expect(Set(planned.map(\.filename)) == ["KeepFirst.jpg", "KeepLast.jpg"])
        #expect(model.previewTotals.copyBytes == planned.reduce(0) { $0 + $1.size })
        model.importCurrentJob()
        try await fixture.waitForWork()

        let receipt = try #require(model.currentImportReceipt)
        #expect(receipt.result.failedFiles == 0)
        let copied = receipt.files.filter { $0.copyStatus == .copied }
        #expect(Set(copied.map(\.filename)) == ["KeepFirst.jpg", "KeepLast.jpg"])
        let skipped = ImportReceiptTotals(files: receipt.files).skippedBreakdown
        #expect(skipped.leftOutBySelection == 2)
        #expect(skipped.outsideImportPlan == 1)
        #expect(skipped.total == 3)
        for file in copied {
            let path = try #require(file.finalDestinationPath)
            #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == Data(file.filename.utf8))
        }
        let diskFiles = FileManager.default.enumerator(atPath: fixture.destination.path)?
            .compactMap { $0 as? String }.filter { $0.hasSuffix(".jpg") } ?? []
        #expect(Set(diskFiles.map { URL(fileURLWithPath: $0).lastPathComponent }) == ["KeepFirst.jpg", "KeepLast.jpg"])
    }

    @Test("Clearing One Shoot choices leaves a destination match unchecked when the folder changes")
    func clearingOneShootDoesNotQueueDestinationMatch() async throws {
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        let fixture = try SingleCardReviewFixture(files: [
            ("Existing.jpg", first), ("Unwanted.jpg", first.addingTimeInterval(300_000))
        ])
        defer { fixture.cleanUp() }
        try await fixture.scan()
        let model = fixture.model
        let planned = try #require(model.previewRows.first { $0.filename == "Existing.jpg" })
        let originalDestination = URL(fileURLWithPath: try #require(planned.destinationPath))
        try FileManager.default.createDirectory(at: originalDestination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: planned.sourcePath), to: originalDestination)
        try FileManager.default.setAttributes([.modificationDate: first], ofItemAtPath: originalDestination.path)
        try await fixture.scan()

        let existing = try #require(model.previewRows.first { $0.filename == "Existing.jpg" })
        let unwanted = try #require(model.previewRows.first { $0.filename == "Unwanted.jpg" })
        try #require(existing.disposition == .alreadyExists)
        let choices = Set(model.previewRows.filter(\.canChooseForCopy).map(\.id))
        try #require(choices.count == 1)
        model.changeImportFileSelection(choices, change: .exclude)
        #expect(model.previewTotals.copyFiles == 0)
        #expect(!model.canImportPlannedFiles)
        let remembered = try #require(model.previewRows.first { $0.id == existing.id })
        #expect(remembered.disposition == .alreadyExists)
        #expect(remembered.isUncheckedForCopy)
        #expect(model.previewSessions.isEmpty)

        model.applyCustomImportFileSelection(false)
        #expect(model.previewRows.contains { $0.filename == "Unwanted.jpg" && $0.willCopy })
        model.applyCustomImportFileSelection(true)
        #expect(model.previewTotals.copyFiles == 0)
        model.changeImportFileSelection([existing.id], change: .toggle)
        #expect(model.previewRows.filter(\.willCopy).map(\.filename) == ["Existing.jpg"])
        model.changeImportFileSelection([unwanted.id], change: .toggle)
        #expect(model.previewRows.first { $0.id == existing.id }?.disposition == .alreadyExists)
        model.changeImportFileSelection([unwanted.id], change: .toggle)
        #expect(model.previewRows.filter(\.willCopy).map(\.filename) == ["Existing.jpg"])
        #expect(FileManager.default.fileExists(atPath: originalDestination.path))
    }

    @Test("Clearing One Shoot leaves an already-present Insta360 recording out of the queue")
    func clearingOneShootDoesNotQueueDestinationMatchForRecording() async throws {
        let first = Date(timeIntervalSince1970: 1_700_000_000)
        let lenses = ["VID_20231114_221320_00_001.insv", "VID_20231114_221320_10_001.insv"]
        let fixture = try SingleCardReviewFixture(files: lenses.map { ($0, first) } + [
            ("Later.mp4", first.addingTimeInterval(300_000))
        ])
        defer { fixture.cleanUp() }
        try await fixture.scan()
        let model = fixture.model
        for row in model.previewRows where lenses.contains(row.filename) {
            let target = URL(fileURLWithPath: try #require(row.destinationPath))
            try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: row.sourcePath), to: target)
            try FileManager.default.setAttributes([.modificationDate: first], ofItemAtPath: target.path)
        }
        try await fixture.scan()

        let recording = model.previewRows.filter { lenses.contains($0.filename) }
        try #require(recording.count == 2 && recording.allSatisfy { $0.disposition == .alreadyExists })
        let eligible = model.previewRows.filter(\.canChooseForCopy)
        try #require(eligible.map(\.filename) == ["Later.mp4"])
        model.changeImportFileSelection(Set(eligible.map(\.id)), change: .exclude)
        #expect(model.previewTotals.copyFiles == 0)
        #expect(!model.canImportPlannedFiles)

        model.changeImportFileSelection([recording[0].id], change: .toggle)
        #expect(Set(model.previewRows.filter(\.willCopy).map(\.filename)) == Set(lenses))
    }

    @Test("Switching media types uses the selected files' dates for the One Shoot folder",
          arguments: [ImportMediaSelection.photosOnly, .photosAndVideos])
    func oneShootDatesAfterChangingMedia(to selection: ImportMediaSelection) async throws {
        let firstDay = Date(timeIntervalSince1970: 1_700_000_000)
        let fixture = try SingleCardReviewFixture(files: [
            ("Clip.mp4", firstDay),
            ("Still.dng", firstDay.addingTimeInterval(300_000)),
            ("Clip.xml", firstDay.addingTimeInterval(600_000))
        ])
        defer { fixture.cleanUp() }
        let model = fixture.model
        try await fixture.scan()
        let videoDay = try #require(model.previewRows.first { $0.filename == "Clip.mp4" }?.date)
        let photoDay = try #require(model.previewRows.first { $0.filename == "Still.dng" }?.date)
        let supportDay = try #require(model.previewRows.first { $0.filename == "Clip.xml" }?.date)
        try #require(videoDay < photoDay && photoDay < supportDay)

        model.useDestinationLayout(.singleLibrary)
        model.useImportMediaSelection(.videosOnly)
        model.includesCameraSupportFiles = true
        #expect(model.previewSessions.map(\.date) == [videoDay, supportDay])
        model.useImportMediaSelection(selection)
        #expect(!model.includesCameraSupportFiles)

        let photosOnly = selection == .photosOnly
        let expectedDates = photosOnly ? [photoDay] : [videoDay, photoDay]
        let expectedFolder = photosOnly ? "\(photoDay) Trip-Photos" : "\(videoDay) to \(photoDay) Trip"
        let expectedFiles: Set<String> = photosOnly ? ["Still.dng"] : ["Still.dng", "Clip.mp4"]
        #expect(model.previewSessions.map(\.date) == expectedDates)
        let queued = model.previewRows.filter(\.willCopy)
        #expect(Set(queued.map(\.filename)) == expectedFiles)
        for row in queued {
            let path = try #require(row.destinationPath)
            #expect(URL(fileURLWithPath: path).deletingLastPathComponent().lastPathComponent == expectedFolder)
        }

        model.importCurrentJob()
        try await fixture.waitForWork()
        let receipt = try #require(model.currentImportReceipt)
        #expect(receipt.result.failedFiles == 0)
        #expect(receipt.result.importedFiles == expectedFiles.count)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path) == [expectedFolder])
        let folder = fixture.destination.appendingPathComponent(expectedFolder)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) == expectedFiles)
    }
}

@MainActor
struct SingleCardReviewFixture {
    private let root: URL
    private let suite: String
    private let defaults: UserDefaults
    let destination: URL
    let model: AppModel
    let purchaseManager: PurchaseManager

    init(
        files: [(name: String, date: Date)], folderGrouping: ImportFolderGrouping = .oneShootFolder,
        destinationCapacity: @escaping DestinationSpaceChecker.CapacityProvider = DestinationSpaceChecker.fileSystemCapacity,
        makeCopyEngine: @escaping @Sendable (CopySourceDirectory?) -> CopyEngine = { CopyEngine(sourceDirectory: $0) },
        observeCopyProgress: (@Sendable (ImportProgress) -> Void)? = nil
    ) throws {
        let manager = FileManager.default
        root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let card = root.appendingPathComponent("Card", isDirectory: true)
        destination = root.appendingPathComponent("Library", isDirectory: true)
        let suiteName = "SingleCardReviewTests.\(UUID().uuidString)"
        suite = suiteName
        defaults = try #require(UserDefaults(suiteName: suiteName))
        purchaseManager = PurchaseManager(distribution: .direct, startsStoreTask: false)
        model = AppModel(
            purchaseManager: purchaseManager, defaults: defaults, startsBootstrap: false,
            destinationCapacity: destinationCapacity,
            makeCopyEngine: makeCopyEngine, observeCopyProgress: observeCopyProgress
        )
        do {
            try manager.createDirectory(at: card, withIntermediateDirectories: true)
            try manager.createDirectory(at: destination, withIntermediateDirectories: true)
            for (name, date) in files {
                let url = card.appendingPathComponent(name)
                try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(name.utf8).write(to: url)
                try manager.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
            }
        } catch {
            cleanUp()
            throw error
        }
        model.bootstrap(at: root.appendingPathComponent("State"), startsRuntimeServices: false)
        model.selectSourcePath(card.path)
        model.selectPhotosPath(destination.path)
        model.selectVideosPath(destination.path)
        model.useFolderGrouping(folderGrouping)
        model.location = "Trip"
        model.ejectAfterSuccessfulImport = false
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
    }

    func scan() async throws {
        model.scan()
        try await waitForWork()
        try #require(model.importUIPhase == .review)
    }

    func waitForWork() async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while model.isWorking, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(!model.isWorking)
    }
}
