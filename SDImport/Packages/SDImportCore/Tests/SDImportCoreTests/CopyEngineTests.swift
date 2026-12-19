import Darwin
import Foundation
import Testing

@testable import SDImportCore

@Suite("CopyEngine")
struct CopyEngineTests {
    @Test("content verification detects same-size changes and never treats the source as a copy")
    func comparesIndependentCopies() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let copy = root.appendingPathComponent("copy")
        try Data("photo".utf8).write(to: source)
        try fm.copyItem(at: source, to: copy)
        #expect(try CopyEngine.verifyCopy(source: source, destination: copy, expectedSize: 5))
        #expect(try !CopyEngine.verifyCopy(source: source, destination: source, expectedSize: 5))
        try Data("other".utf8).write(to: copy)
        #expect(try !CopyEngine.verifyCopy(source: source, destination: copy, expectedSize: 5))
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: source)
        #expect((try? CopyEngine.verifyCopy(source: source, destination: link, expectedSize: 5)) != true)
    }

    @Test("an opened source must still match the reviewed timestamp")
    func rejectsChangedReviewedSource() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("stage")
        try Data("changed".utf8).write(to: source)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_010)], ofItemAtPath: source.path)
        #expect(throws: SDImportError.reviewedSourceChanged) {
            _ = try CopyEngine().stageFile(
                from: source, to: destination, expectedSize: 7, modificationDate: nil,
                expectedSourceEpoch: 1_700_000_000, onChunk: nil, shouldCancel: { false }
            )
        }
        #expect(!fm.fileExists(atPath: destination.path))
    }

    @Test("reviewed streaming rejects an in-place rewrite within the approved second")
    func rejectsSourceMutationDuringStreaming() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let destination = root.appendingPathComponent("stage")
        let size = 256 * 1_024
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try Data(repeating: 65, count: size).write(to: source)
        try fm.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
        var rewritten = false
        #expect(throws: SDImportError.reviewedSourceChanged) {
            _ = try CopyEngine(chunkSize: 65_536).stageFile(
                from: source, to: destination, expectedSize: Int64(size), modificationDate: nil,
                expectedSourceEpoch: 1_700_000_000, onChunk: { _ in
                    guard !rewritten else { return }
                    do {
                        let file = try FileHandle(forWritingTo: source)
                        defer { try? file.close() }
                        try file.seek(toOffset: UInt64(size - 1))
                        try file.write(contentsOf: Data([66]))
                        try fm.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
                        rewritten = true
                    } catch {
                        Issue.record("Could not update test fixture: \(error)")
                    }
                }, shouldCancel: { false }
            )
        }
        #expect(rewritten)
    }

    @Test("copies large files with bounded chunks")
    func copiesLargeFileWithBoundedChunks() throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("large-source.bin")
        let destination = directory.appendingPathComponent("large-destination.bin")
        let size = 64 * 1024 * 1024

        try createPatternFile(at: source, byteCount: size)

        var chunkCount = 0
        var largestChunk = 0
        try CopyEngine(chunkSize: 16 * 1024 * 1024).copyFile(
            from: source,
            to: destination,
            expectedSize: Int64(size),
            modificationDate: nil
        ) { chunkSize in
            chunkCount += 1
            largestChunk = max(largestChunk, chunkSize)
        }

        let copiedSize = try FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber
        #expect(copiedSize?.intValue == size)
        #expect(chunkCount > 1)
        #expect(largestChunk <= 1024 * 1024)
    }

    @Test("replaces existing destination without pre-deleting it")
    func replacesExistingDestination() throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("source.bin")
        let destination = directory.appendingPathComponent("destination.bin")
        let replacement = Data("replacement".utf8)
        try Data("original".utf8).write(to: destination)
        try replacement.write(to: source)

        try CopyEngine().copyFile(
            from: source,
            to: destination,
            expectedSize: Int64(replacement.count),
            modificationDate: nil
        )

        #expect(try Data(contentsOf: destination) == replacement)
        #expect(FileManager.default.fileExists(atPath: destination.path + ".part") == false)
    }

    @Test("cancelling a direct copy removes only the bytes this copy wrote",
          arguments: [false, true], [false, true])
    func cancelsDirectCopy(duringVerification: Bool, editOutput: Bool) throws {
        let fm = FileManager.default
        let folder = try temporaryDirectory()
        defer { try? fm.removeItem(at: folder) }
        let source = folder.appendingPathComponent("input.mov")
        let destination = folder.appendingPathComponent("output.mov")
        let chunkSize = 64 * 1024
        let bytes = Data(repeating: 1, count: 3 * chunkSize)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try bytes.write(to: source)

        let engine = CopyEngine(chunkSize: chunkSize, canRenameExclusively: { _ in false })
        var cancelled = false
        let expectedError: SDImportError = editOutput ? .partialCopyMayRemain(destination) : .cancelled
        #expect(throws: expectedError) {
            try engine.copyFile(
                from: source, to: destination, expectedSize: Int64(bytes.count), modificationDate: date,
                shouldCancel: {
                    if cancelled { return true }
                    guard let attrs = try? fm.attributesOfItem(atPath: destination.path) else { return false }
                    if duringVerification {
                        // The file date is set after the streaming loop finishes.
                        guard (attrs[.modificationDate] as? Date) == date else { return false }
                    } else {
                        guard (attrs[.size] as? NSNumber)?.intValue == chunkSize else { return false }
                    }
                    if editOutput {
                        do {
                            let output = try FileHandle(forWritingTo: destination)
                            defer { try? output.close() }
                            try output.write(contentsOf: Data([2]))
                        } catch {
                            Issue.record("Could not edit fixture: \(error)")
                        }
                    }
                    cancelled = true
                    return true
                }
            )
        }
        #expect(cancelled)
        if editOutput {
            var expected = Data(bytes.prefix(duringVerification ? bytes.count : chunkSize))
            expected[0] = 2
            #expect(try Data(contentsOf: destination) == expected)
        } else {
            #expect(!fm.fileExists(atPath: destination.path))
        }
    }

    @Test("a copy can preserve a destination created during the transfer")
    func preservesDestinationCreatedDuringCopy() throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("source.bin")
        let destination = directory.appendingPathComponent("destination.bin")
        let bytes = Data("source".utf8)
        let existing = Data("appeared during transfer".utf8)
        try bytes.write(to: source)

        do {
            try CopyEngine().copyFile(
                from: source, to: destination, expectedSize: Int64(bytes.count),
                modificationDate: nil, replacesExisting: false
            ) { _ in
                try? existing.write(to: destination)
            }
            Issue.record("The copy should reject a destination created during transfer")
        } catch let error as CocoaError {
            #expect(error.code == .fileWriteFileExists)
        }
        #expect(try Data(contentsOf: destination) == existing)
        #expect(!FileManager.default.fileExists(atPath: destination.path + ".part"))
    }

    enum ReplacementTiming: CaseIterable {
        case beforeClaim, afterClaim, beforeAndAfterClaim
    }

    @Test("cleanup preserves replacements arriving before or after its claim", arguments: ReplacementTiming.allCases)
    func preservesReplacementAtClaim(_ timing: ReplacementTiming) throws {
        let fm = FileManager.default
        let folder = try temporaryDirectory()
        defer { try? fm.removeItem(at: folder) }
        let destination = folder.appendingPathComponent("output.mov")
        let source = folder.appendingPathComponent("input.mov")
        let original = Data("identical bytes".utf8)
        try original.write(to: source)
        let written = try CopyEngine().stageFile(
            from: source, to: destination, expectedSize: Int64(original.count), modificationDate: nil,
            onChunk: nil, shouldCancel: { false }
        )
        // A different file with identical data also belongs to the user.
        let replacement = folder.appendingPathComponent("replacement.mov")
        try original.write(to: replacement)
        let replacedIdentity = ImportCopyFileIdentity(try #require(try CopyEngine.fileInfo(at: replacement)))
        let newest = Data("newest".utf8)
        try newest.write(to: folder.appendingPathComponent("newest.mov"))
        let identity = try #require(ImportCopyDirectoryIdentity(at: folder))
        let opened = try #require(OpenImportDestination(at: folder, identity: identity))
        defer { withExtendedLifetime(opened) {} }
        do {
            let removed = try CopyEngine.removeUnchangedCopy(at: destination, written: written, directoryFD: opened.descriptor) {
                directoryFD, name, recoveryFD, claimedName in
                if timing != .afterClaim { #expect(renameat(directoryFD, "replacement.mov", directoryFD, name) == 0) }
                let result = renameat(directoryFD, name, recoveryFD, claimedName)
                if timing != .beforeClaim { #expect(renameat(directoryFD, "newest.mov", directoryFD, name) == 0) }
                return result
            }
            #expect(timing != .beforeAndAfterClaim)
            #expect(!removed)
            if timing == .afterClaim {
                #expect(try Data(contentsOf: destination) == newest)
            } else {
                #expect(replacedIdentity.matches(try #require(try CopyEngine.fileInfo(at: destination))))
                #expect(try Data(contentsOf: destination) == original)
            }
            #expect(try !fm.contentsOfDirectory(atPath: folder.path).contains { $0.hasPrefix("SD Import Recovery ") })
        } catch SDImportError.copyPreservedAt(let recovered) {
            #expect(timing == .beforeAndAfterClaim)
            #expect(try Data(contentsOf: destination) == newest)
            #expect(replacedIdentity.matches(try #require(try CopyEngine.fileInfo(at: recovered))))
            #expect(try Data(contentsOf: recovered) == original)
        }
    }

    @Test("a different file at the staging path cannot be published or removed")
    func preservesReplacedStagingEntry() throws {
        let folder = try temporaryDirectory()
        let source = folder.appendingPathComponent("source.bin")
        let destination = folder.appendingPathComponent("destination.bin")
        let original = Data(repeating: 1, count: 400_000)
        let replacement = Data(repeating: 2, count: original.count)
        try original.write(to: source)
        var stage: URL?
        #expect(throws: SDImportError.reviewedDestinationChanged) {
            try CopyEngine(chunkSize: 65_536).copyFile(
                from: source, to: destination, expectedSize: Int64(original.count), modificationDate: nil
            ) { _ in
                guard stage == nil else { return }
                stage = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                    .first { $0.pathExtension == "part" }
                if let stage { try? replacement.write(to: stage, options: .atomic) }
            }
        }
        let changed = try #require(stage)
        #expect(try Data(contentsOf: changed) == replacement)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    @Test("fails when copied size does not match expected size")
    func failsWhenCopiedSizeDoesNotMatchExpectedSize() throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("source.bin")
        let destination = directory.appendingPathComponent("destination.bin")
        try Data("short".utf8).write(to: source)

        do {
            try CopyEngine().copyFile(
                from: source,
                to: destination,
                expectedSize: 1024,
                modificationDate: nil
            )
            Issue.record("copy should fail when destination size does not match expected size")
        } catch SDImportError.copySizeMismatch(let expected, let actual) {
            #expect(expected == 1024)
            #expect(actual == 5)
        }

        #expect(FileManager.default.fileExists(atPath: destination.path) == false)
        #expect(FileManager.default.fileExists(atPath: destination.path + ".part") == false)
    }

    private func createPatternFile(at url: URL, byteCount: Int) throws {
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        defer {
            try? handle.close()
        }

        let block = Data((0..<4096).map { UInt8($0 % 251) })
        var remaining = byteCount
        while remaining > 0 {
            let count = min(remaining, block.count)
            try handle.write(contentsOf: block.prefix(count))
            remaining -= count
        }
    }
}
