import Foundation
import OSLog

/// Diagnostic breakdown of the three independent local-install markers checked at launch.
///
/// Clean-slate Keychain auto-wipe MUST ONLY run when `isVerifiedFreshInstall` is `true`
/// (all three markers absent AND the app container filesystem is cleanly accessible).
struct InstallSentinelStatus: Equatable, Sendable {
    /// `true` when `UserDefaults` carries the install-initialized flag or legacy existing-install keys.
    let hasUserDefaultsMarker: Bool
    /// `true` when `Application Support/Breaker/install.sentinel` exists on disk.
    let hasSentinelFile: Bool
    /// `true` when at least one local BDK `.sqlite` wallet database exists under
    /// `Application Support/Breaker/wallets/` (or was reported by an external check).
    let hasLocalDatabase: Bool
    /// `true` when the local Application Support container was inspected without unexpected I/O errors.
    /// When `false`, `isVerifiedFreshInstall` fails safe (`false`) so transient OS errors never false-wipe.
    let filesystemAccessible: Bool

    /// `true` iff ALL three local install markers are absent and the app container was cleanly readable.
    ///
    /// - Fresh install / iOS delete-and-reinstall: all three markers are absent -> `true` (wipe surviving Keychain).
    /// - iOS "Offload Unused Apps" restore: `UserDefaults` and `Application Support` are preserved -> `false`.
    /// - Transient `UserDefaults` reset/glitch: sentinel file and/or `.sqlite` DB remain -> `false`.
    /// - Upgrade from an earlier Breaker build before `install.sentinel` existed: `UserDefaults` and/or `.sqlite` remain -> `false`.
    var isVerifiedFreshInstall: Bool {
        filesystemAccessible
            && !hasUserDefaultsMarker
            && !hasSentinelFile
            && !hasLocalDatabase
    }

    /// `true` when at least one local install marker is present.
    var isExistingInstall: Bool {
        hasUserDefaultsMarker || hasSentinelFile || hasLocalDatabase
    }
}

/// Triple-redundant local install sentinel and backup-exclusion utility for Breaker.
///
/// Prevents two opposing failure modes:
/// 1. **Reinstall bypass**: On iOS, deleting and reinstalling an app deletes its sandbox
///    (`UserDefaults` + `Application Support`) while leaving Keychain items behind. When all
///    three local markers are absent, Breaker recognizes a verified fresh reinstall and wipes
///    surviving Keychain items (seeds, local RPC credentials, and Travel Lock items).
/// 2. **False-positive Keychain wipe**: Because `UserDefaults` alone can occasionally experience
///    transient OS plist glitches, Breaker requires ALL three markers (`UserDefaults`,
///    `Application Support/Breaker/install.sentinel`, and BDK `.sqlite` files under
///    `Application Support/Breaker/wallets/`) to be absent AND the filesystem to be cleanly
///    accessible before triggering auto-wipe.
///
/// Also provides `ensureExcludedFromBackup(_:)` to mark Breaker's local storage with
/// `URLResourceValues.isExcludedFromBackup = true` so sentinel files, address books, labels,
/// and wallet databases never leak into iCloud or Finder backups.
final class InstallSentinel: @unchecked Sendable {
    /// Primary `UserDefaults` boolean key indicating this app install has been initialized.
    static let installInitializedDefaultsKey = "breaker.installInitialized"

    /// Legacy `UserDefaults` keys written by earlier Breaker builds prior to `install.sentinel`.
    /// Checking these ensures existing users upgrading to a build with `InstallSentinel` are
    /// never mistaken for a fresh reinstall.
    static let legacyInstallDefaultsKeys: [String] = [
        "breaker.serverConfiguration",
        "breaker.walletProfiles",
        "breaker.completedFullScans",
        "breaker.completedFullScans.gap101",
        "breaker.lastSyncedAtByKey",
    ]

    /// Subdirectory name under `Application Support`.
    static let breakerDirectoryName = "Breaker"

    /// Dedicated local sentinel filename under `Application Support/Breaker/`.
    static let sentinelFileName = "install.sentinel"

    /// Subdirectory under `Application Support/Breaker/` containing BDK `.sqlite` databases.
    static let walletsSubdirectoryName = "wallets"

    private static let logger = Logger(subsystem: "com.artsabintsev.breaker", category: "InstallSentinel")

    private let userDefaults: UserDefaults
    private let fileManager: FileManager
    private let customApplicationSupportDirectory: URL?

