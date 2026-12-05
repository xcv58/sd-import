import Darwin
import Foundation
import os

struct ImportCopyAttempt: Codable {
    let id: UUID
    let fileID: Int64
    let jobID: String
    let sourcePath: String
    let destinationPath: String
    let fingerprint: FileFingerprint
    var destinationDirectory: ImportCopyDirectoryIdentity?
    var requiresDestinationReview: Bool? = nil
    var stagingIdentity: ImportCopyFileIdentity?
    var staged: StagedImportCopy?
    var reservedDestination: ImportCopyFileIdentity?
    var directCopyDigest: Data?
    /// Only a plain staged copy stops accepting cancellation at its exclusive rename.
    /// Older journals lack this evidence and must keep an uncommitted output for review.
    var acceptedOnRename: Bool? = nil
    var portableReceipt: CopyPortableReceipt?
    var localCopyCommitted: Bool? = nil
    /// Persisted before cleanup starts so restart cannot publish a copy being rolled back.
    var rollbackRequested: Bool? = nil

    var destination: URL { URL(fileURLWithPath: destinationPath) }

    static func recoveryDirectoryName(for id: UUID) -> String {
        "SD Import Recovery " + id.uuidString
    }

    var claimedDestination: URL {
        destination.deletingLastPathComponent()
            .appendingPathComponent(Self.recoveryDirectoryName(for: id), isDirectory: true)
            .appendingPathComponent(destination.lastPathComponent)
    }

    var staging: URL {
        destination.deletingLastPathComponent()
            .appendingPathComponent(".sdimport-\(id.uuidString).part")
    }

    func destinationIsAccessible() -> Bool {
        destinationDirectory?.matches(at: destination.deletingLastPathComponent()) == true
    }
}

struct ImportCopyDirectoryIdentity: Codable, Sendable {
    let inode: UInt64
    let birthSeconds: Int64
    let birthNanoseconds: Int64
    let device: Int32
    let volumeUUID: String?

    init?(at url: URL) {
        try? self.init(reading: url)
    }

    init?(reading url: URL) throws {
        let path = url.path
        var info = stat()
        guard stat(path, &info) == 0 else {
            throw SDImportError.fileSystemError(operation: "inspect destination directory", path: path, code: errno)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { return nil }
        inode = info.st_ino
        birthSeconds = Int64(info.st_birthtimespec.tv_sec)
        birthNanoseconds = Int64(info.st_birthtimespec.tv_nsec)
        device = info.st_dev
        volumeUUID = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }

    func matches(at url: URL) -> Bool {
        guard let current = Self(at: url) else { return false }
        return matches(current)
    }

    func matches(_ current: Self) -> Bool {
        inode == current.inode && birthSeconds == current.birthSeconds
            && birthNanoseconds == current.birthNanoseconds && occupiesSameVolume(as: current)
    }

    func occupiesSameVolume(as other: Self) -> Bool {
        if let volumeUUID { return volumeUUID == other.volumeUUID }
        return device == other.device
    }

    func matchesOpenedDirectory(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFDIR
            && inode == info.st_ino && device == info.st_dev
            && birthSeconds == info.st_birthtimespec.tv_sec
            && birthNanoseconds == info.st_birthtimespec.tv_nsec
    }
}

final class OpenImportDestination {
    let descriptor: Int32

    convenience init?(at directory: URL, identity: ImportCopyDirectoryIdentity) {
        try? self.init(opening: directory, identity: identity)
    }

    init?(opening directory: URL, identity: ImportCopyDirectoryIdentity) throws {
        let path = directory.path
        let descriptor = open(path, O_SEARCH | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw SDImportError.fileSystemError(operation: "open destination directory", path: path, code: errno)
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            close(descriptor)
            throw SDImportError.fileSystemError(operation: "inspect opened directory", path: path, code: code)
        }
        guard identity.matchesOpenedDirectory(info) else {
            close(descriptor)
            return nil
        }
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }
}

/// Keeps the approved path and the identity of its deepest existing directory.
/// New subfolders may appear under that directory without changing the approval.
public struct ReviewedImportDestinations: Sendable {
    public struct ExistingCopies: Sendable {
        private let files: [String: ReviewedFileIdentity]

