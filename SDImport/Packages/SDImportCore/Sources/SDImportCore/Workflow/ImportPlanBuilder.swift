import Foundation

public struct ImportPlanSession: Identifiable, Hashable, Sendable {
    public var id: String { date }
    public let date: String
    public var label: String
    public let photoCount: Int
    public let videoCount: Int
    public let unsupportedCount: Int
    public var includePhotos: Bool
    public var includeVideos: Bool
    public var includeSidecars: Bool

    public init(
        date: String,
        label: String,
        photoCount: Int,
        videoCount: Int,
        unsupportedCount: Int,
        includePhotos: Bool,
        includeVideos: Bool,
        includeSidecars: Bool
    ) {
        self.date = date
        self.label = label
        self.photoCount = photoCount
        self.videoCount = videoCount
        self.unsupportedCount = unsupportedCount
        self.includePhotos = includePhotos
        self.includeVideos = includeVideos
        self.includeSidecars = includeSidecars
    }
}

public enum ImportPlanAttention: Int, Comparable, Hashable, Sendable {
    case normal
    case informational
    case attention
    case blocking

    public static func < (lhs: ImportPlanAttention, rhs: ImportPlanAttention) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

public enum ImportPlanDisposition: Hashable, Sendable {
    case notReady
    case copied
    case unsupported
    case excluded
    case known(KnownFileSource?)
    case noDestination
    case filenameConflict(destinationPath: String)
    case alreadyExists
    case rename(originalPath: String, destinationPath: String, reason: String?)
    case supportFile
    case copy

    public var title: String {
        switch self {
        case .notReady:
            return L10n.tr("Not ready")
        case .copied:
            return L10n.tr("Copied")
        case .unsupported:
            return L10n.tr("Unsupported")
        case .excluded:
            return L10n.tr("Excluded")
        case .known(let source):
            return source == .portableLedger ? L10n.tr("Other Mac") : L10n.tr("Known")
        case .noDestination:
            return L10n.tr("No destination")
        case .filenameConflict:
            return L10n.tr("Conflicts")
        case .alreadyExists:
            return L10n.tr("Already exists")
        case .rename:
            return L10n.tr("Rename")
        case .supportFile:
            return L10n.tr("Support file")
        case .copy:
            return L10n.tr("Will copy")
        }
    }

    public var attention: ImportPlanAttention {
        switch self {
        case .notReady, .noDestination, .filenameConflict:
            return .blocking
        case .rename, .known(.portableLedger):
            return .attention
        case .unsupported, .excluded, .known, .alreadyExists:
            return .informational
        case .copied, .supportFile, .copy:
            return .normal
        }
    }
}

public struct ImportFilePlan: Equatable, Sendable {
    public let update: JobFilePlanUpdate?
    public let willCopy: Bool
    public let disposition: ImportPlanDisposition
    public let destinationPath: String?
    public let isInsta360RescanMember: Bool
    public let isExcludedByFileSelection: Bool
    public let isDeferredByDestinationMatch: Bool

    public var status: String { disposition.title }

    public init(
        update: JobFilePlanUpdate?,
        willCopy: Bool,
        disposition: ImportPlanDisposition,
        destinationPath: String?,
        isInsta360RescanMember: Bool = false,
        isExcludedByFileSelection: Bool = false,
        isDeferredByDestinationMatch: Bool = false
    ) {
        self.update = update
        self.willCopy = willCopy
        self.disposition = disposition
        self.destinationPath = destinationPath
        self.isInsta360RescanMember = isInsta360RescanMember
        self.isExcludedByFileSelection = isExcludedByFileSelection
        self.isDeferredByDestinationMatch = isDeferredByDestinationMatch
    }
}

public enum ImportHistoryMatch: Equatable, Sendable {
    case unmatched
    case known(KnownFileSource)
}

public struct ImportPlanBuilder: Sendable {
    public let sessions: [ImportPlanSession]
    public let mediaSelection: ImportMediaSelection
    public let organizationPreset: ImportOrganizationPreset
    public let folderGrouping: ImportFolderGrouping
    public let roots: DestinationRoots
    public let fallbackLocation: String
    public let volumeName: String?
    private let insta360Recovery: Insta360RescanRecovery?
    private let useOriginalInsta360Folders: Bool
    private let hiddenSessions: [String: ImportPlanSession]
    private let excludedFileIDs: Set<Int64>
    private let rememberedDestinationMatches: [Int64: String]