    /// Creates an `InstallSentinel` instance.
    ///
    /// - Parameters:
    ///   - userDefaults: `UserDefaults` store to inspect/mark (defaults to `.standard`).
    ///   - fileManager: `FileManager` instance for filesystem checks (defaults to `.default`).
    ///   - applicationSupportDirectory: Optional override directory for deterministic testing;
    ///     when `nil`, resolves the system `.applicationSupportDirectory` in `.userDomainMask`.
    init(
        userDefaults: UserDefaults = .standard,
        fileManager: FileManager = .default,
        applicationSupportDirectory: URL? = nil
    ) {
        self.userDefaults = userDefaults
        self.fileManager = fileManager
        self.customApplicationSupportDirectory = applicationSupportDirectory
    }

    // MARK: - Triple-Redundant Install Status Check

    /// Evaluates all three local install markers without mutating disk or `UserDefaults`.
    ///
    /// - Parameter hasExternalLocalDatabase: Optional caller-supplied result (e.g., from
    ///   `BDKWalletEngine.hasAnyLocalDatabase()`); OR'd with the local `Breaker/wallets/*.sqlite` scan.
    func evaluateStatus(hasExternalLocalDatabase: Bool = false) -> InstallSentinelStatus {
        let hasDefaults = hasUserDefaultsInstallMarker()

        guard let appSupport = resolveApplicationSupportDirectory(createIfMissing: false) else {
            Self.logger.error("Application Support directory could not be resolved; failing safe against auto-wipe")
            return InstallSentinelStatus(
                hasUserDefaultsMarker: hasDefaults,
                hasSentinelFile: false,
                hasLocalDatabase: hasExternalLocalDatabase,
                filesystemAccessible: false
            )
        }

        let breakerDir = appSupport.appendingPathComponent(Self.breakerDirectoryName, isDirectory: true)
        let sentinelURL = breakerDir.appendingPathComponent(Self.sentinelFileName, isDirectory: false)
        let hasSentinel = fileManager.fileExists(atPath: sentinelURL.path)

        let (hasDiskDB, dbCheckReadable) = checkLocalBDKDatabases(in: breakerDir)

        return InstallSentinelStatus(
            hasUserDefaultsMarker: hasDefaults,
            hasSentinelFile: hasSentinel,
            hasLocalDatabase: hasExternalLocalDatabase || hasDiskDB,
            filesystemAccessible: dbCheckReadable
        )
    }

    /// Convenience wrapper returning `true` iff this launch is a verified fresh install/reinstall
    /// where all three local install markers are absent and the filesystem is cleanly accessible.
    ///
    /// Fast-paths to `false` when `hasExternalLocalDatabase` or the `UserDefaults` marker is already
    /// present, avoiding synchronous filesystem enumeration on returning app launches.
    func isVerifiedFreshInstall(hasExternalLocalDatabase: Bool = false) -> Bool {
        if hasExternalLocalDatabase || hasUserDefaultsInstallMarker() {
            return false
        }
        return evaluateStatus(hasExternalLocalDatabase: false).isVerifiedFreshInstall
    }