        public init?(plans: [ImportFilePlan]) {
            var files: [String: ReviewedFileIdentity] = [:]
            for plan in plans where plan.disposition == .alreadyExists {
                guard let path = plan.destinationPath, let identity = ReviewedFileIdentity(path: path) else {
                    return nil
                }
                files[path] = identity
            }
            self.files = files
        }

        public var changedPaths: Set<String> {
            Set(files.compactMap { path, identity in identity.matches(path: path) ? nil : path })
        }

        fileprivate func matches() -> Bool {
            files.allSatisfy { $0.value.matches(path: $0.key) }
        }

        func matches(at path: String) -> Bool {
            files[path]?.matches(path: path) == true
        }
    }

    public enum Collision: Sendable {
        case filename(String)
        case fileAtFolderPath(String)
    }

    public struct Root: Sendable {
        private let directory: Directory

        public var url: URL { directory.path }
        public var resolvedURL: URL { directory.resolvedPath }

        public init?(at url: URL) {
            guard let directory = Directory.resolve(url), directory.ancestor == url,
                  directory.matches() else { return nil }
            self.directory = directory
        }

        public func matches() -> Bool { directory.matches() }
    }

    private struct Directory: Sendable {
        let path: URL
        let ancestor: URL
        let resolvedAncestor: URL
        let resolvedPath: URL
        let identity: ImportCopyDirectoryIdentity

        func matches() -> Bool {
            guard identity.matches(at: ancestor), let current = Self.resolve(path) else { return false }
            return current.resolvedPath.path == resolvedPath.path && identity.occupiesSameVolume(as: current.identity)
        }

        static func resolve(_ path: URL) -> Directory? {
            var ancestor = path
            var missing: [String] = []
            while true {
                if let identity = ImportCopyDirectoryIdentity(at: ancestor) {
                    guard let canonicalPath = realpath(ancestor.path, nil) else { return nil }
                    defer { free(canonicalPath) }
                    let canonicalAncestor = URL(fileURLWithPath: String(cString: canonicalPath), isDirectory: true)
                    let resolved = missing.reversed().reduce(canonicalAncestor) { url, name in
                        url.appendingPathComponent(name, isDirectory: true)
                    }
                    return Directory(
                        path: path, ancestor: ancestor, resolvedAncestor: canonicalAncestor,
                        resolvedPath: resolved, identity: identity
                    )
                }
                // Only an absent component can be created beneath an approved directory.
                var entry = stat()
                guard lstat(ancestor.path, &entry) == -1, errno == ENOENT,
                      ancestor.path != "/" else { return nil }
                missing.append(ancestor.lastPathComponent)
                ancestor.deleteLastPathComponent()
            }
        }
    }

    private let root: Root?
    private let directories: [String: Directory]
    public let existingCopies: ExistingCopies
    private typealias MaterializedDirectories = OSAllocatedUnfairLock<[String: ImportCopyDirectoryIdentity]>
    private let materialized: MaterializedDirectories
    private let otherApprovals: [MaterializedDirectories]

    private init(
        root: Root?, directories: [String: Directory], existingCopies: ExistingCopies,
        materialized: MaterializedDirectories, otherApprovals: [MaterializedDirectories]
    ) {
        self.root = root
        self.directories = directories
        self.existingCopies = existingCopies
        self.materialized = materialized
        self.otherApprovals = otherApprovals
    }

    public init?(plans: [ImportFilePlan], root: Root? = nil) {
        guard root?.matches() != false, let existingCopies = ExistingCopies(plans: plans) else { return nil }
        var directories: [String: Directory] = [:]
        for plan in plans where plan.willCopy {
            guard let path = plan.destinationPath else { return nil }
            let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
            if directories[directory.path] == nil {
                guard let approved = Directory.resolve(directory) else { return nil }
                directories[directory.path] = approved
            }
        }
        self.init(
            root: root, directories: directories, existingCopies: existingCopies,
            materialized: MaterializedDirectories(initialState: [:]), otherApprovals: []
        )
    }

