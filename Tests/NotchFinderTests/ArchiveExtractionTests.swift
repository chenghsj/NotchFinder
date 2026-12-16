import Compression
import Darwin
import Foundation
import Testing
@testable import NotchFinder

extension AppKitTests.ArchiveExtractionTests {
    @Test func missingZip64DirectoryRecordReturnsAnError() throws {
        let fixture = try ArchiveTestWorkspace()
        defer { fixture.cleanUp() }
        let archive = fixture.directory.appending(path: "incomplete.zip")
        // Only the ZIP64 locator and legacy end record survived.
        var tail = Data(count: 42)
        tail[0..<4] = Data([0x50, 0x4b, 0x06, 0x07])
        tail[20..<24] = Data([0x50, 0x4b, 0x05, 0x06])
        tail[32..<40] = Data(repeating: 0xff, count: 8)
        try tail.write(to: archive)
        #expect(throws: LocalFileOperations.Failure.self) { try ArchiveExtraction.isEncryptedZip(at: archive) }
    }

    @Test func concatenatedXZRequiresEveryStreamToFinish() throws {
        let fixture = try ArchiveTestWorkspace()
        defer { fixture.cleanUp() }
        let first = Data(repeating: 65, count: 100_000)
        let second = Data("end".utf8)
        let a = try (first as NSData).compressed(using: .lzma) as Data
        let b = try (second as NSData).compressed(using: .lzma) as Data
        // Include an unpadded pair and a header split across the 64 KiB input boundary.
        for padding in [0, 65_536 - a.count - 4, 65_536 - a.count] {
            let archive = fixture.directory.appending(path: "sample-\(padding).xz")
            try (a + Data(repeating: 0, count: padding) + b + Data(count: 4)).write(to: archive)
            guard case .extracted(let url, _) = try ArchiveExtraction.extract(archive) else {
                Issue.record("Expected in-place XZ extraction")
                return
            }
            let bytes = try Data(contentsOf: url)
            #expect(bytes.count == first.count + second.count)
            #expect(bytes.suffix(second.count) == second)
        }
        let corrupt = fixture.directory.appending(path: "incomplete.xz")
        for tail in [Data(b.dropLast()), Data(count: 3), Data("invalid".utf8)] {
            try (a + tail).write(to: corrupt)
            #expect(throws: (any Error).self) { try ArchiveExtraction.extract(corrupt) }
            #expect(!FileManager.default.fileExists(atPath: corrupt.deletingPathExtension().path))
        }
    }

    @Test(arguments: [false, true])
    func mixedOpenKeepsAllFailuresAndOnlyUndoesExtractedFiles(queued: Bool) async throws {
        let fixture = try ArchiveTestWorkspace()
        defer { fixture.cleanUp() }
        let folder = try fixture.createFolder("Mixed")
        let trash = try fixture.createFolder("Trash")
        let archive = folder.appending(path: "Report.txt.xz")
        try ((Data("report".utf8) as NSData).compressed(using: .lzma) as Data).write(to: archive)
        for name in ["Notes.txt", "Other.txt"] { try Data().write(to: folder.appending(path: name)) }
        // An encrypted Apple Archive is delegated only after header inspection.
        try Data("AEA1test".utf8).write(to: folder.appending(path: "Secret.aar"))
        try Data("broken".utf8).write(to: folder.appending(path: "Bad.zip"))
        let browser = FileBrowser(initialDirectory: folder, settings: NotchSettings(defaults: fixture.defaults))
        browser.defaultApplicationBundleIdentifier = { _ in ArchiveExtraction.archiveUtilityBundleIdentifier }
        browser.trashLocation = .isolated(trash)
        var attempts: [String] = []
        browser.openExternalURL = { attempts.append($0.lastPathComponent); return false }
        browser.reload()
        try await waitUntil { !browser.isLoading }

        let documents = Set(browser.entries.filter { $0.url.pathExtension == "txt" }.map(\.id))
        browser.openItems(documents)
        #expect(browser.openError?.contains("Notes.txt") == true)
        #expect(browser.openError?.contains("Other.txt") == true)
        attempts.removeAll()
        let finish = queued ? browser.fileHistory.reserve(from: browser) : nil
        #expect((finish != nil) == queued)
        browser.openItems(Set(browser.entries.map(\.id)))
        #expect(attempts.sorted() == ["Notes.txt", "Other.txt"])
        finish? { .files("Previous operation") }
        try await waitUntil { !browser.isUpdatingFiles && !browser.isLoading }
        let message = try #require(browser.openError)
        for name in ["Notes.txt", "Other.txt", "Secret.aar", "Bad.zip"] {
            #expect(message.contains(name))
        }
        #expect(!message.contains("Previous operation"))
        #expect(attempts.sorted() == ["Notes.txt", "Other.txt", "Secret.aar"])
        #expect(browser.selection.map(\.lastPathComponent) == ["Report.txt"])
        browser.replayFileOperation(.undo)
        try await waitUntil { !browser.isUpdatingFiles && !browser.isLoading }
        #expect(browser.entries.map(\.name).sorted() == ["Bad.zip", "Notes.txt", "Other.txt", "Report.txt.xz", "Secret.aar"])
        #expect(!browser.fileHistory.canReplay(.undo))
    }