    /// Marks the current app installation as initialized across BOTH `UserDefaults` and
    /// `Application Support/Breaker/install.sentinel` (with `isExcludedFromBackup = true`).
    ///
    /// Safe to call repeatedly (idempotent) to heal a missing marker after an upgrade or OS glitch.
    func markInstallInitialized() {
        userDefaults.set(true, forKey: Self.installInitializedDefaultsKey)

        guard let appSupport = resolveApplicationSupportDirectory(createIfMissing: true) else {
            Self.logger.error("Could not resolve Application Support directory while writing install sentinel")
            return
        }

        let breakerDir = appSupport.appendingPathComponent(Self.breakerDirectoryName, isDirectory: true)
        let sentinelURL = breakerDir.appendingPathComponent(Self.sentinelFileName, isDirectory: false)

        var dirAttrs: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        #if os(iOS)
        dirAttrs[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif

        do {
            if !fileManager.fileExists(atPath: breakerDir.path) {
                try fileManager.createDirectory(
                    at: breakerDir,
                    withIntermediateDirectories: true,
                    attributes: dirAttrs
                )
            }
            try? fileManager.setAttributes(dirAttrs, ofItemAtPath: breakerDir.path)
            Self.ensureExcludedFromBackup(breakerDir)

            if !fileManager.fileExists(atPath: sentinelURL.path) {
                // Non-secret static marker payload (zero wallet data or personal identifiers).
                let payload = Data("breaker-install-sentinel-v1\n".utf8)
                var writeOptions: Data.WritingOptions = [.atomic]
                #if os(iOS)
                writeOptions.insert(.completeFileProtectionUntilFirstUserAuthentication)
                #endif
                try payload.write(to: sentinelURL, options: writeOptions)
            }
            var fileAttrs: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
            #if os(iOS)
            fileAttrs[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
            #endif
            try? fileManager.setAttributes(fileAttrs, ofItemAtPath: sentinelURL.path)
            Self.ensureExcludedFromBackup(sentinelURL)
        } catch {
            Self.logger.error("Failed to persist install sentinel file: \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Returns the expected file URL of `Application Support/Breaker/install.sentinel`, if resolvable.
    func sentinelFileURL() -> URL? {
        resolveApplicationSupportDirectory(createIfMissing: false)?
            .appendingPathComponent(Self.breakerDirectoryName, isDirectory: true)
            .appendingPathComponent(Self.sentinelFileName, isDirectory: false)
    }

    // MARK: - iCloud & Finder Backup Exclusion

    /// Sets `URLResourceValues.isExcludedFromBackup = true` on `url` so Breaker local files
    /// (sentinel, saved addresses, wallet metadata, and BDK SQLite databases) never leak into
    /// iCloud or Finder/iTunes backups.
    ///
    /// - Parameter url: Existing file or directory URL to exclude from backups.
    /// - Returns: `true` if the exclusion flag was applied successfully, `false` otherwise.
    @discardableResult
    static func ensureExcludedFromBackup(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return false
        }
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try mutableURL.setResourceValues(values)
            return true
        } catch {
            logger.error("Failed to set isExcludedFromBackup on local storage path: \(error.localizedDescription, privacy: .private)")
            return false
        }
    }

    /// Applies `isExcludedFromBackup = true` across Breaker's known local `Application Support`
    /// directories and files whenever they exist on disk.
    func ensureBreakerStorageExcludedFromBackup() {
        guard let appSupport = resolveApplicationSupportDirectory(createIfMissing: false) else {
            return
        }
        let breakerDir = appSupport.appendingPathComponent(Self.breakerDirectoryName, isDirectory: true)
        let pathsToExclude: [URL] = [
            breakerDir,
            breakerDir.appendingPathComponent(Self.sentinelFileName, isDirectory: false),
            breakerDir.appendingPathComponent(Self.walletsSubdirectoryName, isDirectory: true),
            breakerDir.appendingPathComponent("WalletMetadata", isDirectory: true),
            breakerDir.appendingPathComponent("saved-addresses.v1.json", isDirectory: false),
            appSupport.appendingPathComponent("BreakerTor", isDirectory: true),
        ]
        for url in pathsToExclude {
            Self.ensureExcludedFromBackup(url)
        }
    }

    // MARK: - Private Helpers

    private func hasUserDefaultsInstallMarker() -> Bool {
        if userDefaults.bool(forKey: Self.installInitializedDefaultsKey) {
            return true
        }
        return Self.legacyInstallDefaultsKeys.contains { key in
            userDefaults.object(forKey: key) != nil
        }
    }

    private func resolveApplicationSupportDirectory(createIfMissing: Bool) -> URL? {
        if let customApplicationSupportDirectory {
            if createIfMissing && !fileManager.fileExists(atPath: customApplicationSupportDirectory.path) {
                try? fileManager.createDirectory(
                    at: customApplicationSupportDirectory,
                    withIntermediateDirectories: true
                )
            }
            return customApplicationSupportDirectory
        }
        return try? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: createIfMissing
        )
    }

    private func checkLocalBDKDatabases(in breakerDir: URL) -> (hasDatabase: Bool, readable: Bool) {
        let walletsDir = breakerDir.appendingPathComponent(Self.walletsSubdirectoryName, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: walletsDir.path, isDirectory: &isDirectory) else {
            // Directory genuinely does not exist on a fresh install.
            return (hasDatabase: false, readable: true)
        }
        guard isDirectory.boolValue else {
            return (hasDatabase: false, readable: false)
        }
        do {
            let entries = try fileManager.contentsOfDirectory(atPath: walletsDir.path)
            let hasSQLite = entries.contains { $0.hasSuffix(".sqlite") }
            return (hasDatabase: hasSQLite, readable: true)
        } catch {
            // Existing wallets directory could not be read — fail safe so we never false-wipe.
            Self.logger.error("Failed to enumerate wallets directory during install check: \(error.localizedDescription, privacy: .private)")
            return (hasDatabase: false, readable: false)
        }
    }
}