    public init(
        sessions: [ImportPlanSession],
        mediaSelection: ImportMediaSelection = .photosAndVideos,
        organizationPreset: ImportOrganizationPreset,
        folderGrouping: ImportFolderGrouping = .byDay,
        roots: DestinationRoots,
        fallbackLocation: String,
        volumeName: String?,
        insta360Recovery: Insta360RescanRecovery? = nil,
        useOriginalInsta360Folders: Bool = true,
        hiddenSessions: [String: ImportPlanSession] = [:],
        excludedFileIDs: Set<Int64> = [],
        rememberedDestinationMatches: [Int64: String] = [:]
    ) {
        self.sessions = sessions
        self.mediaSelection = mediaSelection
        self.organizationPreset = organizationPreset
        self.folderGrouping = folderGrouping
        self.roots = roots
        self.fallbackLocation = fallbackLocation
        self.volumeName = volumeName
        self.insta360Recovery = insta360Recovery
        self.useOriginalInsta360Folders = useOriginalInsta360Folders
        self.hiddenSessions = hiddenSessions
        self.excludedFileIDs = excludedFileIDs
        self.rememberedDestinationMatches = rememberedDestinationMatches
    }

    public func updates(files: [JobFileRecord]) -> [JobFilePlanUpdate] {
        plans(files: files).compactMap(\.update)
    }

    public func plans(files: [JobFileRecord], refreshedHistory: [Int64: ImportHistoryMatch] = [:]) -> [ImportFilePlan] {
        let groups = Insta360ClipDetector().groups(files: files)
        var recordingMasterBySourcePath: [String: JobFileRecord] = [:]
        var recordingIDBySourcePath: [String: String] = [:]
        var completedFolderBySourcePath: [String: URL] = [:]
        var excludedIDs = excludedFileIDs
        for group in groups {
            guard let master = group.masterFiles.first else {
                continue
            }
            // A recording stays intact even if a caller excludes only one of its lens files.
            let memberIDs = group.files.compactMap(\.id)
            if !excludedFileIDs.isDisjoint(with: memberIDs) {
                excludedIDs.formUnion(memberIDs)
            }
            let completed = insta360Recovery?.recording(for: master.sourcePath)?.completedFolder(for: group.masterFiles)
            for file in group.files {
                recordingMasterBySourcePath[file.sourcePath] = master
                recordingIDBySourcePath[file.sourcePath] = group.id
                completedFolderBySourcePath[file.sourcePath] = completed
            }
        }
        let photoPairDates = PhotoPairDetector().reviewDates(files: files)
        let videoPreviewJPEGPaths = SidecarAssociator().videoPreviewJPEGPaths(in: files)
        var reservedDestinationPaths: Set<String> = []
        var plans = files.map {
            plan(
                file: $0,
                insta360RecordingMaster: recordingMasterBySourcePath[$0.sourcePath],
                photoPairDate: photoPairDates[$0.sourcePath],
                completedInsta360Folder: completedFolderBySourcePath[$0.sourcePath],
                refreshedHistoryMatch: $0.id.flatMap { refreshedHistory[$0] },
                excludedByFileSelection: $0.id.map(excludedIDs.contains) == true,
                videoPreviewJPEGPaths: videoPreviewJPEGPaths,
                reservedDestinationPaths: &reservedDestinationPaths
            )
        }

        Self.blockConflictingRecordings(files: files, plans: &plans, recordingIDBySourcePath: recordingIDBySourcePath)
        return plans
    }

