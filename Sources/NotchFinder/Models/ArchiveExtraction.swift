import AppKit
import Compression
import Darwin
import Foundation
import UniformTypeIdentifiers

enum ArchiveExtraction {
    static let archiveUtilityBundleIdentifier = "com.apple.archiveutility"
    private static let quarantineAttribute = "com.apple.quarantine"

    enum Format: Equatable, Sendable {
        case zip
        case tar
        case appleArchive
        case gzipSingle(outputName: String)
        case bzip2Single(outputName: String)
        case xzSingle(outputName: String)
    }

    enum Outcome: Sendable {
        case extracted(URL, FileReversal)
        case requiresExternalApplication
    }

    private struct CompoundSuffix {
        let suffix: String
        let format: Format
    }

    private static let compoundSuffixes: [CompoundSuffix] = [
        .init(suffix: ".tar.gz", format: .tar),
        .init(suffix: ".tar.bz2", format: .tar),
        .init(suffix: ".tar.xz", format: .tar),
        .init(suffix: ".tar.lzma", format: .tar),
        .init(suffix: ".tar.z", format: .tar),
        .init(suffix: ".cpio.gz", format: .tar),
        .init(suffix: ".cpio.bz2", format: .tar),
        .init(suffix: ".cpio.xz", format: .tar),
        .init(suffix: ".cpio.z", format: .tar),
    ]

    static func defaultApplicationBundleIdentifier(for url: URL) -> String? {
        guard let appURL = NSWorkspace.shared.urlForApplication(toOpen: url) else { return nil }
        if let identifier = Bundle(url: appURL)?.bundleIdentifier {
            return identifier
        }
        if appURL.lastPathComponent == "Archive Utility.app" {
            return archiveUtilityBundleIdentifier
        }
        return nil
    }