    @Test func queuedExpansionSelectsResultAfterLargeFolderSearch() async throws {
        let fixture = try ArchiveTestWorkspace()
        defer { fixture.cleanUp() }
        let folder = try fixture.createFolder("Search")
        let archive = folder.appending(path: "Report.txt.xz")
        try ((Data("report".utf8) as NSData).compressed(using: .lzma) as Data).write(to: archive)
        for i in 0..<512 { try Data().write(to: folder.appending(path: "other-\(i)")) }
        let browser = FileBrowser(initialDirectory: folder, settings: NotchSettings(defaults: fixture.defaults))
        browser.defaultApplicationBundleIdentifier = { _ in ArchiveExtraction.archiveUtilityBundleIdentifier }
        browser.openExternalURL = { _ in Issue.record("Unexpected external open"); return false }
        browser.reload()
        try await waitUntil { !browser.isLoading }
        browser.filter = "Report"
        try await waitUntil { !browser.isFiltering }
        let file = try #require(browser.displayedEntries.first)
        browser.selectItems([file.id])
        let finish = try #require(browser.fileHistory.reserve(from: browser))
        browser.openItems([file.id])
        #expect(!FileManager.default.fileExists(atPath: archive.deletingPathExtension().path))
        finish { .files(nil) }
        try await waitUntil { !browser.isUpdatingFiles && !browser.isLoading && !browser.isFiltering }
        #expect(browser.displayedEntries.count == 2)
        #expect(browser.selection.map(\.lastPathComponent) == ["Report.txt"])
        #expect(browser.fileHistory.canReplay(.undo))
    }

    @Test func queuedExpansionRejectsAReplacementAndDelaysQuit() async throws {
        let fixture = try ArchiveTestWorkspace()
        defer { fixture.cleanUp() }
        let archive = fixture.directory.appending(path: "sample.xz")
        let data = try (Data("test".utf8) as NSData).compressed(using: .lzma) as Data
        try data.write(to: archive)
        let browser = FileBrowser(initialDirectory: fixture.directory, settings: NotchSettings(defaults: fixture.defaults))
        browser.defaultApplicationBundleIdentifier = { _ in ArchiveExtraction.archiveUtilityBundleIdentifier }
        browser.reload()
        try await waitUntil { !browser.isLoading }
        let file = try #require(browser.entries.first)
        let finish = try #require(browser.fileHistory.reserve(from: browser))
        browser.open(file)
        try FileManager.default.moveItem(at: archive, to: fixture.directory.appending(path: "old.xz"))
        try data.write(to: archive)
        var errorAtQuit: String?
        var replied = false
        #expect(browser.fileHistory.deferQuitIfRunning { errorAtQuit = browser.openError; replied = true })
        finish { .files(nil) }
        try await waitUntil { replied }
        #expect(errorAtQuit != nil)
        #expect(!FileManager.default.fileExists(atPath: archive.deletingPathExtension().path))
    }