    public static func plansForStoredImport(files: [JobFileRecord]) -> [ImportFilePlan] {
        let groups = Insta360ClipDetector().groups(files: files)
        var recordingIDBySourcePath: [String: String] = [:]
        for group in groups {
            for file in group.files {
                recordingIDBySourcePath[file.sourcePath] = group.id
            }
        }
        // Pending paths are already unique in the saved plan. A newly needed
        // suffix must leave the other files' saved destinations available.
        var reservedPaths = Set(files.compactMap { file -> String? in
            guard file.isPendingImport || file.copyStatus == .copied else { return nil }
            return (file.finalDestinationPath ?? file.plannedDestinationPath).map {
                reservedKey(for: URL(fileURLWithPath: $0))
            }
        })

        var plans = files.map { file -> ImportFilePlan in
            let path = file.finalDestinationPath ?? file.plannedDestinationPath
            let disposition: ImportPlanDisposition
            if file.id == nil {
                disposition = .notReady
            } else if file.copyStatus == .copied {
                disposition = .copied
            } else if file.isPendingImport || (file.knownSource == .destination && path != nil) {
                guard let path, let id = file.id else {
                    return ImportFilePlan(update: nil, willCopy: false, disposition: .noDestination, destinationPath: nil)
                }
                let isRecording = recordingIDBySourcePath[file.sourcePath] != nil
                let destinationURL = URL(fileURLWithPath: path, isDirectory: false)
                return resolvedPlan(
                    file: file,
                    id: id,
                    destinationURL: destinationURL,
                    preservesProprietaryFilename: isRecording || Insta360ClipDetector.isProprietaryRecordingFile(file),
                    isSupportFile: file.mediaKind == .unsupported || (isRecording && file.ext.lowercased() == ".lrv"),
                    candidateAlreadyReserved: file.isPendingImport,
                    suffixBase: destinationURL,
                    reservedDestinationPaths: &reservedPaths
                )
            } else if file.error.flatMap(ImportPlanExclusion.init(rawValue:)) != nil {
                disposition = .excluded
            } else if file.decision == .known {
                disposition = .known(file.knownSource)
            } else {
                disposition = .unsupported
            }
            return ImportFilePlan(update: nil, willCopy: false, disposition: disposition, destinationPath: path)
        }

        blockConflictingRecordings(files: files, plans: &plans, recordingIDBySourcePath: recordingIDBySourcePath)
        return plans
    }

    private static func blockConflictingRecordings(
        files: [JobFileRecord], plans: inout [ImportFilePlan], recordingIDBySourcePath: [String: String]
    ) {
        let blockedRecordingIDs = Set(zip(files, plans).compactMap { file, plan -> String? in
            guard case .filenameConflict = plan.disposition else { return nil }
            return recordingIDBySourcePath[file.sourcePath]
        })
        for index in plans.indices where plans[index].willCopy {
            guard let recordingID = recordingIDBySourcePath[files[index].sourcePath],
                  blockedRecordingIDs.contains(recordingID) else {
                continue
            }
            plans[index] = filenameConflictPlan(file: files[index], destinationPath: plans[index].destinationPath)
        }
    }

    public func plan(file: JobFileRecord) -> ImportFilePlan {
        var reservedDestinationPaths: Set<String> = []
        return plan(
            file: file,
            insta360RecordingMaster: nil,
            excludedByFileSelection: file.id.map(excludedFileIDs.contains) == true,
            reservedDestinationPaths: &reservedDestinationPaths
        )
    }

