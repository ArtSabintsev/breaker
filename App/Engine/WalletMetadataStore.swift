import Darwin
import Foundation
import OSLog
import WalletCore

/// Local encrypted-at-rest persistence for per-wallet, per-network `WalletLabels`
/// (transaction notes, UTXO notes, address notes, and frozen UTXO outpoints).
///
/// Security & storage invariants:
/// - Stored strictly under `Application Support/Breaker/WalletMetadata/`, NEVER `UserDefaults`.
/// - Scoped strictly by `(walletID, AppNetwork)` so Testnet4/Signet data never leaks into Mainnet.
/// - Atomic write (`O_CREAT | O_EXCL | O_NOFOLLOW`, `0600` permissions, `fsync`, `rename`) with
///   `FileProtectionType.complete` on iOS and `URLResourceValues.isExcludedFromBackup = true`
///   (device-only, never synced to iCloud).
/// - Never logs label text or private metadata.
enum WalletMetadataStore {
    private static let logger = Logger(subsystem: "com.artsabintsev.breaker", category: "WalletMetadata")
    /// Hard cap on metadata file size read/written on disk (6 MB).
    private static let maxMetadataFileBytes = 6 * 1_024 * 1_024

    private static func metadataDirectoryURL(create: Bool) throws -> URL {
        let fm = FileManager.default
        let appSupport = try fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: create
        )
        let breakerDir = appSupport.appendingPathComponent("Breaker", isDirectory: true)
        let dir = breakerDir.appendingPathComponent("WalletMetadata", isDirectory: true)

        if create {
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            var excludedBreaker = breakerDir
            var excludedDir = dir
            try? excludedBreaker.setResourceValues(resourceValues)
            try? excludedDir.setResourceValues(resourceValues)
            #if os(iOS)
            try? fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: dir.path)
            #else
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            #endif
        }
        return dir
    }

    private static func fileURL(for scope: WalletMetadataScope, createDirectory: Bool) throws -> URL {
        let dir = try metadataDirectoryURL(create: createDirectory)
        return dir.appendingPathComponent(scope.storageFileName, isDirectory: false)
    }

    /// Result of reading per-wallet metadata from disk, distinguishing a genuinely absent file
    /// from a transient read/decode failure so callers fail closed against destructive overwrites.
    enum LoadResult: Sendable {
        case loaded(WalletLabels)
        case notFound
        case failed
    }

    /// Loads and re-validates `WalletLabels` for `(walletID, network)`, returning `.notFound` only
    /// when no metadata file exists on disk and `.failed` on any I/O, File Protection lock, size,
    /// or JSON decode failure.
    static func loadResult(walletID: UUID, network: AppNetwork) -> LoadResult {
        let scope = WalletMetadataScope(walletID: walletID, network: network)
        guard let url = try? fileURL(for: scope, createDirectory: false) else {
            return .failed
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else {
            return .notFound
        }
        guard let attributes = try? fm.attributesOfItem(atPath: url.path),
              let fileSize = (attributes[.size] as? NSNumber)?.intValue,
              fileSize > 0,
              fileSize <= maxMetadataFileBytes
        else {
            logger.error("Wallet metadata file attributes or size check failed")
            return .failed
        }
        do {
            let data = try Data(contentsOf: url)
            let decoded = try JSONDecoder().decode(WalletLabels.self, from: data)
            return .loaded(decoded)
        } catch {
            logger.error("Wallet metadata read or decode failed")
            return .failed
        }
    }

    /// Loads and re-validates `WalletLabels` for `(walletID, network)`, returning an empty store
    /// if no file exists or if the file cannot be read.
    static func load(walletID: UUID, network: AppNetwork) -> WalletLabels {
        switch loadResult(walletID: walletID, network: network) {
        case .loaded(let labels):
            return labels
        case .notFound, .failed:
            return WalletLabels()
        }
    }

    /// Atomically persists `labels` for `(walletID, network)` with iOS Complete File Protection
    /// and `isExcludedFromBackup = true`. Removes the file cleanly when `labels.isEmpty`.
    static func save(_ labels: WalletLabels, walletID: UUID, network: AppNetwork) throws {
        let scope = WalletMetadataScope(walletID: walletID, network: network)
        let fm = FileManager.default

        if labels.isEmpty {
            if let url = try? fileURL(for: scope, createDirectory: false), fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
            }
            return
        }

        let destinationURL = try fileURL(for: scope, createDirectory: true)
        let data = try JSONEncoder().encode(labels)
        guard data.count <= maxMetadataFileBytes else {
            logger.error("Wallet metadata payload exceeded size limit")
            throw WalletLabelError.recordLimitExceeded(maxRecords: WalletLabels.maximumRecordCount)
        }
        try writeProtectedJSONAtomically(data, to: destinationURL)
    }

    /// Deletes metadata files for `walletID` across ALL Bitcoin networks (Mainnet, Testnet4, Signet).
    static func deleteAllNetworks(for walletID: UUID) {
        let fm = FileManager.default
        for network in AppNetwork.allCases {
            let scope = WalletMetadataScope(walletID: walletID, network: network)
            if let url = try? fileURL(for: scope, createDirectory: false), fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
            }
        }
    }

    /// Deletes all per-wallet metadata files on full device wipe or reinstall wipe.
    static func deleteAll() {
        let fm = FileManager.default
        guard let dir = try? metadataDirectoryURL(create: false), fm.fileExists(atPath: dir.path) else {
            return
        }
        try? fm.removeItem(at: dir)
    }

    private static func writeProtectedJSONAtomically(_ data: Data, to destinationURL: URL) throws {
        let fm = FileManager.default
        let dir = destinationURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dir.path) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var excludedDir = dir
        try? excludedDir.setResourceValues(resourceValues)

        let tempURL = dir.appendingPathComponent(".tmp-\(UUID().uuidString)-\(destinationURL.lastPathComponent)")
        let fd = tempURL.path.withCString { cPath in
            Darwin.open(cPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        }
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var writeError: Error?
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    writeError = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    break
                }
                written += n
            }
        }
        if writeError == nil, Darwin.fsync(fd) != 0 {
            writeError = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let closeResult = Darwin.close(fd)

        if let writeError {
            _ = Darwin.unlink(tempURL.path)
            throw writeError
        }
        if closeResult != 0 {
            _ = Darwin.unlink(tempURL.path)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        #if os(iOS)
        try? fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: tempURL.path)
        #endif
        var excludedTemp = tempURL
        try? excludedTemp.setResourceValues(resourceValues)

        if Darwin.rename(tempURL.path, destinationURL.path) != 0 {
            let renameErrno = errno
            _ = Darwin.unlink(tempURL.path)
            throw POSIXError(POSIXErrorCode(rawValue: renameErrno) ?? .EIO)
        }

        var excludedDest = destinationURL
        try? excludedDest.setResourceValues(resourceValues)
    }
}