    @Test func extractsSingleAndMultiItemZipPreservingAppleDoubleMetadataAndCollisionSafety() throws {
        let fixture = try ArchiveTestWorkspace()
        defer { fixture.cleanUp() }

        let trashDir = try fixture.createFolder("Trash")
        let isolatedTrash = FileTrash.isolated(trashDir)
        let sourceDir = try fixture.createFolder("Source")

        // 1. Single dotted folder inside ZIP -> extracts directly and numbers collisions as "Release-1.0.2 2"
        let dottedFolder = sourceDir.appending(path: "Release-1.0.2", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dottedFolder, withIntermediateDirectories: false)
        let innerFile = dottedFolder.appending(path: "readme.txt")
        try Data("v1.0.2".utf8).write(to: innerFile)
        let customAttr = "local.notchfinder.extract-test"
        let attrValue = Data("folder-xattr".utf8)
        let setAttrResult = attrValue.withUnsafeBytes {
            setxattr(dottedFolder.path, customAttr, $0.baseAddress, $0.count, 0, 0)
        }
        try #require(setAttrResult == 0)

        let singleArchiveChanges = try LocalFileOperations.compress([dottedFolder])
        let singleZip = try #require(singleArchiveChanges.first?.item)

        let targetDir = try fixture.createFolder("Target")
        let targetZip = targetDir.appending(path: singleZip.lastPathComponent)
        try FileManager.default.moveItem(at: singleZip, to: targetZip)

        guard case .extracted(let firstExtracted, _) = try ArchiveExtraction.extract(
            targetZip, trashLocation: isolatedTrash
        ) else {
            Issue.record("Expected direct extraction for unencrypted single-folder ZIP")
            return
        }
        #expect(firstExtracted.lastPathComponent == "Release-1.0.2")
        #expect(try Data(contentsOf: firstExtracted.appending(path: "readme.txt")) == Data("v1.0.2".utf8))
        var restoredAttr = Data(count: attrValue.count)
        let readLen = restoredAttr.withUnsafeMutableBytes {
            getxattr(firstExtracted.path, customAttr, $0.baseAddress, attrValue.count, 0, 0)
        }
        #expect(readLen == attrValue.count && restoredAttr == attrValue)

        // Second extraction must not overwrite existing folder and must preserve ".2" before " 2"
        guard case .extracted(let secondExtracted, _) = try ArchiveExtraction.extract(
            targetZip, trashLocation: isolatedTrash
        ) else {
            Issue.record("Expected non-overwriting second extraction")
            return
        }
        #expect(secondExtracted.lastPathComponent == "Release-1.0.2 2")

        // 2. Multi-item ZIP -> wraps into archive stem folder
        let alpha = sourceDir.appending(path: "alpha.txt")
        let beta = sourceDir.appending(path: "beta.txt")
        try Data("A".utf8).write(to: alpha)
        try Data("B".utf8).write(to: beta)
        let multiChanges = try LocalFileOperations.compress([alpha, beta])
        let multiZipSource = try #require(multiChanges.first?.item)
        let multiZip = targetDir.appending(path: "BundleItems.zip")
        try FileManager.default.moveItem(at: multiZipSource, to: multiZip)

        guard case .extracted(let wrappedFolder, _) = try ArchiveExtraction.extract(
            multiZip, trashLocation: isolatedTrash
        ) else {
            Issue.record("Expected folder-wrapped extraction for multi-item ZIP")
            return
        }
        #expect(wrappedFolder.lastPathComponent == "BundleItems")
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: wrappedFolder.path)) == ["alpha.txt", "beta.txt"])
        let remainingEntries = try FileManager.default.contentsOfDirectory(atPath: targetDir.path)
        #expect(!remainingEntries.contains { $0.hasPrefix(".notchfinder-unzip-") })
    }

    @Test func extractsTarGz7zAndSingleCompressedStreams() throws {
        let fixture = try ArchiveTestWorkspace()
        defer { fixture.cleanUp() }

        let trashDir = try fixture.createFolder("Trash")
        let isolatedTrash = FileTrash.isolated(trashDir)
        let buildDir = try fixture.createFolder("Build")
        let outDir = try fixture.createFolder("Out")

        let a = buildDir.appending(path: "one.txt")
        let b = buildDir.appending(path: "two.txt")
        try Data("1".utf8).write(to: a)
        try Data("2".utf8).write(to: b)

        // 1. Compound .tar.gz wraps multi-item contents into "archive-v1", not "archive-v1.tar"
        let tarGz = outDir.appending(path: "archive-v1.tar.gz")
        try runTool("/usr/bin/tar", arguments: ["-czf", tarGz.path, "-C", buildDir.path, "one.txt", "two.txt"])
        guard case .extracted(let extractedTarGz, _) = try ArchiveExtraction.extract(
            tarGz, trashLocation: isolatedTrash
        ) else {
            Issue.record("Expected .tar.gz extraction")
            return
        }
        #expect(extractedTarGz.lastPathComponent == "archive-v1")
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: extractedTarGz.path)) == ["one.txt", "two.txt"])

        // 2. .7z archive
        let archive7z = outDir.appending(path: "single.7z")
        try runTool("/usr/bin/tar", arguments: ["-cf", archive7z.path, "--format", "7zip", "-C", buildDir.path, "one.txt"])
        guard case .extracted(let extracted7z, _) = try ArchiveExtraction.extract(
            archive7z, trashLocation: isolatedTrash
        ) else {
            Issue.record("Expected .7z extraction")
            return
        }
        #expect(extracted7z.lastPathComponent == "one.txt")
        #expect(try Data(contentsOf: extracted7z) == Data("1".utf8))

        // 3. Single-file .gz, .bz2, and .xz streams
        let gzSource = buildDir.appending(path: "server.log")
        try Data("gzipped-log".utf8).write(to: gzSource)
        try runTool("/usr/bin/gzip", arguments: ["-k", gzSource.path])
        let gzArchive = outDir.appending(path: "server.log.gz")
        try FileManager.default.moveItem(at: buildDir.appending(path: "server.log.gz"), to: gzArchive)
        guard case .extracted(let extractedGz, _) = try ArchiveExtraction.extract(
            gzArchive, trashLocation: isolatedTrash
        ) else {
            Issue.record("Expected .gz stream extraction")
            return
        }
        #expect(extractedGz.lastPathComponent == "server.log")
        #expect(try Data(contentsOf: extractedGz) == Data("gzipped-log".utf8))

        let bz2Source = buildDir.appending(path: "table.csv")
        try Data("bzip2-csv".utf8).write(to: bz2Source)
        try runTool("/usr/bin/bzip2", arguments: ["-k", bz2Source.path])
        let bz2Archive = outDir.appending(path: "table.csv.bz2")
        try FileManager.default.moveItem(at: buildDir.appending(path: "table.csv.bz2"), to: bz2Archive)
        guard case .extracted(let extractedBz2, _) = try ArchiveExtraction.extract(
            bz2Archive, trashLocation: isolatedTrash
        ) else {
            Issue.record("Expected .bz2 stream extraction")
            return
        }
        #expect(extractedBz2.lastPathComponent == "table.csv")
        #expect(try Data(contentsOf: extractedBz2) == Data("bzip2-csv".utf8))

        let xzArchive = outDir.appending(path: "payload.json.xz")
        let compressedLZMA = try (Data("{\"ok\":true}".utf8) as NSData).compressed(using: .lzma) as Data
        try compressedLZMA.write(to: xzArchive)
        guard case .extracted(let extractedXz, _) = try ArchiveExtraction.extract(
            xzArchive, trashLocation: isolatedTrash
        ) else {
            Issue.record("Expected .xz stream extraction")
            return
        }
        #expect(extractedXz.lastPathComponent == "payload.json")
        #expect(try Data(contentsOf: extractedXz) == Data("{\"ok\":true}".utf8))
    }

    @Test func propagatesQuarantineWithoutFollowingSymlinksAndBlocksTraversal() throws {
        let fixture = try ArchiveTestWorkspace()
        defer { fixture.cleanUp() }

        let trashDir = try fixture.createFolder("Trash")
        let isolatedTrash = FileTrash.isolated(trashDir)
        let outsideTarget = fixture.directory.appending(path: "OutsideVictim.txt")
        try Data("untouched".utf8).write(to: outsideTarget)

        let stage = try fixture.createFolder("Stage")
        let bundle = stage.appending(path: "Pkg", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: false)
        let normalFile = bundle.appending(path: "run.sh")
        try Data("#!/bin/sh\n".utf8).write(to: normalFile)
        _ = chmod(normalFile.path, 0o4755)
        let externalLink = bundle.appending(path: "outside-link")
        try FileManager.default.createSymbolicLink(atPath: externalLink.path, withDestinationPath: outsideTarget.path)

        let workDir = try fixture.createFolder("Work")
        let tarArchive = workDir.appending(path: "quarantined.tar")
        try runTool("/usr/bin/tar", arguments: ["-cf", tarArchive.path, "-C", stage.path, "Pkg"])

        let quarantineKey = "com.apple.quarantine"
        let quarantineValue = Data("0081;67540000;Safari;12345678-1234-1234-1234-123456789ABC".utf8)
        let qResult = quarantineValue.withUnsafeBytes {
            setxattr(tarArchive.path, quarantineKey, $0.baseAddress, $0.count, 0, XATTR_NOFOLLOW)
        }
        try #require(qResult == 0)

        guard case .extracted(let extractedPkg, _) = try ArchiveExtraction.extract(
            tarArchive, trashLocation: isolatedTrash
        ) else {
            Issue.record("Expected quarantined tar extraction")
            return
        }

        // Extracted directory & child inherit quarantine, setuid bit is stripped, and outside symlink target is untouched.
        #expect(getxattr(extractedPkg.path, quarantineKey, nil, 0, 0, XATTR_NOFOLLOW) == quarantineValue.count)
        let extractedScript = extractedPkg.appending(path: "run.sh")
        #expect(getxattr(extractedScript.path, quarantineKey, nil, 0, 0, XATTR_NOFOLLOW) == quarantineValue.count)
        var scriptInfo = stat()
        try #require(lstat(extractedScript.path, &scriptInfo) == 0)
        #expect((scriptInfo.st_mode & (S_ISUID | S_ISGID)) == 0)
        #expect(getxattr(outsideTarget.path, quarantineKey, nil, 0, 0, XATTR_NOFOLLOW) < 0)

        // Malicious zip with symlink traversal ("up -> ..", "up/pwned.txt") is rejected and writes nothing outside.
        let evilZip = workDir.appending(path: "evil.zip")
        try writeSymlinkEscapeZip(to: evilZip)
        #expect(throws: LocalFileOperations.Failure.self) {
            _ = try ArchiveExtraction.extract(evilZip, trashLocation: isolatedTrash)
        }
        #expect(!FileManager.default.fileExists(atPath: fixture.directory.appending(path: "pwned.txt").path))
        #expect(!FileManager.default.fileExists(atPath: workDir.appending(path: "pwned.txt").path))
    }

    @Test func fileBrowserExtractsForArchiveUtilitySelectsResultSupportsUndoAndDelegatesEncryptedOrCustomApps() async throws {
        let fixture = try ArchiveTestWorkspace()
        defer { fixture.cleanUp() }

        let workspace = try fixture.createFolder("Downloads")
        let trashDir = try fixture.createFolder("Trash")
        let isolatedTrash = FileTrash.isolated(trashDir)

        // Prepare plain archive + folder-first password-encrypted archive
        let sourceFolder = try fixture.createFolder("Source")
        let doc = sourceFolder.appending(path: "Report.txt")
        try Data("quarterly".utf8).write(to: doc)
        let plainZipSource = try #require(try LocalFileOperations.compress([doc]).first?.item)
        let plainZip = workspace.appendingPathComponent("Report.zip", isDirectory: false)
        try FileManager.default.moveItem(at: plainZipSource, to: plainZip)

        let secretFolder = sourceFolder.appendingPathComponent("Protected", isDirectory: true)
        try FileManager.default.createDirectory(at: secretFolder, withIntermediateDirectories: false)
        try Data("secret".utf8).write(to: secretFolder.appendingPathComponent("key.txt", isDirectory: false))
        let encryptedZip = workspace.appendingPathComponent("Protected.zip", isDirectory: false)
        try runTool("/usr/bin/zip", arguments: ["-q", "-r", "-P", "hunter2", encryptedZip.path, "Protected"], currentDirectory: sourceFolder)
        #expect(try ArchiveExtraction.isEncryptedZip(at: encryptedZip))

        let settings = NotchSettings(defaults: fixture.defaults)
        let sidebar = SidebarLocations(defaults: fixture.defaults, trashDirectory: trashDir)
        let history = FileOperationHistory()
        let browser = FileBrowser(initialDirectory: workspace, sidebar: sidebar, settings: settings, fileHistory: history)
        browser.trashLocation = isolatedTrash
        browser.defaultApplicationBundleIdentifier = { _ in ArchiveExtraction.archiveUtilityBundleIdentifier }

        var externallyOpened: [URL] = []
        browser.openExternalURL = { url in
            externallyOpened.append(url)
            return true
        }

        browser.reload()
        try await waitUntil { browser.entries.count == 2 }

        // 1. Plain ZIP with Archive Utility as default -> extracts internally, never opens external app / Finder, selects result
        let plainEntry = try #require(browser.entries.first { $0.name == "Report.zip" })
        #expect(ArchiveExtraction.shouldExtractInPlace(
            plainEntry.url,
            trashDirectory: trashDir,
            defaultApplicationBundleID: { _ in ArchiveExtraction.archiveUtilityBundleIdentifier }
        ))
        browser.openItems([plainEntry.id])
        let extractedReport = workspace.appendingPathComponent("Report.txt", isDirectory: false)
        try await waitUntil { !browser.isUpdatingFiles && FileManager.default.fileExists(atPath: extractedReport.path) }
        try await waitUntil { browser.entries.contains { $0.name == "Report.txt" } }
        #expect(browser.openError == nil)
        #expect(externallyOpened.isEmpty)
        let reportEntry = try #require(browser.entries.first { $0.name == "Report.txt" })
        #expect(browser.selection == [reportEntry.id])
        #expect(try Data(contentsOf: extractedReport) == Data("quarterly".utf8))

        // Undo & Redo work cleanly via isolated trash
        browser.replayFileOperation(.undo)
        try await waitUntil { !FileManager.default.fileExists(atPath: extractedReport.path) && !browser.isUpdatingFiles }
        browser.replayFileOperation(.redo)
        try await waitUntil { FileManager.default.fileExists(atPath: extractedReport.path) && !browser.isUpdatingFiles }

        // 2. Password-encrypted ZIP -> delegates to external Archive Utility for password prompt
        let encryptedEntry = try #require(browser.entries.first { $0.name == "Protected.zip" })
        browser.openItems([encryptedEntry.id])
        try await waitUntil {
            externallyOpened.map(\.standardizedFileURL) == [encryptedZip.standardizedFileURL]
                && !browser.isUpdatingFiles
        }
        #expect(!FileManager.default.fileExists(atPath: workspace.appendingPathComponent("Protected", isDirectory: true).path))

        // 3. Third-party unarchiver set as default -> delegates externally instead of overriding user preference
        externallyOpened.removeAll()
        browser.defaultApplicationBundleIdentifier = { _ in "com.aone.keka" }
        let refreshedPlainEntry = try #require(browser.entries.first { $0.name == "Report.zip" })
        browser.openItems([refreshedPlainEntry.id])
        #expect(externallyOpened.map(\.standardizedFileURL) == [plainZip.standardizedFileURL])

        // 4. Archives inside Trash must never be extracted in place
        let trashedZip = trashDir.appendingPathComponent("Trashed.zip", isDirectory: false)
        try FileManager.default.copyItem(at: plainZip, to: trashedZip)
        #expect(!ArchiveExtraction.shouldExtractInPlace(
            trashedZip,
            trashDirectory: trashDir,
            defaultApplicationBundleID: { _ in ArchiveExtraction.archiveUtilityBundleIdentifier }
        ))

        // 5. Corrupt unencrypted archive reports localized error in Notch Finder without opening external Finder
        externallyOpened.removeAll()
        browser.defaultApplicationBundleIdentifier = { _ in ArchiveExtraction.archiveUtilityBundleIdentifier }
        let corruptZip = workspace.appendingPathComponent("Corrupt.zip", isDirectory: false)
        try Data("not-a-valid-zip".utf8).write(to: corruptZip)
        browser.reload()
        try await waitUntil { browser.entries.contains { $0.name == "Corrupt.zip" } }
        let corruptEntry = try #require(browser.entries.first { $0.name == "Corrupt.zip" })
        browser.openItems([corruptEntry.id])
        try await waitUntil { browser.openError != nil && !browser.isUpdatingFiles }
        #expect(externallyOpened.isEmpty)
        let summary = try #require(browser.openError?.components(separatedBy: "\n").first)
        #expect(summary == L10n.text("無法解壓縮「%@」", corruptZip.lastPathComponent))

        // 6. Opening an archive from Recent Items navigates Notch Finder to its folder and selects the extracted item
        externallyOpened.removeAll()
        let recentEntry = FileEntry(
            url: plainZip,
            name: plainZip.lastPathComponent,
            isFolder: false,
            isSymbolicLink: false,
            fileKind: .file,
            fileSize: 128,
            modified: .now,
            added: .now
        )
        let source = BrowserContentRefresh.Source(
            read: { destination, includeHidden in
                switch destination {
                case .recentItems: [recentEntry]
                default: try await FileBrowser.readContents(at: destination, includeHidden: includeHidden)
                }
            },
            searchUpdates: { _, _ in
                AsyncThrowingStream { continuation in
                    continuation.yield([recentEntry])
                    continuation.finish()
                }
            }
        )
        let recentsBrowser = FileBrowser(
            initialDirectory: workspace,
            initialSearch: .recents,
            sidebar: sidebar,
            settings: settings,
            contentSource: source
        )
        recentsBrowser.trashLocation = isolatedTrash
        recentsBrowser.defaultApplicationBundleIdentifier = { _ in ArchiveExtraction.archiveUtilityBundleIdentifier }
        recentsBrowser.openExternalURL = { url in
            externallyOpened.append(url)
            return true
        }
        recentsBrowser.setContentActive(true, revalidation: .immediately)
        try await waitUntil { recentsBrowser.entries.map(\.url) == [plainZip] }

        recentsBrowser.openItems([recentEntry.id])
        let secondReport = workspace.appendingPathComponent("Report 2.txt", isDirectory: false)
        try await waitUntil {
            recentsBrowser.destination == .folder(workspace)
                && FileManager.default.fileExists(atPath: secondReport.path)
                && !recentsBrowser.isUpdatingFiles
                && recentsBrowser.selection.map(\.standardizedFileURL) == [secondReport.standardizedFileURL]
        }
        #expect(externallyOpened.isEmpty)
    }

    private func runTool(_ path: String, arguments: [String], currentDirectory: URL? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.currentDirectoryURL = currentDirectory
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
    }

    private func writeSymlinkEscapeZip(to url: URL) throws {
        // Construct a minimal valid PKZip with entry 1: symlink "up" -> "..", entry 2: regular file "up/pwned.txt".
        struct RawEntry {
            let name: [UInt8]
            let payload: [UInt8]
            let crc32: UInt32
            let mode: UInt32
        }
        let entries: [RawEntry] = [
            .init(name: Array("up".utf8), payload: Array("..".utf8), crc32: 0xF328_3047, mode: 0o120777),
            .init(name: Array("up/pwned.txt".utf8), payload: Array("bad".utf8), crc32: 0xDE14_6723, mode: 0o100644),
        ]

        var archive = Data()
        var central = Data()
        func appendU16(_ data: inout Data, _ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendU32(_ data: inout Data, _ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }

        for entry in entries {
            let localOffset = UInt32(archive.count)
            appendU32(&archive, 0x0403_4B50)
            appendU16(&archive, 20)
            appendU16(&archive, 0)
            appendU16(&archive, 0)
            appendU16(&archive, 0)
            appendU16(&archive, 0)
            appendU32(&archive, entry.crc32)
            appendU32(&archive, UInt32(entry.payload.count))
            appendU32(&archive, UInt32(entry.payload.count))
            appendU16(&archive, UInt16(entry.name.count))
            appendU16(&archive, 0)
            archive.append(contentsOf: entry.name)
            archive.append(contentsOf: entry.payload)

            appendU32(&central, 0x0201_4B50)
            appendU16(&central, 0x031E)
            appendU16(&central, 20)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU32(&central, entry.crc32)
            appendU32(&central, UInt32(entry.payload.count))
            appendU32(&central, UInt32(entry.payload.count))
            appendU16(&central, UInt16(entry.name.count))
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU16(&central, 0)
            appendU32(&central, entry.mode << 16)
            appendU32(&central, localOffset)
            central.append(contentsOf: entry.name)
        }

        let cdOffset = UInt32(archive.count)
        archive.append(central)
        appendU32(&archive, 0x0605_4B50)
        appendU16(&archive, 0)
        appendU16(&archive, 0)
        appendU16(&archive, UInt16(entries.count))
        appendU16(&archive, UInt16(entries.count))
        appendU32(&archive, UInt32(central.count))
        appendU32(&archive, cdOffset)
        appendU16(&archive, 0)

        try archive.write(to: url)
    }

    private func waitUntil(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !condition() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(condition(), sourceLocation: sourceLocation)
    }
}

private struct ArchiveTestWorkspace {
    let directory: URL
    let defaults: UserDefaults
    private let identifier = "local.notchfinder.archive-tests." + UUID().uuidString

    init() throws {
        let rootPath = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        directory = URL(fileURLWithPath: rootPath, isDirectory: true).appendingPathComponent(identifier, isDirectory: true)
        defaults = try #require(UserDefaults(suiteName: identifier))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    func createFolder(_ name: String) throws -> URL {
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    func cleanUp() {
        defaults.removePersistentDomain(forName: identifier)
        try? FileManager.default.removeItem(at: directory)
    }
}