    private func plan(
        file: JobFileRecord,
        insta360RecordingMaster: JobFileRecord?,
        photoPairDate: String? = nil,
        completedInsta360Folder: URL? = nil,
        refreshedHistoryMatch: ImportHistoryMatch? = nil,
        excludedByFileSelection: Bool,
        videoPreviewJPEGPaths: Set<String> = [],
        reservedDestinationPaths: inout Set<String>
    ) -> ImportFilePlan {
        guard let id = file.id else {
            return ImportFilePlan(
                update: nil,
                willCopy: false,
                disposition: .notReady,
                destinationPath: file.finalDestinationPath ?? file.plannedDestinationPath
            )
        }

        if file.copyStatus == .copied {
            return ImportFilePlan(
                update: nil,
                willCopy: false,
                disposition: .copied,
                destinationPath: file.finalDestinationPath ?? file.plannedDestinationPath
            )
        }

        let isInsta360RecordingFile = insta360RecordingMaster != nil
        let isInsta360Proxy = isInsta360RecordingFile
            && file.ext.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() == "lrv"
        let date = photoPairDate ?? Self.sessionDate(for: insta360RecordingMaster ?? file)
        let session = sessions.first { $0.date == date } ?? hiddenSessions[date]
        let label = folderLabel(for: session)
        let folderDate = folderDate(for: date)

        let isFootageSupportFile = organizationPreset == .footageBackup
            && !isInsta360RecordingFile
            && MediaFileHeuristics.isOptionalVideoSupportFile(file, videoPreviewJPEGPaths: videoPreviewJPEGPaths)
            && mediaSelection.includes(.video)
            && (session?.includeSidecars ?? false)
        let shouldTreatAsUnsupported = file.mediaKind == .unsupported
            || file.decision == .unsupported
            || videoPreviewJPEGPaths.contains(file.sourcePath)

        if shouldTreatAsUnsupported && !isFootageSupportFile && !isInsta360RecordingFile {
            return ImportFilePlan(
                update: JobFilePlanUpdate(
                    id: id,
                    decision: .unsupported,
                    destinationDirectory: nil,
                    plannedDestinationPath: nil,
                    copyStatus: .skipped,
                    error: "unsupported"
                ),
                willCopy: false,
                disposition: .unsupported,
                destinationPath: nil
            )
        }

        let included: Bool
        if isInsta360RecordingFile {
            included = mediaSelection.includes(.video) && (session?.includeVideos ?? true)
        } else if isFootageSupportFile {
            included = true
        } else {
            switch file.mediaKind {
            case .photo:
                included = mediaSelection.includes(.photo) && (session?.includePhotos ?? true)
            case .video:
                included = mediaSelection.includes(.video) && (session?.includeVideos ?? true)
            case .unsupported:
                included = false
            }
        }

        guard included else {
            return Self.excludedPlan(file: file, id: id)
        }

        let knownSource: KnownFileSource?
        let historyMatched: Bool
        // Use the scan's history label for unchecked files. They do not need to be revalidated.
        let historyMatch = excludedByFileSelection ? nil : refreshedHistoryMatch
        switch historyMatch {
        case .known(let source) where source != .portableLedger || file.portableReceiptOverride != true:
            knownSource = source
            historyMatched = true
        case .unmatched, .known:
            knownSource = nil
            historyMatched = false
        case nil:
            knownSource = file.knownSource
            historyMatched = file.decision == .known && file.knownSource != .destination
        }
        let recovery = insta360Recovery?.recording(for: file.sourcePath)
        let knownFromImportHistory = recovery == nil && historyMatched && file.reimportRequested != true
        // Keep the re-import action available on unchecked files with an import history.
        if knownFromImportHistory && (!isInsta360RecordingFile || excludedByFileSelection) {
            let destinationDirectory = excludedByFileSelection ? nil : file.destinationDirectory
            let destinationPath = excludedByFileSelection ? nil : file.plannedDestinationPath
            return ImportFilePlan(
                update: JobFilePlanUpdate(
                    id: id,
                    decision: .known,
                    destinationDirectory: destinationDirectory,
                    plannedDestinationPath: destinationPath,
                    copyStatus: .skipped,
                    error: excludedByFileSelection ? ImportPlanExclusion.fileSelection.rawValue : nil,
                    knownSource: knownSource
                ),
                willCopy: false,
                disposition: .known(knownSource),
                destinationPath: destinationPath,
                isExcludedByFileSelection: excludedByFileSelection
            )
        }

        if excludedByFileSelection {
            return Self.excludedPlan(file: file, id: id, byFileSelection: true)
        }

        if let recovery, !recovery.allMastersPresent {
            return ImportFilePlan(
                update: nil, willCopy: false, disposition: .notReady, destinationPath: nil
            )
        }
        let planner = DestinationPlanner()
        let destinationMediaKind: MediaKind
        if isInsta360RecordingFile {
            destinationMediaKind = .video
        } else {
            destinationMediaKind = isFootageSupportFile ? .unsupported : file.mediaKind
        }
        let originalFolder = useOriginalInsta360Folders ? recovery?.originalFolder : nil
        let completedDestination = completedInsta360Folder.flatMap { folder -> URL? in
            let destination = folder.appendingPathComponent(file.filename)
            return recovery?.hasVerifiedCopy(of: file, at: destination) == true ? destination : nil
        }
        let recoveredDestination = completedDestination ?? originalFolder?.appendingPathComponent(file.filename)
        guard let destinationURL = recoveredDestination ?? planner.destinationURL(
            filename: file.filename,
            mediaKind: destinationMediaKind,
            captureDate: folderDate,
            sessionLabel: label,
            roots: roots,
            organizationPreset: organizationPreset,
            folderGrouping: folderGrouping,
            relativePath: file.relativePath,
            volumeName: volumeName
        ) else {
            return ImportFilePlan(
                update: JobFilePlanUpdate(
                    id: id,
                    decision: file.decision,
                    destinationDirectory: nil,
                    plannedDestinationPath: nil,
                    copyStatus: .skipped,
                    error: "no_destination"
                ),
                willCopy: false,
                disposition: .noDestination,
                destinationPath: nil
            )
        }

        if let rememberedPath = rememberedDestinationMatches[id] {
            let match = URL(fileURLWithPath: rememberedPath)
            // A date edit can rename the planned folder. Recheck the remembered copy in the current destination root.
            if let recovery {
                if recoveredDestination?.path == match.path, recovery.hasVerifiedCopy(of: file, at: match) {
                    return Self.destinationMatchPlan(id: id, at: match, isInsta360RescanMember: true,
                                                     isDeferredByDestinationMatch: true)
                }
            } else if destinationRootContains(match, mediaKind: destinationMediaKind),
                      case .skip(_, let reason) = ConflictResolver().resolveDestination(
                          candidate: match, expectedFingerprint: Self.destinationFingerprint(for: file),
                          allowsRename: false, rejectingMatchesAt: file.unverifiedDestinationPaths
                      ) {
                return Self.destinationMatchPlan(id: id, at: match, reason: reason, isDeferredByDestinationMatch: true)
            }
            return Self.excludedPlan(file: file, id: id, isDeferredByDestinationMatch: true)
        }

        if recovery?.hasVerifiedCopy(of: file, at: destinationURL) == true {
            return Self.destinationMatchPlan(id: id, at: destinationURL, isInsta360RescanMember: true)
        }

        if knownFromImportHistory {
            return ImportFilePlan(
                update: JobFilePlanUpdate(
                    id: id,
                    decision: .known,
                    destinationDirectory: destinationURL.deletingLastPathComponent().path,
                    plannedDestinationPath: destinationURL.path,
                    copyStatus: .skipped,
                    error: nil,
                    knownSource: knownSource
                ),
                willCopy: false,
                disposition: .known(knownSource),
                destinationPath: destinationURL.path
            )
        }

        return Self.resolvedPlan(
            file: file,
            id: id,
            destinationURL: destinationURL,
            preservesProprietaryFilename: isInsta360RecordingFile || Insta360ClipDetector.isProprietaryRecordingFile(file),
            isSupportFile: isFootageSupportFile || isInsta360Proxy,
            isInsta360RescanMember: recovery != nil,
            reservedDestinationPaths: &reservedDestinationPaths
        )
    }

