import Foundation

public enum SDImportError: Error, Equatable, Sendable {
    case missingApplicationSupportDirectory
    case missingApplicationGroupContainer(String)
    case invalidLegacyState(URL)
    case invalidDatabaseValue(column: String, value: String)
    case unsupportedMediaExtension(String)
    case missingFileAttributes(URL)
    case sourceFileMissing(URL)
    case sourceVolumeUnavailable
    case missingDestinationDirectory(Int64?)
    case destinationFilenameConflict(String)
    case reviewedDestinationChanged
    case reviewedSourceChanged
    case insta360RescanCopyChanged
    case insufficientDestinationSpace(path: String, requiredBytes: Int64, availableBytes: Int64)
    case copySizeMismatch(expected: Int64, actual: Int64)
    case copyPreservedAt(URL)
    case partialCopyMayRemain(URL)
    case unconfirmedCopyAt(URL)
    case recoveryFolderUnavailable(URL)
    case recoveryFileUnavailable(URL)
    case cleanupHistoryPending
    indirect case cleanupHistoryUpdateFailed(warning: SDImportError, reason: String)
    indirect case cleanupReportsPending(warning: SDImportError, reason: String)
    case jobNotFound(String)
    case invalidArgument(String)
    case fileSystemError(operation: String, path: String, code: Int32)
    case cancelled

    public var isCopyCleanupWarning: Bool {
        switch self {
        case .recoveryFolderUnavailable, .recoveryFileUnavailable, .cleanupHistoryPending: true
        default: retainedCopyLocation != nil
        }
    }

    var retainedCopyLocation: URL? {
        switch self {
        case .cleanupHistoryUpdateFailed(let warning, _), .cleanupReportsPending(let warning, _):
            warning.retainedCopyLocation
        case .copyPreservedAt(let url), .partialCopyMayRemain(let url), .unconfirmedCopyAt(let url): url
        default: nil
        }
    }
}

extension SDImportError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .missingApplicationSupportDirectory:
            L10n.tr("The application support folder is unavailable.")
        case .missingApplicationGroupContainer:
            L10n.tr("The shared application folder is unavailable.")
        case .invalidLegacyState:
            L10n.tr("The previous import history could not be read.")
        case .invalidDatabaseValue:
            L10n.tr("The import database contains an invalid value.")
        case .unsupportedMediaExtension(let value):
            L10n.tr("Unsupported media extension: \(value)")
        case .missingFileAttributes(let url):
            L10n.tr("Could not read file information: \(url.path)")
        case .sourceFileMissing(let url):
            L10n.tr("Source file missing: \(url.path)")
        case .sourceVolumeUnavailable:
            L10n.tr("Card is not mounted")
        case .missingDestinationDirectory:
            L10n.tr("The destination folder is unavailable.")
        case .destinationFilenameConflict:
            L10n.tr("Conflicts")
        case .reviewedDestinationChanged, .insta360RescanCopyChanged:
            L10n.tr("The import plan changed. Review it before copying.")
        case .reviewedSourceChanged:
            L10n.tr("Source changed since scan; scan again")
        case .insufficientDestinationSpace(let path, let required, let available):
            L10n.tr("Not enough space in \(path). Need \(L10n.fileSize(required)), available \(L10n.fileSize(available)).")
        case .copySizeMismatch(let expected, let actual):
            L10n.tr("Copy verification failed: expected \(expected) bytes, found \(actual) bytes.")
        case .copyPreservedAt(let url):
            L10n.tr("A file was preserved during cleanup. You can find it at \(url.path).")
        case .partialCopyMayRemain(let url):
            L10n.tr("A partial file may remain at \(url.path).")
        case .unconfirmedCopyAt(let url):
            L10n.tr("The import stopped before this file was confirmed. Review the file at \(url.path).")
        case .recoveryFolderUnavailable(let url):
            L10n.tr("Cleanup could not access the folder at \(url.path). Restore access and try again.")
        case .recoveryFileUnavailable(let url):
            L10n.tr("Cleanup could not read information about the file at \(url.path). Check the file’s permissions and try again.")
        case .cleanupHistoryPending:
            L10n.tr("Copy cleanup finished. SD Import will retry updating History.")
        case .cleanupHistoryUpdateFailed(let warning, let reason):
            warning.localizedDescription + "\n" + L10n.tr("Import History could not be updated. \(reason)")
        case .cleanupReportsPending(let warning, let reason):
            warning.localizedDescription + "\n" + L10n.tr("The import reports could not be updated. \(reason) SD Import will retry on the next launch.")
        case .jobNotFound(let id):
            L10n.tr("Import job not found: \(id)")
        case .invalidArgument(let message):
            L10n.storedMessage(message)
        case .fileSystemError(_, let path, let code):
            L10n.tr("Could not access \(path): \(NSError(domain: NSPOSIXErrorDomain, code: Int(code)).localizedDescription)")
        case .cancelled:
            L10n.tr("Operation cancelled")
        }
    }
}
