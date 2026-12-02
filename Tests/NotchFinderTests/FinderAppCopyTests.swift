import Foundation
import Testing
@testable import NotchFinder

struct FinderAppCopyTests {
    @Test func cleanupRequiresANewCompleteIndependentCopyOfTheDraggedBundle() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let source = root.appending(path: "Image/Sample.app")
        let executables = source.appending(path: "Contents/MacOS")
        let applications = root.appending(path: "Applications")
        let destination = applications.appending(path: "Sample.app")
        try files.createDirectory(at: applications, withIntermediateDirectories: true)
        try files.createDirectory(at: executables, withIntermediateDirectories: true)
        let plist = ["CFBundleExecutable": "Sample", "CFBundleIdentifier": "local.notchfinder.sample"]
        try PropertyListEncoder().encode(plist).write(to: source.appending(path: "Contents/Info.plist"))
        let executable = executables.appending(path: "Sample")
        try Data("#!/bin/sh\n".utf8).write(to: executable)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)

        let first = try #require(FinderAppCopy(source: source, applications: applications))
        #expect(!first.hasCompleted())
        try files.createSymbolicLink(at: destination, withDestinationURL: source)
        #expect(!first.hasCompleted())
        try files.removeItem(at: destination)
        try files.createDirectory(at: destination, withIntermediateDirectories: false)
        #expect(!first.hasCompleted())
        try files.copyItem(at: source.appending(path: "Contents"), to: destination.appending(path: "Contents"))
        #expect(first.hasCompleted())

        let replacement = try #require(FinderAppCopy(source: source, applications: applications))
        #expect(!replacement.hasCompleted())
        try files.moveItem(at: destination, to: root.appending(path: "Old.app"))
        try files.copyItem(at: source, to: destination)
        #expect(replacement.hasCompleted())

        try files.moveItem(at: source, to: root.appending(path: "Original.app"))
        try files.copyItem(at: destination, to: source)
        #expect(!replacement.hasCompleted())
    }
}