    private static func excludedPlan(
        file: JobFileRecord, id: Int64, byFileSelection: Bool = false, isDeferredByDestinationMatch: Bool = false
    ) -> ImportFilePlan {
        let reason: ImportPlanExclusion = byFileSelection ? .fileSelection : .planOptions
        return ImportFilePlan(
            update: JobFilePlanUpdate(
                id: id, decision: file.decision, destinationDirectory: nil, plannedDestinationPath: nil,
                copyStatus: .skipped, error: reason.rawValue
            ),
            willCopy: false, disposition: .excluded, destinationPath: nil,
            isExcludedByFileSelection: byFileSelection,
            isDeferredByDestinationMatch: isDeferredByDestinationMatch
        )
    }

    private func destinationRootContains(_ file: URL, mediaKind: MediaKind) -> Bool {
        let root: URL
        switch organizationPreset {
        case .classicDatedFolders: root = mediaKind == .photo ? roots.photosURL : roots.videosURL
        case .shootSessionsByDate: root = roots.photosURL
        case .footageBackup: root = roots.videosURL
        }
        let directory = file.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        return directory.pathComponents.starts(with: root.resolvingSymlinksInPath().standardizedFileURL.pathComponents)
    }

    private static func destinationFingerprint(for file: JobFileRecord) -> FileFingerprint {
        FileFingerprint.compute(
            size: file.size,
            modificationDateString: file.modificationDateString,
            identityHint: file.relativePath ?? file.filename
        )
    }