    /// Record newly created folders in the other confirmed plans, even if copying stops before they run.
    public func sharingMaterializedDirectories(with approvals: [Self]) -> Self {
        Self(
            root: root, directories: directories, existingCopies: existingCopies,
            materialized: materialized, otherApprovals: approvals.map(\.materialized)
        )
    }

    public func matches() -> Bool {
        root?.matches() != false
            && directories.values.allSatisfy { matchesApprovedDirectory($0.path) }
            && existingCopies.matches()
    }

    public func firstRecordingFilenameCollision(
        in plans: [ImportFilePlan], with sibling: Self, siblingPlans: [ImportFilePlan]
    ) -> String? {
        firstFilenameCollision(in: plans, with: sibling, siblingPlans: siblingPlans, recordingOnly: true)
    }

    public func firstFilenameCollision(
        in plans: [ImportFilePlan], with sibling: Self, siblingPlans: [ImportFilePlan], recordingOnly: Bool = false
    ) -> String? {
        let files = copyDestinations(in: plans, recordingOnly: recordingOnly)
        let siblingFiles = sibling.copyDestinations(in: siblingPlans, recordingOnly: recordingOnly)
        return Self.matchingFilename(in: files, with: siblingFiles)
    }

    public func firstDestinationCollision(
        in plans: [ImportFilePlan], with sibling: Self, siblingPlans: [ImportFilePlan]
    ) -> Collision? {
        let files = copyDestinations(in: plans, recordingOnly: false)
        let siblingFiles = sibling.copyDestinations(in: siblingPlans, recordingOnly: false)
        if let filename = Self.matchingFilename(in: files, with: siblingFiles) {
            return .filename(filename)
        }
        let siblingFolderKeys = sibling.foldersToCreate()
        if let file = files.first(where: { siblingFolderKeys.contains($0.key) }) {
            return .fileAtFolderPath(file.url.path)
        }
        let folderKeys = foldersToCreate()
        return siblingFiles.first { folderKeys.contains($0.key) }.map { .fileAtFolderPath($0.url.path) }
    }

    private struct CopyDestination {
        let key: String
        let url: URL
    }

    private static func matchingFilename(in files: [CopyDestination], with siblingFiles: [CopyDestination]) -> String? {
        let keys = Set(files.map(\.key))
        return siblingFiles.first { keys.contains($0.key) }?.url.lastPathComponent
    }

    private func copyDestinations(in plans: [ImportFilePlan], recordingOnly: Bool) -> [CopyDestination] {
        var caseSensitivity: [URL: Bool] = [:]
        return plans.compactMap { plan in
            guard plan.willCopy, let path = plan.destinationPath else { return nil }
            let url = URL(fileURLWithPath: path)
            guard !recordingOnly || Insta360ClipDetector.isProprietaryRecordingExtension(url.pathExtension),
                  let directory = directories[url.deletingLastPathComponent().path] else { return nil }

            let resolved = directory.resolvedPath.appendingPathComponent(url.lastPathComponent, isDirectory: false)
            return CopyDestination(
                key: Self.destinationKey(for: resolved, volumeAt: directory.resolvedAncestor, caseSensitivity: &caseSensitivity),
                url: resolved
            )
        }
    }

    private func foldersToCreate() -> Set<String> {
        var keys: Set<String> = []
        var caseSensitivity: [URL: Bool] = [:]
        for directory in directories.values {
            let ancestor = directory.resolvedAncestor
            var folder = directory.resolvedPath
            while folder.path != ancestor.path {
                let key = Self.destinationKey(for: folder, volumeAt: ancestor, caseSensitivity: &caseSensitivity)
                keys.insert(key)
                folder.deleteLastPathComponent()
            }
        }
        return keys
    }

