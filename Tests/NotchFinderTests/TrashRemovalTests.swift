import Darwin
import Foundation
import Testing
@testable import NotchFinder

@Suite(.serialized)
@MainActor
struct TrashRemovalTests {
    @Test func finderTrashDelegationRequiresExactSystemTrashAndEmptyExternalTrashes() throws {
        let fixture = try TrashTestWorkspace()
        defer { fixture.cleanUp() }
        let manager = FileManager.default
        let trash = try fixture.createFolder("Trash")
        let target = trash.appending(path: "Protected.app")
        try manager.createDirectory(at: target, withIntermediateDirectories: false)
        let dsStore = trash.appending(path: ".DS_Store")
        try Data().write(to: dsStore)

        var rootInfo = stat(), itemInfo = stat()
        try #require(lstat(trash.path, &rootInfo) == 0 && lstat(target.path, &itemInfo) == 0)
        let request = TrashRemovalRequest(directory: trash, device: rootInfo.st_dev, inode: rootInfo.st_ino,
                                          items: [.init(name: target.lastPathComponent, inode: itemInfo.st_ino)])
        let remaining = try request.remainingItems()

        let emptyExternal = try fixture.createFolder("EmptyExtTrash")
        let missingExternal = fixture.directory.appending(path: "MissingExtTrash")
        #expect(request.canEmptyEntireTrashWithFinder(remaining: remaining, systemTrashDirectory: trash,
                                                      externalTrashDirectories: [emptyExternal, missingExternal]))
        #expect(!request.canEmptyEntireTrashWithFinder(remaining: remaining, systemTrashDirectory: fixture.directory,
                                                       externalTrashDirectories: []))

        let populatedExternal = try fixture.createFolder("PopulatedExtTrash")
        try Data().write(to: populatedExternal.appending(path: "Other.txt"))
        #expect(!request.canEmptyEntireTrashWithFinder(remaining: remaining, systemTrashDirectory: trash,
                                                       externalTrashDirectories: [populatedExternal]))

        let unreadableExternal = try fixture.createFolder("UnreadableExtTrash")
        try #require(chmod(unreadableExternal.path, 0o000) == 0)
        defer { _ = chmod(unreadableExternal.path, 0o700) }
        #expect(!request.canEmptyEntireTrashWithFinder(remaining: remaining, systemTrashDirectory: trash,
                                                       externalTrashDirectories: [unreadableExternal]))

        let extra = trash.appending(path: "Extra.txt")
        try Data().write(to: extra)
        #expect(!request.canEmptyEntireTrashWithFinder(remaining: remaining, systemTrashDirectory: trash,
                                                       externalTrashDirectories: []))
        try manager.removeItem(at: extra)

        try manager.removeItem(at: dsStore)
        try manager.createSymbolicLink(at: dsStore, withDestinationURL: target)
        #expect(!request.canEmptyEntireTrashWithFinder(remaining: remaining, systemTrashDirectory: trash,
                                                       externalTrashDirectories: []))
        try manager.removeItem(at: dsStore)

        try manager.removeItem(at: target)
        try manager.createDirectory(at: target, withIntermediateDirectories: false)
        #expect(!request.canEmptyEntireTrashWithFinder(remaining: remaining, systemTrashDirectory: trash,
                                                       externalTrashDirectories: []))
    }

    @Test func finderEmptyTrashOutputParsingAndAutomationRecovery() throws {
        #expect(TrashRemovalRequest.parseFinderEmptyTrashOutput("0\n") == .succeeded)
        #expect(TrashRemovalRequest.parseFinderEmptyTrashOutput("-128:User canceled.") == .cancelled)
        #expect(TrashRemovalRequest.parseFinderEmptyTrashOutput("-60006:授權已取消") == .cancelled)
        #expect(TrashRemovalRequest.parseFinderEmptyTrashOutput("-1743:Not authorized to send Apple events to Finder.")
                == .automationDenied("Not authorized to send Apple events to Finder."))
        #expect(TrashRemovalRequest.parseFinderEmptyTrashOutput("-50:Parameter error") == .failed("Parameter error"))

        let fixture = try TrashTestWorkspace()
        defer { fixture.cleanUp() }
        let trash = try fixture.createFolder("Trash")
        let item = trash.appending(path: "GarageBand.app")
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false)
        var rootInfo = stat(), itemInfo = stat()
        try #require(lstat(trash.path, &rootInfo) == 0 && lstat(item.path, &itemInfo) == 0)
        let request = TrashRemovalRequest(directory: trash, device: rootInfo.st_dev, inode: rootInfo.st_ino,
                                          items: [.init(name: item.lastPathComponent, inode: itemInfo.st_ino)])

        let automationFailure = #expect(throws: LocalFileOperations.Failure.self) {
            try request.checkResult(cancelled: false, denied: true, recoveryReason: .finderAutomation,
                                    errors: ["Not authorized to send Apple events to Finder."])
        }
        #expect(automationFailure?.trashRecovery?.recoveryReason == .finderAutomation)
        #expect(automationFailure?.trashRecovery?.items.map(\.name) == [item.lastPathComponent])

        let permissionFailure = #expect(throws: LocalFileOperations.Failure.self) {
            try request.checkResult(cancelled: false, denied: true, errors: ["Operation not permitted"])
        }
        #expect(permissionFailure?.trashRecovery?.recoveryReason == .permission)
    }

    @Test func externalStagingMovesProtectedTrashItemsOutOfTrashAndRestoresOnFailure() throws {
        let fixture = try TrashTestWorkspace()
        defer { fixture.cleanUp() }
        let manager = FileManager.default
        let trash = try fixture.createFolder("Trash")
        let stagingBase = try fixture.createFolder("StagingBase")
        let protected = trash.appending(path: "Protected")
        try manager.createDirectory(at: protected, withIntermediateDirectories: false)
        try Data("secret".utf8).write(to: protected.appending(path: "item.txt"))
        let lockedApp = trash.appending(path: "Locked.app")
        let resources = lockedApp.appending(path: "Contents/Resources")
        try manager.createDirectory(at: resources, withIntermediateDirectories: true)
        try Data([1]).write(to: resources.appending(path: "Icon.icns"))
        let kept = trash.appending(path: "Keep.txt")
        try Data("keep".utf8).write(to: kept)

        try #require(chmod(protected.path, 0o100) == 0)
        try #require(chflags(lockedApp.path, UInt32(UF_IMMUTABLE)) == 0)
        defer {
            _ = chflags(lockedApp.path, 0)
            _ = chmod(protected.path, 0o700)
        }

        var rootInfo = stat(), protectedInfo = stat(), appInfo = stat()
        try #require(lstat(trash.path, &rootInfo) == 0 && lstat(protected.path, &protectedInfo) == 0 && lstat(lockedApp.path, &appInfo) == 0)
        let request = TrashRemovalRequest(
            directory: trash,
            device: rootInfo.st_dev,
            inode: rootInfo.st_ino,
            items: [
                .init(name: protected.lastPathComponent, inode: protectedInfo.st_ino),
                .init(name: lockedApp.lastPathComponent, inode: appInfo.st_ino)
            ]
        )
        let remaining = try request.remainingItems()

        // 1. Cancellation restores staged items and locks back to Trash and cleans up the external staging folder.
        #expect(throws: LocalFileOperations.Failure.self) {
            try request.removeViaExternalStaging(remaining: remaining, stagingBaseDirectory: stagingBase) { commands, _ in
                #expect(!commands.isEmpty)
                #expect(!manager.fileExists(atPath: protected.path))
                #expect(!manager.fileExists(atPath: lockedApp.path))
                #expect(manager.fileExists(atPath: kept.path))
                let stagingDirs = try manager.contentsOfDirectory(atPath: stagingBase.path)
                #expect(stagingDirs.count == 1)
                return .init(cancelled: true, denied: false, errors: [])
            }
        }
        #expect(manager.fileExists(atPath: protected.path))
        #expect(manager.fileExists(atPath: lockedApp.path))
        var restoredProtectedInfo = stat(), restoredAppInfo = stat()
        try #require(lstat(protected.path, &restoredProtectedInfo) == 0 && lstat(lockedApp.path, &restoredAppInfo) == 0)
        #expect(restoredProtectedInfo.st_mode & 0o777 == 0o100)
        #expect(restoredAppInfo.st_flags & UInt32(UF_IMMUTABLE) != 0)
        #expect(try manager.contentsOfDirectory(atPath: stagingBase.path).isEmpty)

        // 2. Denied execution restores staged items back to Trash and surfaces recovery.
        let deniedFailure = #expect(throws: LocalFileOperations.Failure.self) {
            try request.removeViaExternalStaging(remaining: remaining, stagingBaseDirectory: stagingBase) { _, _ in
                .init(cancelled: false, denied: true, errors: ["Operation not permitted"])
            }
        }
        #expect(deniedFailure?.trashRecovery?.items.count == 2)
        #expect(manager.fileExists(atPath: protected.path))
        #expect(manager.fileExists(atPath: lockedApp.path))
        #expect(try manager.contentsOfDirectory(atPath: stagingBase.path).isEmpty)

        // 3. Successful execution removes only staged items while keeping unrelated items in Trash.
        try request.removeViaExternalStaging(remaining: remaining, stagingBaseDirectory: stagingBase) { commands, _ in
            let stagingName = try #require(try manager.contentsOfDirectory(atPath: stagingBase.path).first)
            let stagedProtected = stagingBase.appending(path: stagingName).appending(path: "Protected")
            try #require(chmod(stagedProtected.path, 0o700) == 0)
            for command in commands {
                let process = Process(), output = Pipe()
                process.executableURL = URL(filePath: "/bin/sh")
                process.arguments = ["-c", command]
                process.standardOutput = output
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                try #require(process.terminationStatus == 0)
                let failures = try JSONDecoder().decode([TrashRemovalRequest.RemovalFailure].self, from: data)
                #expect(failures.isEmpty)
            }
            return .init(cancelled: false, denied: false, errors: [])
        }
        #expect(!manager.fileExists(atPath: protected.path))
        #expect(!manager.fileExists(atPath: lockedApp.path))
        #expect(try Data(contentsOf: kept) == Data("keep".utf8))
        #expect(try manager.contentsOfDirectory(atPath: stagingBase.path).isEmpty)
    }
}

private struct TrashTestWorkspace {
    let directory: URL
    private let identifier = "local.notchfinder.trash-tests." + UUID().uuidString

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: identifier, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    func createFolder(_ name: String) throws -> URL {
        let folder = directory.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }

    func cleanUp() {
        try? FileManager.default.removeItem(at: directory)
    }
}