    private static func destinationMatchPlan(
        id: Int64, at url: URL, reason: String? = nil, isInsta360RescanMember: Bool = false,
        isDeferredByDestinationMatch: Bool = false
    ) -> ImportFilePlan {
        ImportFilePlan(
            update: JobFilePlanUpdate(
                id: id, decision: .known, destinationDirectory: url.deletingLastPathComponent().path,
                plannedDestinationPath: url.path, copyStatus: .skipped, error: reason, knownSource: .destination
            ),
            willCopy: false, disposition: .alreadyExists, destinationPath: url.path,
            isInsta360RescanMember: isInsta360RescanMember,
            isDeferredByDestinationMatch: isDeferredByDestinationMatch
        )
    }

    private static func resolvedPlan(
        file: JobFileRecord,
        id: Int64,
        destinationURL: URL,
        preservesProprietaryFilename: Bool,
        isSupportFile: Bool,
        isInsta360RescanMember: Bool = false,
        candidateAlreadyReserved: Bool = false,
        suffixBase: URL? = nil,
        reservedDestinationPaths: inout Set<String>
    ) -> ImportFilePlan {
        let resolver = ConflictResolver()
        switch resolver.resolveDestination(
            candidate: destinationURL,
            expectedFingerprint: destinationFingerprint(for: file),
            allowsRename: !preservesProprietaryFilename,
            rejectingMatchesAt: file.unverifiedDestinationPaths
        ) {
        case .skip(let matchedURL, let reason):
            if isInsta360RescanMember {
                return filenameConflictPlan(file: file, destinationPath: matchedURL.path)
            }
            return destinationMatchPlan(id: id, at: matchedURL, reason: reason)
        case .blocked:
            return filenameConflictPlan(file: file, destinationPath: destinationURL.path)
        case .copy(let resolvedURL):
            let batchResolution: (url: URL, reason: String?)
            if resolvedURL == destinationURL && candidateAlreadyReserved {
                batchResolution = (resolvedURL, nil)
            } else if preservesProprietaryFilename {
                let key = reservedKey(for: resolvedURL)
                guard !reservedDestinationPaths.contains(key) else {
                    return filenameConflictPlan(file: file, destinationPath: destinationURL.path)
                }
                reservedDestinationPaths.insert(key)
                batchResolution = (resolvedURL, nil)
            } else {
                batchResolution = reserveUniqueBatchDestination(
                    resolvedURL,
                    suffixBase: suffixBase,
                    reservedDestinationPaths: &reservedDestinationPaths
                )
            }
            let resolvedURL = batchResolution.url
            let isConflict = resolvedURL != destinationURL
            let disposition: ImportPlanDisposition
            if isConflict {
                disposition = .rename(
                    originalPath: destinationURL.path,
                    destinationPath: resolvedURL.path,
                    reason: batchResolution.reason ?? "destination file exists with different content"
                )
            } else if isSupportFile {
                disposition = .supportFile
            } else {
                disposition = .copy
            }
            return ImportFilePlan(
                update: JobFilePlanUpdate(
                    id: id,
                    decision: isConflict ? .conflict : .new,
                    destinationDirectory: resolvedURL.deletingLastPathComponent().path,
                    plannedDestinationPath: resolvedURL.path,
                    copyStatus: .pending,
                    error: batchResolution.reason ?? (isConflict ? "destination file exists with different content" : nil)
                ),
                willCopy: true,
                disposition: disposition,
                destinationPath: resolvedURL.path,
                isInsta360RescanMember: isInsta360RescanMember
            )
        }
    }