    static func shouldExtractInPlace(
        _ url: URL,
        trashDirectory: URL? = nil,
        defaultApplicationBundleID: (URL) -> String? = defaultApplicationBundleIdentifier(for:)
    ) -> Bool {
        guard url.isFileURL, format(for: url) != nil else { return false }
        if let trashDirectory, isInsideTrash(url, trashDirectory: trashDirectory) {
            return false
        }
        let resolved = url.resolvingSymlinksInPath()
        guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isPackageKey]),
              values.isRegularFile == true,
              values.isDirectory != true,
              values.isPackage != true else {
            return false
        }
        return defaultApplicationBundleID(url) == archiveUtilityBundleIdentifier
    }

    static func format(for url: URL) -> Format? {
        let filename = url.lastPathComponent
        let lower = filename.lowercased()

        for entry in compoundSuffixes where lower.hasSuffix(entry.suffix) {
            return entry.format
        }

        let rawExtension = (filename as NSString).pathExtension
        guard !rawExtension.isEmpty else { return nil }
        let ext = rawExtension.lowercased()

        switch ext {
        case "zip":
            return .zip
        case "tar", "tgz", "taz", "tbz", "tbz2", "txz", "tlz", "cpio", "cpgz", "pax", "7z", "xar":
            return .tar
        case "aar":
            return .appleArchive
        case "gz":
            return .gzipSingle(outputName: singleStreamOutputName(for: filename, droppingExtension: rawExtension))
        case "z":
            // Only uppercase .Z is traditional UNIX compress, unless LaunchServices also identifies it as z-archive.
            if rawExtension == "Z" || UTType(filenameExtension: rawExtension)?.identifier == "public.z-archive" {
                return .gzipSingle(outputName: singleStreamOutputName(for: filename, droppingExtension: rawExtension))
            }
            return nil
        case "bz2":
            return .bzip2Single(outputName: singleStreamOutputName(for: filename, droppingExtension: rawExtension))
        case "xz", "lzma":
            return .xzSingle(outputName: singleStreamOutputName(for: filename, droppingExtension: rawExtension))
        default:
            return nil
        }
    }

    static func archiveStem(for url: URL) -> String {
        let filename = url.lastPathComponent
        let lower = filename.lowercased()
        let fallback = L10n.text("壓縮檔")

        for entry in compoundSuffixes where lower.hasSuffix(entry.suffix) {
            let endIndex = filename.index(filename.endIndex, offsetBy: -entry.suffix.count)
            let stem = String(filename[..<endIndex])
            return sanitizedStem(stem, fallback: fallback)
        }

        let stem = (filename as NSString).deletingPathExtension
        return sanitizedStem(stem, fallback: fallback)
    }

    static func extract(_ archiveURL: URL, trashLocation: FileTrash = .current) throws -> Outcome {
        let archiveName = archiveURL.lastPathComponent
        guard let detectedFormat = format(for: archiveURL) else {
            return .requiresExternalApplication
        }

        let resolvedArchive = archiveURL.resolvingSymlinksInPath()
        let values = try resolvedArchive.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isPackageKey])
        guard values.isRegularFile == true, values.isDirectory != true, values.isPackage != true else {
            throw LocalFileOperations.Failure(L10n.text("無法解壓縮「%@」", archiveName))
        }

        // Inspect header magic so renamed encrypted ZIP/RAR/AEA files never trigger interactive prompts.
        let header = try readHeader(of: resolvedArchive, maxCount: 8)
        if header.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) || header.starts(with: [0x41, 0x45, 0x41, 0x31]) {
            return .requiresExternalApplication
        }
        let hasZipMagic = header.starts(with: [0x50, 0x4B, 0x03, 0x04])
            || header.starts(with: [0x50, 0x4B, 0x05, 0x06])
            || header.starts(with: [0x50, 0x4B, 0x07, 0x08])
        let effectiveFormat: Format = hasZipMagic ? .zip : detectedFormat

        if effectiveFormat == .zip, try isEncryptedZip(at: resolvedArchive) {
            return .requiresExternalApplication
        }

        let parentFolder = archiveURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let manager = FileManager.default
        let staging = parentFolder.appendingPathComponent(".notchfinder-unzip-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? LocalFileOperations.removeCopyStaging(staging) }

        let extractedRoot = staging.appendingPathComponent("extracted", isDirectory: true)
        try manager.createDirectory(at: extractedRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755])

        let quarantine = readQuarantine(from: archiveURL) ?? readQuarantine(from: resolvedArchive)

        switch try unpack(resolvedArchive, displayName: archiveName, as: effectiveFormat, into: extractedRoot) {
        case .requiresExternalApplication:
            return .requiresExternalApplication
        case .unpacked:
            break
        }

        pruneResidualAppleDoubleFolder(in: extractedRoot)
        try sanitizeExtractedTree(at: extractedRoot, quarantine: quarantine)

        let entries = try manager.contentsOfDirectory(atPath: extractedRoot.path)
        let fallbackStem = L10n.text("壓縮檔")
        let stem = archiveStem(for: archiveURL)

        let published: URL
        if entries.count == 1, let single = entries.first, isValidSingleEntryName(single) {
            let draft = extractedRoot.appendingPathComponent(single)
            published = try publish(draft, in: parentFolder, preferredName: single, fallbackName: stem)
        } else {
            if let quarantine {
                applyQuarantine(quarantine, toPath: extractedRoot.path)
            }
            _ = chmod(extractedRoot.path, 0o755)
            published = try publish(extractedRoot, in: parentFolder, preferredName: stem, fallbackName: fallbackStem)
        }

        return .extracted(published, .removeNewItem(published, location: trashLocation))
    }

    // MARK: - Format Unpacking

    private enum UnpackStep {
        case unpacked
        case requiresExternalApplication
    }

    private static func unpack(_ archive: URL, displayName: String, as format: Format, into destination: URL) throws -> UnpackStep {
        switch format {
        case .zip:
            return try unpackZip(archive, displayName: displayName, into: destination)
        case .tar:
            return try unpackWithTar(archive, displayName: displayName, into: destination)
        case .appleArchive:
            let result = try runProcess(
                executable: "/usr/bin/aa",
                arguments: ["extract", "-i", archive.path, "-d", destination.path]
            )
            guard result.status == 0 else {
                throw failure(for: displayName, details: result.stderr)
            }
            return .unpacked
        case .gzipSingle(let outputName):
            let output = destination.appendingPathComponent(outputName, isDirectory: false)
            try decompressStreamWithTool("/usr/bin/gzip", arguments: ["-dc", archive.path], into: output, displayName: displayName)
            return .unpacked
        case .bzip2Single(let outputName):
            let output = destination.appendingPathComponent(outputName, isDirectory: false)
            try decompressStreamWithTool("/usr/bin/bzip2", arguments: ["-dc", archive.path], into: output, displayName: displayName)
            return .unpacked
        case .xzSingle(let outputName):
            let output = destination.appendingPathComponent(outputName, isDirectory: false)
            try decompressLZMAStream(from: archive, into: output, displayName: displayName)
            return .unpacked
        }
    }

    private static func unpackZip(_ archive: URL, displayName: String, into destination: URL) throws -> UnpackStep {
        let dittoResult = try runProcess(
            executable: "/usr/bin/ditto",
            arguments: ["-x", "-k", archive.path, destination.path]
        )
        if dittoResult.status == 0 {
            return .unpacked
        }
        let lowerError = dittoResult.stderr.lowercased()
        if lowerError.contains("no password was provided") || lowerError.contains("encryption key") || lowerError.contains("encrypted") {
            return .requiresExternalApplication
        }
        // Unencrypted ZIPs using codecs ditto does not support (such as LZMA/BZip2/Deflate64) can still unpack via libarchive.
        if lowerError.contains("unknown compression") || lowerError.contains("unsupported") {
            try LocalFileOperations.removeCopyStaging(destination)
            try FileManager.default.createDirectory(
                at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o755]
            )
            return try unpackWithTar(archive, displayName: displayName, into: destination)
        }
        throw failure(for: displayName, details: dittoResult.stderr)
    }

    private static func unpackWithTar(_ archive: URL, displayName: String, into destination: URL) throws -> UnpackStep {
        if archive.pathExtension.lowercased() == "7z", try isEncrypted7z(at: archive) {
            return .requiresExternalApplication
        }
        let result = try runProcess(
            executable: "/usr/bin/tar",
            arguments: ["-xf", archive.path, "-C", destination.path]
        )
        if result.status == 0 {
            return .unpacked
        }
        let lowerError = result.stderr.lowercased()
        if lowerError.contains("encrypted") || lowerError.contains("passphrase") || lowerError.contains("password") {
            return .requiresExternalApplication
        }
        throw failure(for: displayName, details: result.stderr)
    }

    private static func runProcess(executable: String, arguments: [String]) throws -> (status: Int32, stderr: String) {
        let process = Process()
        let diagnostics = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = diagnostics
        try process.run()
        let data = diagnostics.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let stderr = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return (process.terminationStatus, stderr)
    }

    private static func decompressStreamWithTool(
        _ executable: String,
        arguments: [String],
        into output: URL,
        displayName: String
    ) throws {
        FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o644])
        let outHandle = try FileHandle(forWritingTo: output)
        defer { try? outHandle.close() }

        let process = Process()
        let diagnostics = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outHandle
        process.standardError = diagnostics
        try process.run()
        let data = diagnostics.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw failure(for: displayName, details: message)
        }
    }

    private static func decompressLZMAStream(from archive: URL, into output: URL, displayName: String) throws {
        let inHandle = try FileHandle(forReadingFrom: archive)
        defer { try? inHandle.close() }
        FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o644])
        let outHandle = try FileHandle(forWritingTo: output)
        defer { try? outHandle.close() }

        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>(bitPattern: 1)!,
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        let chunkSize = 64 * 1024
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { dstBuffer.deallocate() }

        var decoding = false
        var completedStream = false
        var padding = 0
        defer { if decoding { compression_stream_destroy(&stream) } }
        while true {
            let inputChunk = try inHandle.read(upToCount: chunkSize) ?? Data()
            let isEOF = inputChunk.isEmpty
            if isEOF && !decoding {
                guard completedStream, padding == 0 else { throw failure(for: displayName, details: nil) }
                return
            }
            try inputChunk.withUnsafeBytes { rawInput in
                let bytes = rawInput.bindMemory(to: UInt8.self)
                var offset = 0
                let flags = isEOF ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0

                repeat {
                    if !decoding {
                        // XZ permits concatenated streams separated or followed by groups of four zero bytes.
                        if completedStream {
                            while offset < bytes.count && bytes[offset] == 0 {
                                padding = (padding + 1) % 4
                                offset += 1
                            }
                            guard offset < bytes.count else { return }
                            guard padding == 0, bytes[offset] == 0xFD else {
                                throw failure(for: displayName, details: nil)
                            }
                        }
                        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_LZMA) == COMPRESSION_STATUS_OK else {
                            throw failure(for: displayName, details: nil)
                        }
                        decoding = true
                    }
                    stream.src_ptr = bytes.baseAddress?.advanced(by: offset) ?? UnsafePointer<UInt8>(dstBuffer)
                    stream.src_size = bytes.count - offset
                    stream.dst_ptr = dstBuffer
                    stream.dst_size = chunkSize
                    let status = compression_stream_process(&stream, flags)
                    let nextOffset = bytes.count - stream.src_size
                    let produced = chunkSize - stream.dst_size
                    if produced > 0 {
                        try outHandle.write(contentsOf: UnsafeBufferPointer(start: dstBuffer, count: produced))
                    }
                    switch status {
                    case COMPRESSION_STATUS_OK:
                        guard nextOffset > offset || produced > 0 else {
                            throw failure(for: displayName, details: nil)
                        }
                    case COMPRESSION_STATUS_END:
                        compression_stream_destroy(&stream)
                        decoding = false
                        completedStream = true
                    default:
                        throw failure(for: displayName, details: nil)
                    }
                    offset = nextOffset
                } while offset < bytes.count || (isEOF && decoding)
            }
            if isEOF { return }
        }
    }

    // MARK: - Encryption Detection

    private static func readHeader(of url: URL, maxCount: Int) throws -> [UInt8] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxCount) ?? Data()
        return Array(data)
    }

    static func isEncryptedZip(at url: URL) throws -> Bool {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let fileSize = info.st_size
        guard fileSize >= 22 else { return false }

        // Quick check on the first Local File Header.
        var lfh = [UInt8](repeating: 0, count: 30)
        if pread(fd, &lfh, 30, 0) == 30,
           readUInt32LE(lfh, at: 0) == 0x04034B50 {
            let flags = readUInt16LE(lfh, at: 6)
            let method = readUInt16LE(lfh, at: 8)
            if (flags & 0x2041) != 0 || method == 99 {
                return true
            }
        }

        // Scan Central Directory via End-of-Central-Directory so folder-first encrypted ZIPs are caught too.
        let maxTail = Int(min(fileSize, off_t(65_557)))
        var tail = [UInt8](repeating: 0, count: maxTail)
        let tailOffset = fileSize - off_t(maxTail)
        guard pread(fd, &tail, maxTail, tailOffset) == maxTail else { return false }

        var eocdIndex: Int?
        var idx = maxTail - 22
        while idx >= 0 {
            if readUInt32LE(tail, at: idx) == 0x06054B50 {
                let commentLength = Int(readUInt16LE(tail, at: idx + 20))
                if idx + 22 + commentLength == maxTail {
                    eocdIndex = idx
                    break
                }
            }
            idx -= 1
        }
        guard let eocd = eocdIndex else { return false }

        var cdSize = UInt64(readUInt32LE(tail, at: eocd + 12))
        var cdOffset = UInt64(readUInt32LE(tail, at: eocd + 16))

        if (cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF), eocd >= 20,
           readUInt32LE(tail, at: eocd - 20) == 0x07064B50 {
            let zip64Offset = readUInt64LE(tail, at: eocd - 12)
            var zip64Record = [UInt8](repeating: 0, count: 56)
            let length = zip64Record.count
            guard fileSize >= length, zip64Offset <= UInt64(fileSize) - UInt64(length),
                  pread(fd, &zip64Record, length, off_t(zip64Offset)) == length,
                  readUInt32LE(zip64Record, at: 0) == 0x06064B50 else {
                throw failure(for: url.lastPathComponent, details: nil)
            }
            cdSize = readUInt64LE(zip64Record, at: 40)
            cdOffset = readUInt64LE(zip64Record, at: 48)
        }

        guard cdSize > 0,
              cdOffset <= UInt64(fileSize),
              cdSize <= UInt64(fileSize) - cdOffset,
              cdSize <= 64 * 1024 * 1024 else {
            return false
        }

        let count = Int(cdSize)
        var cd = [UInt8](repeating: 0, count: count)
        guard pread(fd, &cd, count, off_t(cdOffset)) == count else { return false }

        var cursor = 0
        while cursor + 46 <= count {
            guard readUInt32LE(cd, at: cursor) == 0x02014B50 else { break }
            let flags = readUInt16LE(cd, at: cursor + 8)
            let method = readUInt16LE(cd, at: cursor + 10)
            if (flags & 0x2041) != 0 || method == 99 {
                return true
            }
            let nameLen = Int(readUInt16LE(cd, at: cursor + 28))
            let extraLen = Int(readUInt16LE(cd, at: cursor + 30))
            let commentLen = Int(readUInt16LE(cd, at: cursor + 32))
            cursor += 46 + nameLen + extraLen + commentLen
        }
        return false
    }

    private static func isEncrypted7z(at url: URL) throws -> Bool {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size >= 32 else { return false }

        var signatureHeader = [UInt8](repeating: 0, count: 32)
        guard pread(fd, &signatureHeader, 32, 0) == 32,
              signatureHeader.starts(with: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) else {
            return false
        }

        let nextHeaderOffset = readUInt64LE(signatureHeader, at: 12)
        let nextHeaderSize = readUInt64LE(signatureHeader, at: 20)
        let headerPos = UInt64(32) &+ nextHeaderOffset
        guard nextHeaderSize > 0,
              headerPos < UInt64(info.st_size),
              nextHeaderSize <= UInt64(info.st_size) - headerPos else {
            return false
        }

        let sampleCount = Int(min(nextHeaderSize, 64 * 1024))
        var headerBytes = [UInt8](repeating: 0, count: sampleCount)
        guard pread(fd, &headerBytes, sampleCount, off_t(headerPos)) == sampleCount else { return false }

        // 7z AES-256 + SHA-256 coder ID is 06 F1 07 01 inside the header or encoded-header metadata.
        let aesCoderID: [UInt8] = [0x06, 0xF1, 0x07, 0x01]
        if headerBytes.count >= aesCoderID.count {
            for index in 0...(headerBytes.count - aesCoderID.count)
            where headerBytes[index..<(index + aesCoderID.count)].elementsEqual(aesCoderID) {
                return true
            }
        }
        return false
    }

    private static func readUInt16LE(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func readUInt64LE(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        UInt64(readUInt32LE(bytes, at: offset)) | (UInt64(readUInt32LE(bytes, at: offset + 4)) << 32)
    }

    // MARK: - Post-processing, Quarantine & Publishing

    private static func readQuarantine(from url: URL) -> Data? {
        let size = getxattr(url.path, quarantineAttribute, nil, 0, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return nil }
        var buffer = Data(count: size)
        let readCount = buffer.withUnsafeMutableBytes { raw in
            getxattr(url.path, quarantineAttribute, raw.baseAddress, size, 0, XATTR_NOFOLLOW)
        }
        return readCount == size ? buffer : nil
    }

    private static func applyQuarantine(_ data: Data, toPath path: String) {
        _ = data.withUnsafeBytes { raw in
            setxattr(path, quarantineAttribute, raw.baseAddress, data.count, 0, XATTR_NOFOLLOW)
        }
    }

    private static func sanitizeExtractedTree(at root: URL, quarantine: Data?) throws {
        let manager = FileManager.default
        func visit(_ path: String, isRoot: Bool) throws {
            var info = stat()
            guard lstat(path, &info) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let kind = info.st_mode & S_IFMT
            if !isRoot {
                if kind == S_IFREG && (info.st_mode & (S_ISUID | S_ISGID)) != 0 {
                    let fd = open(path, O_RDONLY | O_SYMLINK | O_CLOEXEC)
                    if fd >= 0 {
                        _ = fchmod(fd, info.st_mode & ~(S_ISUID | S_ISGID))
                        close(fd)
                    }
                }
                if let quarantine {
                    applyQuarantine(quarantine, toPath: path)
                }
            }
            // Never follow directory symlinks outside the staging root.
            guard kind == S_IFDIR else { return }
            let readable = (info.st_mode & 0o700) == 0o700
            if !readable {
                _ = chmod(path, info.st_mode | 0o700)
            }
            defer {
                if !readable {
                    _ = chmod(path, info.st_mode & ~S_IFMT)
                }
            }
            for child in try manager.contentsOfDirectory(atPath: path) {
                try visit(path + "/" + child, isRoot: false)
            }
        }
        try visit(root.path, isRoot: true)
    }

    private static func pruneResidualAppleDoubleFolder(in root: URL) {
        let manager = FileManager.default
        guard let topEntries = try? manager.contentsOfDirectory(atPath: root.path),
              topEntries.count > 1,
              topEntries.contains("__MACOSX") else {
            return
        }
        let macosxPath = root.appendingPathComponent("__MACOSX", isDirectory: true).path
        func containsOnlySidecars(_ path: String) -> Bool {
            var info = stat()
            guard lstat(path, &info) == 0 else { return false }
            let kind = info.st_mode & S_IFMT
            if kind == S_IFDIR {
                guard let children = try? manager.contentsOfDirectory(atPath: path) else { return false }
                return children.allSatisfy { containsOnlySidecars(path + "/" + $0) }
            }
            if kind == S_IFREG {
                let name = (path as NSString).lastPathComponent
                return name.hasPrefix("._") || name == ".DS_Store"
            }
            return false
        }
        if containsOnlySidecars(macosxPath) {
            try? manager.removeItem(atPath: macosxPath)
        }
    }

    private static func publish(_ draft: URL, in folder: URL, preferredName: String, fallbackName: String) throws -> URL {
        let descriptor = open(draft.path, O_EVTONLY | O_SYMLINK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(descriptor) }

        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let isDirectory = (info.st_mode & S_IFMT) == S_IFDIR
        let isPackage = isDirectory && ((try? draft.resourceValues(forKeys: [.isPackageKey]).isPackage) == true)
        let treatsDotsAsFolderName = isDirectory && !isPackage

        let unlocked = info.st_flags & ~UInt32(UF_IMMUTABLE | UF_APPEND)
        if unlocked != info.st_flags, fchflags(descriptor, unlocked) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var baseName = sanitizedStem(preferredName, fallback: fallbackName)
        var number = 1
        while true {
            let candidate = candidateName(for: baseName, number: number, plainDirectory: treatsDotsAsFolderName)
            let destination = folder.appendingPathComponent(candidate, isDirectory: isDirectory && !isPackage)
            do {
                try LocalFileOperations.moveWithoutReplacing(draft, to: destination)
                if unlocked != info.st_flags, fchflags(descriptor, info.st_flags) != 0 {
                    let reversal = FileReversal.removeNewItem(destination)
                    throw LocalFileOperations.Failure(
                        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO).localizedDescription,
                        reversals: [reversal]
                    )
                }
                return destination
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                number += 1
            } catch let error as POSIXError where error.code == .ENAMETOOLONG && baseName != fallbackName {
                baseName = fallbackName
                number = 1
            }
        }
    }

    private static func candidateName(for baseName: String, number: Int, plainDirectory: Bool) -> String {
        guard number > 1 else { return baseName }
        if plainDirectory {
            let suffix = " \(number)"
            var stem = baseName
            while stem.utf8.count + suffix.utf8.count > Int(NAME_MAX), !stem.isEmpty {
                stem.removeLast()
            }
            return stem + suffix
        }
        return LocalFileOperations.duplicateName(for: baseName, number: number)
    }

    private static func singleStreamOutputName(for filename: String, droppingExtension ext: String) -> String {
        let dropCount = ext.count + 1
        if filename.count > dropCount {
            let candidate = String(filename.dropLast(dropCount))
            if isValidSingleEntryName(candidate) {
                return candidate
            }
        }
        return sanitizedStem(filename, fallback: L10n.text("壓縮檔"))
    }

    private static func sanitizedStem(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidSingleEntryName(trimmed) else { return fallback }
        return trimmed
    }

    private static func isValidSingleEntryName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0")
    }

    private static func isInsideTrash(_ item: URL, trashDirectory: URL) -> Bool {
        let trash = trashDirectory.resolvingSymlinksInPath()
        let target = item.resolvingSymlinksInPath()
        var relationship = FileManager.URLRelationship.other
        do {
            try FileManager.default.getRelationship(&relationship, ofDirectoryAt: trash, toItemAt: target)
            return relationship != .other
        } catch {
            return target.pathComponents.starts(with: trash.pathComponents)
        }
    }

    private static func failure(for archiveName: String, details: String?) -> LocalFileOperations.Failure {
        let summary = L10n.text("無法解壓縮「%@」", archiveName)
        // The footer shows a single localized line. Its tooltip retains the tool's diagnostics.
        guard let details, !details.isEmpty else { return LocalFileOperations.Failure(summary) }
        return LocalFileOperations.Failure(summary + "\n" + details)
    }
}