    private static func destinationKey(for url: URL, volumeAt ancestor: URL, caseSensitivity: inout [URL: Bool]) -> String {
        let supportsCaseSensitiveNames = caseSensitivity[ancestor] ?? (
            (try? ancestor.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]))?
                .volumeSupportsCaseSensitiveNames == true
        )
        caseSensitivity[ancestor] = supportsCaseSensitiveNames
        let path = url.path.precomposedStringWithCanonicalMapping
        return supportsCaseSensitiveNames ? path : path.folding(
            options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX")
        )
    }

    func matches(_ directory: URL) -> Bool {
        root?.matches() != false && matchesApprovedDirectory(directory)
    }

    private func matchesApprovedDirectory(_ directory: URL) -> Bool {
        guard let approved = directories[directory.path], approved.matches() else { return false }
        let observed = materialized.withLock { $0 }
        var current = approved.resolvedPath
        while current.path != "/" {
            if let identity = observed[current.path], !identity.matches(at: current) { return false }
            current.deleteLastPathComponent()
        }
        return true
    }

    func matchesSkippedFile(at path: String) -> Bool {
        root?.matches() != false && existingCopies.matches(at: path)
    }

    func remember(_ identity: ImportCopyDirectoryIdentity, at directory: URL) -> Bool {
        guard let approved = directories[directory.path], matches(directory) else { return false }
        var current = approved.resolvedPath
        var observed = [current.path: identity]
        while current.path != approved.resolvedAncestor.path {
            current.deleteLastPathComponent()
            if current.path == approved.resolvedAncestor.path { break }
            guard let parent = ImportCopyDirectoryIdentity(at: current) else { return false }
            observed[current.path] = parent
        }
        let identities = observed
        materialized.withLock { $0.merge(identities) { existing, _ in existing } }
        guard matches(directory), identity.matches(at: directory) else { return false }
        for approval in otherApprovals {
            approval.withLock { $0.merge(identities) { existing, _ in existing } }
        }
        return true
    }
}

struct ImportCopyFileIdentity: Codable {
    let inode: UInt64
    let birthSeconds: Int64
    let birthNanoseconds: Int64

    init(_ info: stat) {
        inode = info.st_ino
        birthSeconds = Int64(info.st_birthtimespec.tv_sec)
        birthNanoseconds = Int64(info.st_birthtimespec.tv_nsec)
    }

    func matchesInode(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && inode == info.st_ino
    }

    func matches(_ info: stat) -> Bool {
        matchesInode(info)
            && birthSeconds == Int64(info.st_birthtimespec.tv_sec)
            && birthNanoseconds == Int64(info.st_birthtimespec.tv_nsec)
    }
}

struct StagedImportCopy: Codable {
    let identity: ImportCopyFileIdentity
    let size: Int64
    let digest: Data

    init(info: stat, digest: Data) {
        identity = ImportCopyFileIdentity(info)
        size = info.st_size
        self.digest = digest
    }

    func matches(_ info: stat) -> Bool {
        identity.matches(info) && size == info.st_size
    }
}

struct CopyPortableReceipt: Codable {
    let rootPath: String
    let rootIdentity: ImportCopyDirectoryIdentity
    let fileIdentity: PortableFileIdentity

    func replay(sourcePath: String, copiedDigest: Data?) throws -> Bool {
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)
        guard rootIdentity.matches(at: root),
              let info = try CopyEngine.fileInfo(at: URL(fileURLWithPath: sourcePath)),
              info.st_mode & S_IFMT == S_IFREG, info.st_size == fileIdentity.size,
              Int64(info.st_mtimespec.tv_sec) == fileIdentity.modificationTimeEpochSeconds else {
            return false
        }
        guard let copiedDigest,
              try CopyEngine.readDigest(at: URL(fileURLWithPath: sourcePath), identity: ImportCopyFileIdentity(info))
                == copiedDigest else { return false }
        let ledger = PortableImportReceiptLedger(sourceRootURL: root)
        let snapshot = try ledger.load()
        if !snapshot.fingerprints.contains(PortableImportReceiptLedger.portableFingerprint(for: fileIdentity)) {
            try ledger.append(identity: fileIdentity)
        }
        return true
    }
}
