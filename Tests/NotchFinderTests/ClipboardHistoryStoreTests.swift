import AppKit
import Testing
@testable import NotchFinder

extension AppKitTests.ClipboardHistoryStoreTests {
    @Test func deletingPreviewBeforeNextSampleDoesNotSuppressNewCopy() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let history = ClipboardHistory(pasteboard: board, defaults: fixture.defaults, storageURL: fixture.archive)
        history.setPreviewVisible(true)
        try #require(ClipboardContents.text("A").write(to: board))
        history.setRecording(true)
        defer { history.setRecording(false); history.setPreviewVisible(false) }
        let previous = try #require(history.timeline.rows.first)
        try #require(ClipboardContents.text("B").write(to: board))
        history.delete(previous)
        history.sample(allowPrompt: true)
        history.sample(allowPrompt: true)
        #expect(history.timeline.current?.contents == .text("B"))
        history.finishSaving()
        #expect(try ClipboardHistoryStore(url: fixture.archive).load().entries.map(\.contents) == [.text("B")])
    }

    @Test func styledTextKeepsItsRTFAndHTMLThroughHistoryAndRestore() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let styled = NSAttributedString(string: "Bold move", attributes: [.font: NSFont.boldSystemFont(ofSize: 14)])
        let rtf = try #require(styled.rtf(from: NSRange(location: 0, length: styled.length)))
        let html = Data("<b>Bold</b> move".utf8)
        board.clearContents()
        try #require(board.setData(rtf, forType: .rtf))
        try #require(board.setData(html, forType: .html))
        try #require(board.setString("Bold move", forType: .string))
        let expected = ClipboardContents.richText("Bold move", .init(rtf: rtf, html: html))
        #expect(ClipboardContents.read(from: board) == expected)

        let history = ClipboardHistory(pasteboard: board, defaults: fixture.defaults, storageURL: fixture.archive)
        history.setRecording(true)
        defer { history.setRecording(false) }
        try #require(ClipboardContents.text("Plain").write(to: board))
        history.sample(allowPrompt: true)
        #expect(history.entries.map(\.contents) == [.text("Plain"), expected])
        history.finishSaving()
        #expect(try ClipboardHistoryStore(url: fixture.archive).load().entries.map(\.contents) == [.text("Plain"), expected])

        let row = try #require(history.timeline.rows.first { $0.contents == expected })
        #expect(history.restore(row) != nil)
        #expect(board.data(forType: .rtf) == rtf)
        #expect(board.data(forType: .html) == html)
        #expect(board.string(forType: .string) == "Bold move")
        history.sample(allowPrompt: true)
        #expect(history.entries.map(\.contents) == [expected, .text("Plain")])
    }

    @Test func aCopyMadeJustBeforeLeavingAnExcludedAppIsNotRecorded() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var frontmost: String? = "com.example.passwords"
        let history = ClipboardHistory(pasteboard: board, defaults: fixture.defaults, storageURL: fixture.archive,
                                       frontmostApp: { frontmost })
        history.setExcluded(true, app: "com.example.passwords")
        history.setPreviewVisible(true)
        history.setRecording(true)
        defer { history.setRecording(false); history.setPreviewVisible(false) }

        // The copy and the switch to another app both happen before the next sample.
        try #require(ClipboardContents.text("secret").write(to: board))
        frontmost = "com.example.editor"
        history.sample(allowPrompt: true)
        history.sample(allowPrompt: true)
        #expect(history.entries.isEmpty && history.timeline.rows.isEmpty)

        try #require(ClipboardContents.text("public").write(to: board))
        history.sample(allowPrompt: true)
        #expect(history.entries.map(\.contents) == [.text("public")])
    }

    @Test func entryLimitIsAdjustablePersistsAndTrimsTheOldestUnpinnedItems() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let pinned = ClipboardHistory.Entry(copiedAt: .now.addingTimeInterval(-3_600), contents: .text("Pinned"), isPinned: true)
        try ClipboardHistoryStore(url: fixture.archive).save([pinned])
        let history = ClipboardHistory(pasteboard: board, defaults: fixture.defaults, storageURL: fixture.archive)
        #expect(history.entryLimit == ClipboardHistoryStore.defaultEntryLimit)
        history.entryLimit = 100
        history.setRecording(true)
        for index in 0..<120 {
            board.clearContents()
            try #require(board.setString("Item \(index)", forType: .string))
            history.sample(allowPrompt: true)
        }
        #expect(history.entries.count == 100)
        history.setRecording(false)
        history.finishSaving()

        let reopened = ClipboardHistory(pasteboard: board, defaults: fixture.defaults, storageURL: fixture.archive)
        #expect(reopened.entryLimit == 100)
        #expect(reopened.entries.count == 100)
        reopened.entryLimit = 30
        #expect(reopened.entries.count == 30)
        #expect(reopened.entries.contains { $0.id == pinned.id })
        #expect(reopened.entries.first?.contents == .text("Item 119"))
        reopened.finishSaving()
        #expect(try ClipboardHistoryStore(url: fixture.archive).load().entries.count == 30)
    }

    @Test func styledPreviewKeepsFontTraitsAndDropsSourceColors() throws {
        let styled = NSMutableAttributedString(string: "Bold plain")
        styled.addAttributes([.font: NSFont.boldSystemFont(ofSize: 14), .foregroundColor: NSColor.black,
                              .backgroundColor: NSColor.white], range: NSRange(location: 0, length: 4))
        let rtf = try #require(styled.rtf(from: NSRange(location: 0, length: styled.length)))
        let preview = try #require(ClipboardStyledText.sanitized(rtf: rtf, limit: 7))
        #expect(preview.string == "Bold pl")
        let attributes = preview.attributes(at: 0, effectiveRange: nil)
        let font = try #require(attributes[.font] as? NSFont)
        #expect(font.fontDescriptor.symbolicTraits.contains(.bold))
        #expect(attributes[.foregroundColor] == nil && attributes[.backgroundColor] == nil)
        #expect(String(ClipboardStyledText.attributed(preview, baseSize: 13).characters) == "Bold pl")
        #expect(ClipboardStyledText.sanitized(rtf: Data("not rtf".utf8), limit: 7) == nil)
    }

    @Test func textCopiedWithAnImageKeepsBothThroughHistoryAndRestore() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let image = Data(repeating: 0xAB, count: 4_096)
        board.clearContents()
        try #require(board.setData(image, forType: .png))
        try #require(board.setString("https://example.com/cat.png", forType: .string))
        let expected = ClipboardContents.richText("https://example.com/cat.png",
                                                  .init(imageType: NSPasteboard.PasteboardType.png.rawValue, image: image))
        #expect(ClipboardContents.read(from: board) == expected)
        #expect(expected.imageData == image && expected.byteCount == 27 + image.count)

        let history = ClipboardHistory(pasteboard: board, defaults: fixture.defaults, storageURL: fixture.archive)
        history.setRecording(true)
        defer { history.setRecording(false) }
        try #require(ClipboardContents.text("Plain").write(to: board))
        history.sample(allowPrompt: true)
        history.finishSaving()
        #expect(try ClipboardHistoryStore(url: fixture.archive).load().entries.map(\.contents) == [.text("Plain"), expected])

        let row = try #require(history.timeline.rows.first { $0.contents == expected })
        #expect(history.restore(row) != nil)
        #expect(board.data(forType: .png) == image)
        #expect(board.string(forType: .string) == "https://example.com/cat.png")

        board.clearContents()
        try #require(board.setData(Data(repeating: 0, count: ClipboardTextFormats.maxImageBytes + 1), forType: .png))
        try #require(board.setString("Too big", forType: .string))
        #expect(ClipboardContents.read(from: board) == .text("Too big"))
    }

    @Test func htmlPreviewKeepsStructureAndStylesWithoutLoadingAnything() throws {
        let html = """
        <meta charset='utf-8'><p>Hello <b>bold</b> and
          <span style="font-weight: 700; font-style: italic">both</span></p>
        <p><a href="https://example.com/page">link</a><img src="https://tracker.example/pixel.png">
        <script>alert(1)</script><a href="file:///etc/passwd">local</a></p>
        <ul><li>中文 <s>gone</s></li></ul><b style="font-weight:normal">plain</b>
        """
        let preview = try #require(ClipboardStyledText.styled(html: Data(html.utf8), limit: 20_000))
        #expect(preview.string == "Hello bold and both\nlink local\n• 中文 gone\nplain")
        func attributes(of word: String) -> [NSAttributedString.Key: Any] {
            preview.attributes(at: (preview.string as NSString).range(of: word).location, effectiveRange: nil)
        }
        func traits(of word: String) -> NSFontDescriptor.SymbolicTraits {
            (attributes(of: word)[.font] as? NSFont)?.fontDescriptor.symbolicTraits ?? []
        }
        #expect(traits(of: "bold").contains(.bold) && !traits(of: "Hello").contains(.bold))
        #expect(traits(of: "both").isSuperset(of: [.bold, .italic]))
        #expect(!traits(of: "plain").contains(.bold))
        #expect(attributes(of: "link")[.link] as? URL == URL(string: "https://example.com/page"))
        #expect(attributes(of: "local")[.link] == nil)
        #expect(attributes(of: "gone")[.strikethroughStyle] != nil)
        #expect(ClipboardStyledText.styled(html: Data(html.utf8), limit: 9)?.string == "Hello bol")
        #expect(ClipboardStyledText.styled(html: Data("<img src='https://example.com/a.png'>".utf8), limit: 100) == nil)
    }

    @Test func deeplyNestedHTMLFallsBackToPlainText() async throws {
        func nested(_ open: String, _ close: String, _ count: Int) -> String {
            String(repeating: open, count: count) + "<b>deep</b>" + String(repeating: close, count: count)
        }
        // Previews are made in the background, where the stack is much smaller than on the main thread.
        func styled(_ html: String) async -> String? {
            await Task.detached { ClipboardStyledText.styled(html: Data(html.utf8), limit: 20_000)?.string }.value
        }
        for count in [300, 20_000] {
            for (open, close) in [("<div>", "</div>"), ("<ul><li>", "</li></ul>"), ("<span>", ""), ("<DIV title='</div>'>", "</DIV>"),
                                  ("<table><tr><td>", "</td></tr></table>"), ("<div></b>", "</div>")] {
                #expect(await styled(nested(open, close, count)) == nil, "\(open) × \(count)")
            }
        }
        // The deepest pages that are still read.
        #expect(await styled(nested("<div>", "</div>", 190)) == "deep")
        #expect(await styled(nested("<table><tbody><tr><td>", "</td></tr></tbody></table>", 190)) == "deep")
        #expect(await styled(nested("<ul><li><p>", "</p></li></ul>", 190))?.contains("deep") == true)
        // Broken pages can nest deeper than the check can tell, and are read without overflowing the stack.
        #expect(await styled(nested("<td><li>", "", 2000))?.hasSuffix("deep") == true)
        // Long pages whose tags do not nest.
        for flat in ["<p>a", "<li>a", "a<br>", "a<img src='x'>", "<div>a</div>", "a<path/>", "<!-- <div> -->a",
                     "<script>'<div>'</script>a", "<span title='<div>'>a</span>"] {
            let text = await styled(String(repeating: flat, count: 2000) + "<b>end</b>")
            #expect(text?.hasSuffix("end") == true, "\(flat)")
        }
    }

    @Test func oversizedStyledRepresentationsFallBackToPlainText() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()
        try #require(board.setData(Data(repeating: 0x20, count: ClipboardTextFormats.maxBytes + 1), forType: .html))
        try #require(board.setString("Huge page", forType: .string))
        #expect(ClipboardContents.read(from: board) == .text("Huge page"))
    }

    @Test func copiesFromExcludedAppsAreNeitherRecordedNorShown() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var frontmost: String? = "com.example.editor"
        let history = ClipboardHistory(pasteboard: board, defaults: fixture.defaults, storageURL: fixture.archive,
                                       frontmostApp: { frontmost })
        history.setExcluded(true, app: "com.example.passwords")
        history.setRecording(true)
        history.setPreviewVisible(true)
        defer { history.setRecording(false); history.setPreviewVisible(false) }

        frontmost = "com.example.passwords"
        try #require(ClipboardContents.text("secret").write(to: board))
        history.sample(allowPrompt: true)
        #expect(history.entries.isEmpty)
        #expect(history.timeline.rows.isEmpty)

        frontmost = "com.example.editor"
        // Sampling the same copy again from another app must not reveal it.
        history.sample(allowPrompt: true)
        #expect(history.timeline.rows.isEmpty)
        try #require(ClipboardContents.text("public").write(to: board))
        history.sample(allowPrompt: true)
        #expect(history.entries.map(\.contents) == [.text("public")])

        history.setExcluded(false, app: "com.example.passwords")
        #expect(history.excludedApps.isEmpty)
        let reloaded = ClipboardHistory(pasteboard: board, defaults: fixture.defaults, storageURL: fixture.archive)
        #expect(reloaded.excludedApps.isEmpty)
    }

    @Test func clipboardSearchPublishesOnlyMatchesForTheCurrentQueryAndRows() async throws {
        let text = ClipboardHistory.Row.recorded(.init(copiedAt: .now, contents: .text("Café near home")))
        let file = ClipboardHistory.Row.current(.init(contents: .files([URL(filePath: "/tmp/CAFE.pdf")]), changeCount: 1))
        let rows = [text, file]
        let first = ClipboardSearch(query: "  cafe\n", rows: rows)
        let second = ClipboardSearch(query: ".pdf", rows: rows)
        let secondMatches = try await second.run(in: rows)
        let late = try await first.run(in: rows)
        #expect(first.visibleRows(in: rows, using: late)?.map(\.id) == rows.map(\.id))
        #expect(second.visibleRows(in: rows, using: late) == nil)
        #expect(second.visibleRows(in: rows, using: secondMatches)?.map(\.id) == [file.id])

        let filtered = [text]
        let filesExcluded = ClipboardSearch(query: ".pdf", rows: filtered)
        #expect(filesExcluded.visibleRows(in: filtered, using: secondMatches) == nil)
        let empty = try await filesExcluded.run(in: filtered)
        #expect(filesExcluded.visibleRows(in: filtered, using: empty)?.isEmpty == true)
        let cleared = ClipboardSearch(query: " ", rows: rows)
        #expect(cleared.visibleRows(in: rows, using: late)?.map(\.id) == rows.map(\.id))

        let updated = [text, ClipboardHistory.Row.current(.init(contents: .text("updated"), changeCount: 2))]
        #expect(ClipboardSearch(query: ".pdf", rows: updated).visibleRows(in: updated, using: secondMatches) == nil)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await first.run(in: rows)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test func oldHistoryMigratesAndDuplicateCopiesReusePayloadFiles() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let entries = fixture.entries
        try fixture.writeLegacy(entries)

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let history = ClipboardHistory(pasteboard: board, defaults: fixture.defaults, storageURL: fixture.archive)
        history.finishSaving()
        #expect(history.entries == entries)

        let store = ClipboardHistoryStore(url: fixture.archive)
        let migrated = try store.load()
        #expect(migrated.entries == entries)
        #expect(!migrated.needsRewrite)
        let indexSize = try fixture.archive.resourceValues(forKeys: [.fileSizeKey]).fileSize
        #expect(try #require(indexSize) < 4_096)

        let payload = fixture.payloadURL(for: entries[0].id)
        let raw = try Data(contentsOf: payload)
        let attributes = try FileManager.default.attributesOfItem(atPath: payload.path)
        let originalInode = try #require(attributes[.systemFileNumber] as? NSNumber)
        #expect(raw == fixture.image)
        #expect(attributes[.posixPermissions] as? Int == 0o600)

        history.setPreviewVisible(true)
        history.setRecording(true)
        let first = try #require(history.timeline.rows.first)
        try #require(history.restore(first) != nil)
        #expect(board.data(forType: .png) == fixture.image)
        history.finishSaving()
        let updated = try store.load()
        #expect(updated.entries.first?.id == entries[0].id)
        #expect(updated.entries.first?.copiedAt != entries[0].copiedAt)
        let newAttributes = try FileManager.default.attributesOfItem(atPath: payload.path)
        #expect(newAttributes[.systemFileNumber] as? NSNumber == originalInode)

        history.clear()
        history.finishSaving()
        #expect(try store.load().entries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: payload.path))
        #expect(history.timeline.current?.contents == entries[0].contents)
        history.setRecording(false)
        history.setPreviewVisible(false)
    }

    @Test func failedMigrationPreservesOriginalArchiveForRetry() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let entries = fixture.entries
        try fixture.writeLegacy(entries)
        let original = try Data(contentsOf: fixture.archive)
        try Data([1]).write(to: fixture.payloadDirectory)

        let store = ClipboardHistoryStore(url: fixture.archive)
        #expect(throws: CocoaError.self) { try store.save(entries) }
        #expect(try Data(contentsOf: fixture.archive) == original)
        #expect(try store.load().entries == entries)

        try FileManager.default.removeItem(at: fixture.payloadDirectory)
        try store.save(entries)
        #expect(try store.load().entries == entries)
        #expect(try !store.load().needsRewrite)
    }

    @Test func missingPayloadKeepsOtherEntriesAndCleansUnreferencedFiles() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let entries = fixture.entries
        let store = ClipboardHistoryStore(url: fixture.archive)
        try store.save(entries)
        let orphan = fixture.payloadURL(for: UUID())
        try Data([1]).write(to: orphan)
        try FileManager.default.removeItem(at: fixture.payloadURL(for: entries[0].id))

        let loaded = try store.load()
        #expect(loaded.entries == Array(entries.dropFirst()))
        #expect(loaded.needsRewrite)
        try store.save(loaded.entries)
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(try !store.load().needsRewrite)
    }

    @Test func unreadableHistoryIsKeptUntilTheUserClearsIt() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ClipboardHistoryStore(url: fixture.archive)
        var saved = fixture.entries
        saved[1].isPinned = true
        try store.save(saved)
        let locked = fixture.payloadURL(for: saved[0].id)
        try #require(chmod(locked.path, 0) == 0)

        let history = ClipboardHistory(pasteboard: board, defaults: fixture.defaults, storageURL: fixture.archive)
        #expect(history.storageFailed && history.entries.isEmpty && history.canClear)
        try #require(ClipboardContents.text("New").write(to: board))
        history.setRecording(true)
        defer { history.setRecording(false) }
        history.retention = .month
        history.finishSaving()
        #expect(history.entries.map(\.contents) == [.text("New")])
        #expect(history.storageFailed)

        // The next launch can read everything again.
        try #require(chmod(locked.path, 0o600) == 0)
        #expect(try store.load().entries == saved)

        history.clear()
        history.finishSaving()
        #expect(try store.load().entries.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.payloadDirectory.path).isEmpty)
        try #require(ClipboardContents.text("Saved again").write(to: board))
        history.sample(allowPrompt: true)
        history.finishSaving()
        #expect(try store.load().entries.map(\.contents) == [.text("Saved again")])
    }

    @Test func copiesMadeWhileRecordingIsOffStayOutOfTheHistory() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var frontmost: String? = "com.example.editor"
        func makeHistory() -> ClipboardHistory {
            ClipboardHistory(pasteboard: board, defaults: fixture.defaults, storageURL: fixture.archive,
                             frontmostApp: { frontmost })
        }
        let history = makeHistory()
        history.setExcluded(true, app: "com.example.passwords")
        // Turning recording on for the first time still keeps what is on the clipboard.
        try #require(ClipboardContents.text("first").write(to: board))
        history.setRecording(true)
        #expect(history.entries.map(\.contents) == [.text("first")])

        history.setRecording(false)
        frontmost = "com.example.passwords"
        try #require(ClipboardContents.text("secret").write(to: board))
        frontmost = "com.example.editor"
        history.setRecording(true)
        history.sample(allowPrompt: true)
        #expect(history.entries.map(\.contents) == [.text("first")])
        try #require(ClipboardContents.text("second").write(to: board))
        history.sample(allowPrompt: true)
        #expect(history.entries.map(\.contents) == [.text("second"), .text("first")])

        // The same holds when the app was relaunched in between.
        history.setRecording(false)
        history.finishSaving()
        try #require(ClipboardContents.text("secret").write(to: board))
        let relaunched = makeHistory()
        relaunched.setRecording(true)
        defer { relaunched.setRecording(false) }
        #expect(relaunched.entries.map(\.contents) == [.text("second"), .text("first")])
    }

    @Test func rapidUpdatesPersistTheLatestEntriesAndClearWins() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let history = ClipboardHistory(pasteboard: board, defaults: fixture.defaults, storageURL: fixture.archive)
        let store = ClipboardHistoryStore(url: fixture.archive)
        history.setRecording(true)
        for index in 0..<44 {
            board.clearContents()
            try #require(board.setString("Item \(index)", forType: .string))
            history.sample(allowPrompt: true)
        }
        history.finishSaving()
        #expect(try store.load().entries.map(\.contents) == (14..<44).reversed().map { .text("Item \($0)") })

        for index in 44..<64 {
            board.clearContents()
            try #require(board.setString("Item \(index)", forType: .string))
            history.sample(allowPrompt: true)
        }
        history.clear()
        history.finishSaving()
        #expect(try store.load().entries.isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.payloadDirectory.path).isEmpty)
        history.setRecording(false)
    }

    @Test func pinnedEntriesSurviveExpirationAndEvictionAndSingleDeleteRemovesPayload() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ClipboardHistoryStore(url: fixture.archive)
        let expiredPinned = ClipboardHistory.Entry(
            copiedAt: .now.addingTimeInterval(-30 * 86_400),
            contents: .text("Pinned Forever"),
            isPinned: true
        )
        let expiredUnpinned = ClipboardHistory.Entry(
            copiedAt: .now.addingTimeInterval(-30 * 86_400),
            contents: .text("Expired Unpinned"),
            isPinned: false
        )
        try store.save([expiredPinned, expiredUnpinned])

        let history = ClipboardHistory(pasteboard: board, defaults: fixture.defaults, storageURL: fixture.archive)
        history.retention = .day
        history.finishSaving()
        #expect(history.entries.map(\.contents) == [.text("Pinned Forever")])
        #expect(history.entries.first?.isPinned == true)
        let expiredRow = try #require(history.timeline.rows.first)
        #expect(history.availableContents(for: expiredRow) == expiredPinned.contents)
        #expect(history.restore(expiredRow) != nil)
        #expect(board.string(forType: .string) == "Pinned Forever")
        board.clearContents()

        history.setPreviewVisible(true)
        history.setRecording(true)
        for index in 0..<35 {
            board.clearContents()
            try #require(board.setString("Transient \(index)", forType: .string))
            history.sample(allowPrompt: true)
        }
        history.finishSaving()
        #expect(history.entries.count == ClipboardHistoryStore.defaultEntryLimit)
        #expect(history.entries.contains { $0.id == expiredPinned.id && $0.isPinned })

        let latestRow = try #require(history.timeline.rows.first { $0.contents == .text("Transient 34") })
        let latestPayloadID = try #require(history.entries.first { $0.contents == .text("Transient 34") }?.id)
        #expect(FileManager.default.fileExists(atPath: fixture.payloadURL(for: latestPayloadID).path))
        history.delete(latestRow)
        history.finishSaving()
        #expect(!history.entries.contains { $0.id == latestPayloadID })
        #expect(!FileManager.default.fileExists(atPath: fixture.payloadURL(for: latestPayloadID).path))
        // Unchanged pasteboard content stays suppressed after explicit deletion until a new copy arrives.
        history.sample(allowPrompt: true)
        #expect(!history.timeline.rows.contains { $0.contents == .text("Transient 34") })

        let pinnedRow = try #require(history.timeline.rows.first { $0.contents == .text("Pinned Forever") })
        history.togglePin(pinnedRow)
        history.finishSaving()
        #expect(!history.entries.contains { $0.id == expiredPinned.id })
        history.setRecording(false)
        history.setPreviewVisible(false)
    }

    @Test(arguments: [false, true])
    func aNewPinCannotDisplaceExistingPins(atByteLimit: Bool) throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let store = ClipboardHistoryStore(url: fixture.archive)
        let originals: [ClipboardHistory.Entry]
        if atByteLimit {
            let image = Data(repeating: 0, count: ClipboardHistoryStore.maxPayloadBytes - 1)
            originals = [.init(copiedAt: .now, contents: .image(type: "public.png", data: image), isPinned: true)]
        } else {
            originals = (0..<ClipboardHistoryStore.defaultEntryLimit).map {
                .init(copiedAt: .now, contents: .text("Pin \($0)"), isPinned: true)
            }
        }
        try store.save(originals)
        let history = ClipboardHistory(pasteboard: board, defaults: fixture.defaults, storageURL: fixture.archive)
        history.setPreviewVisible(true)
        try #require(board.setString("New pin", forType: .string))
        history.setRecording(true)
        defer { history.setRecording(false); history.setPreviewVisible(false) }
        let current = try #require(history.timeline.rows.first)
        #expect(history.pinAvailability(for: current) == .atCapacity)
        history.togglePin(current)
        history.finishSaving()
        #expect(history.entries == originals)
        #expect(try store.load().entries == originals)

        let released = try #require(originals.last)
        history.togglePin(.recorded(released))
        #expect(history.pinAvailability(for: current) == .available)
        history.togglePin(current)
        history.finishSaving()
        let saved = try store.load().entries.filter(\.isPinned)
        #expect(saved.first?.contents == .text("New pin"))
        #expect(saved.dropFirst().map(\.id) == originals.dropLast().map(\.id))
    }

    @Test func oversizedCopyKeepsOlderEntriesThatFitBesideAPinnedItem() throws {
        let fixture = try Fixture()
        defer { fixture.cleanUp() }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let pinned = ClipboardHistory.Entry(
            copiedAt: .now,
            contents: .image(type: "public.png", data: Data(repeating: 0, count: ClipboardHistoryStore.maxPayloadBytes - 32)),
            isPinned: true
        )
        let text = ClipboardHistory.Entry(copiedAt: .now, contents: .text("keep me"))
        let store = ClipboardHistoryStore(url: fixture.archive)
        try store.save([pinned, text])
        let history = ClipboardHistory(pasteboard: board, defaults: fixture.defaults, storageURL: fixture.archive)
        try #require(board.setString(String(repeating: "x", count: 33), forType: .string))
        history.setRecording(true)
        defer { history.setRecording(false) }
        history.finishSaving()
        #expect(history.entries.map(\.id) == [pinned.id, text.id])
        #expect(try store.load().entries.map(\.id) == [pinned.id, text.id])
    }

    private struct Fixture {
        let directory: URL
        let defaults: UserDefaults
        private let name = "local.notchfinder.clipboard-store-test." + UUID().uuidString
        let image = Data(repeating: 0xBA, count: 512 * 1024)

        init() throws {
            directory = FileManager.default.temporaryDirectory.appending(path: name, directoryHint: .isDirectory)
            defaults = try #require(UserDefaults(suiteName: name))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }

        var archive: URL { directory.appending(path: "History.plist") }
        var payloadDirectory: URL { directory.appending(path: "History.plist.payloads", directoryHint: .isDirectory) }

        var entries: [ClipboardHistory.Entry] {
            let date = Date(timeIntervalSince1970: floor(Date.now.timeIntervalSince1970) - 120)
            return [
                .init(copiedAt: date, contents: .image(type: "public.png", data: image)),
                .init(copiedAt: date.addingTimeInterval(-10), contents: .text("測試文字")),
                .init(copiedAt: date.addingTimeInterval(-20), contents: .files([directory.appending(path: "example.txt")]))
            ]
        }

        func payloadURL(for id: UUID) -> URL {
            payloadDirectory.appending(path: id.uuidString + ".blob")
        }

        func writeLegacy(_ entries: [ClipboardHistory.Entry]) throws {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            try encoder.encode(entries).write(to: archive)
        }

        func cleanUp() {
            defaults.removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: directory)
        }
    }
}
