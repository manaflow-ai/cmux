public import CmuxNextCompat

public typealias FileOpenFailure = CmuxNextCompat.FileOpenFailure
public typealias FileSaveFailure = CmuxNextCompat.FileSaveFailure
public typealias FileReadOnlyReason = CmuxNextCompat.FileReadOnlyReason
public typealias FileSnapshot = CmuxNextCompat.FileSnapshot
public typealias FileSaveResult = CmuxNextCompat.FileSaveResult
public typealias FilePageFiles = CmuxNextCompat.FilePageFiles
public typealias FilePageWatching = CmuxNextCompat.FilePageWatching
#if canImport(CryptoKit) && canImport(Darwin)
public typealias FileDocument = CmuxNextCompat.FileDocument
#endif