    private static func filenameConflictPlan(
        file: JobFileRecord,
        destinationPath: String?
    ) -> ImportFilePlan {
        let destinationURL = destinationPath.map { URL(fileURLWithPath: $0, isDirectory: false) }
        return ImportFilePlan(
            update: file.id.map {
                JobFilePlanUpdate(
                    id: $0,
                    decision: .conflict,
                    destinationDirectory: destinationURL?.deletingLastPathComponent().path,
                    plannedDestinationPath: destinationPath,
                    copyStatus: .skipped,
                    error: "destination_filename_conflict"
                )
            },
            willCopy: false,
            disposition: .filenameConflict(destinationPath: destinationPath ?? ""),
            destinationPath: destinationPath
        )
    }

    private func folderLabel(for session: ImportPlanSession?) -> String {
        if folderGrouping == .oneShootFolder {
            return fallbackLocation.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? sessions.first?.label.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                ?? "Untitled"
        }

        return session?.label.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? fallbackLocation.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? "Untitled"
    }

    private func folderDate(for date: String) -> String {
        switch folderGrouping {
        case .byDay:
            return date
        case .oneShootFolder:
            let dateRange = Self.dateRangeTitle(for: sessions.map(\.date))
            return dateRange == "Undated" ? date : dateRange
        }
    }

    private static func reserveUniqueBatchDestination(
        _ url: URL,
        suffixBase: URL?,
        reservedDestinationPaths: inout Set<String>
    ) -> (url: URL, reason: String?) {
        let key = reservedKey(for: url)
        if !reservedDestinationPaths.contains(key) {
            reservedDestinationPaths.insert(key)
            return (url, nil)
        }

        let base = suffixBase ?? url
        let directory = base.deletingLastPathComponent()
        let stem = base.deletingPathExtension().lastPathComponent
        let ext = base.pathExtension
        var counter = 1

        while true {
            let suffix = ext.isEmpty ? "" : ".\(ext)"
            let next = directory.appendingPathComponent("\(stem)-copy-\(counter)\(suffix)", isDirectory: false)
            let nextKey = reservedKey(for: next)
            if !reservedDestinationPaths.contains(nextKey)
                && !ConflictResolver.destinationEntryExists(at: next) {
                reservedDestinationPaths.insert(nextKey)
                return (next, "destination file name repeats in this import")
            }
            counter += 1
        }
    }

    private static func reservedKey(for url: URL) -> String {
        url.standardizedFileURL.path.lowercased(with: Locale(identifier: "en_US_POSIX"))
    }

    public static func sessionDate(for file: JobFileRecord) -> String {
        if let captureDate = file.captureDate, !captureDate.isEmpty {
            return captureDate
        }
        return String(file.modificationDateString.prefix(10))
    }

    public static func dateRangeTitle(for dates: [String]) -> String {
        let sortedDates = Array(Set(dates.filter { !$0.isEmpty })).sorted()
        guard let first = sortedDates.first else {
            return "Undated"
        }
        guard let last = sortedDates.last, last != first else {
            return first
        }
        return "\(first) to \(last)"
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
