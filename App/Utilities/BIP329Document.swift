import CoreTransferable
import Darwin
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import WalletCore

extension UTType {
    /// BIP-329 JSON Lines (`.jsonl`) content type, falling back safely to plain text.
    static let bip329JSONL: UTType = UTType(filenameExtension: "jsonl", conformingTo: .plainText) ?? .plainText
}

/// SwiftUI `FileDocument` wrapper for exporting BIP-329 `.jsonl` wallet labels via `.fileExporter`
/// (`NSSavePanel` on macOS, Files on iOS/iPadOS).
struct BIP329ExportDocument: FileDocument, Sendable {
    static var readableContentTypes: [UTType] { [.bip329JSONL, .plainText, .json] }
    static var writableContentTypes: [UTType] { [.bip329JSONL, .plainText] }

    let content: String

    init(content: String) {
        self.content = content
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents,
              let text = String(data: data, encoding: .utf8)
        else {
            throw CocoaError(.fileReadCorruptFile)
        }
        self.content = text
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(content.utf8))
    }
}

/// `Transferable` wrapper for sharing BIP-329 `.jsonl` label exports via `ShareLink` on iOS/iPadOS
/// with a deterministic `.jsonl` filename. Serializes lazily inside `DataRepresentation` so
/// SwiftUI view body re-renders never sort or JSON-encode labels eagerly on `@MainActor`.
struct BIP329TransferableFile: Transferable, Sendable {
    let filename: String
    let labels: WalletLabels
    let origin: String?

    init(filename: String, labels: WalletLabels, origin: String? = nil) {
        self.filename = filename
        self.labels = labels
        self.origin = origin
    }

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .bip329JSONL) { file in
            BIP329Codec.exportData(file.labels, origin: file.origin)
        }
        .suggestedFileName { file in
            file.filename
        }
    }
}

/// Safe security-scoped reader for user-selected BIP-329 `.jsonl` files that rejects
/// non-regular files (FIFOs/special devices/symlinks) and enforces
/// `BIP329Codec.maxImportFileBytes` with a bounded `read(upToCount:)` syscall.
enum BIP329FileReader {
    static func readImportData(from url: URL) throws -> Data {
        let didStartAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didStartAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }
        guard url.isFileURL else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        if let fileSize = values.fileSize, fileSize > BIP329Codec.maxImportFileBytes {
            throw BIP329Error.fileTooLarge(maxBytes: BIP329Codec.maxImportFileBytes)
        }

        // Open non-blocking without following symlinks and verify S_ISREG via fstat to prevent
        // TOCTOU swaps or blocking on FIFOs/device nodes.
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        }
        guard fd >= 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        var statBuf = stat()
        guard fstat(fd, &statBuf) == 0, (statBuf.st_mode & S_IFMT) == S_IFREG else {
            close(fd)
            throw CocoaError(.fileReadCorruptFile)
        }
        if statBuf.st_size > Int64(BIP329Codec.maxImportFileBytes) {
            close(fd)
            throw BIP329Error.fileTooLarge(maxBytes: BIP329Codec.maxImportFileBytes)
        }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let data = try handle.read(upToCount: BIP329Codec.maxImportFileBytes + 1) ?? Data()
        guard data.count <= BIP329Codec.maxImportFileBytes else {
            throw BIP329Error.fileTooLarge(maxBytes: BIP329Codec.maxImportFileBytes)
        }
        return data
    }
}
