import XCTest
import Path
import XcodesKit
@testable import XcodesCLIKit

final class ToolDownloaderTests: XCTestCase {
    private var directory: Path!
    private let log = LockedBox("")

    override func setUpWithError() throws {
        Current = .mock
        Current.files = Files()
        Current.files.trashItem = { $0 }
        Current.shell.isatty = { false }
        let log = log
        Current.logging.log = { log.append($0 + "\n") }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        directory = try XCTUnwrap(Path(url: url))
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory.url)
    }

    func test_downloadTakesAllFiles() throws {
        let item = item("Icon Composer.dmg", "Notes.rtf")

        XCTAssertEqual(try ToolDownloader.filesToDownload(from: item, named: nil), item.files)
        XCTAssertEqual(try ToolDownloader.filesToDownload(from: item, named: "notes.RTF"), [item.files[1]])
        assertThrows(.noSuchFile("missing.dmg", available: ["Icon Composer.dmg", "Notes.rtf"])) {
            _ = try ToolDownloader.filesToDownload(from: item, named: "missing.dmg")
        }
    }

    func test_installPicksOnlyInstallable() throws {
        XCTAssertEqual(try ToolDownloader.fileToInstall(from: item("notes.rtf", "tool.DMG"), named: nil).filename, "tool.DMG")
        XCTAssertEqual(try ToolDownloader.fileToInstall(from: item("tool.pkg"), named: nil).filename, "tool.pkg")
    }

    func test_cacheDirectoryMirrorsRemotePath() {
        let directory = { ToolDownloader.cacheDirectory(for: ToolDownload.File(filename: "french.dmg", remotePath: $0, size: nil)) }

        XCTAssertEqual(
            ToolDownloader.cacheDirectory(for: ToolDownload.File(filename: "foo.dmg", remotePath: "/Developer_Tools/Foo/foo.dmg", size: nil)),
            Path.xcodesCaches/"tools/Developer_Tools/Foo"
        )
        XCTAssertNotEqual(directory("/a/french.dmg"), directory("/b/french.dmg"))
    }

    func test_cacheFoldersBelongToTheUser() throws {
        let events = LockedBox<[String]>([])
        Current.files.createDirectory = { url, intermediates, _ in events.append("create \(url.path) \(intermediates)") }
        Current.files.setCurrentUserAsOwner = { events.append("own \($0.string)") }
        let caches = Path.xcodesCaches.string

        let nested = ToolDownload.File(filename: "foo.dmg", remotePath: "/Developer_Tools/Foo/foo.dmg", size: nil)
        XCTAssertEqual(try ToolDownloader.prepareCacheDirectory(for: nested), ToolDownloader.cacheDirectory(for: nested))
        XCTAssertEqual(events.value, [
            "create \(caches)/tools/Developer_Tools/Foo true",
            "own \(caches)",
            "own \(caches)/tools",
            "own \(caches)/tools/Developer_Tools",
            "own \(caches)/tools/Developer_Tools/Foo",
        ])

        events.set([])
        _ = try ToolDownloader.prepareCacheDirectory(for: ToolDownload.File(filename: "foo.dmg", remotePath: "/foo.dmg", size: nil))
        XCTAssertEqual(events.value, ["create \(caches)/tools true", "own \(caches)", "own \(caches)/tools"])
    }

    func test_downloadOnlyOwnsItsFiles() async throws {
        let owned = LockedBox<[String]>([])
        Current.files.setCurrentUserAsOwner = { owned.append($0.string) }
        let reused = try write("done", to: "reused.dmg")
        let files = [file("reused.dmg", size: 4), file("new.dmg", size: 3)]

        for policy in [ToolDownloader.ExistingFilePolicy.stop, .replace] {
            owned.set([])
            _ = try await writing("new").download(files, to: directory, policy: policy)
            XCTAssertEqual(owned.value, [reused.string, (directory/"new.dmg").string], "\(policy)")
        }
    }

    func test_installNeedsChoice() throws {
        let item = item("one.dmg", "two.dmg", "notes.pdf")

        assertThrows(.chooseFile(["one.dmg", "two.dmg"])) {
            _ = try ToolDownloader.fileToInstall(from: item, named: nil)
        }
        XCTAssertEqual(try ToolDownloader.fileToInstall(from: item, named: "Two.dmg").filename, "two.dmg")
    }

    func test_installRejectsOtherTypes() {
        let item = item("tool.zip", "notes.pdf")

        assertThrows(.notInstallable("Tool")) {
            _ = try ToolDownloader.fileToInstall(from: item, named: nil)
        }
        assertThrows(.notInstallable("Tool")) {
            _ = try ToolDownloader.fileToInstall(from: self.item("tool.dmg", "notes.pdf"), named: "notes.pdf")
        }
    }

    func test_sameFilenameStopsBeforeFetching() async throws {
        let existing = try write("mine", to: "Tool.dmg")
        let files = [
            file("first.dmg", size: 3),
            ToolDownload.File(filename: "Tool.dmg", remotePath: "/a/Tool.dmg", size: 4),
            ToolDownload.File(filename: "tool.DMG", remotePath: "/b/tool.DMG", size: 3),
        ]
        let calls = LockedBox(0)
        let downloader = ToolDownloader(usesAria2: false) { _, destination, _ in
            calls.increment()
            return destination.url
        }

        for policy in [ToolDownloader.ExistingFilePolicy.stop, .replace] {
            await assertThrows(.sameFilename("tool.DMG")) {
                _ = try await downloader.download(files, to: self.directory, policy: policy)
            }
        }
        XCTAssertEqual(calls.value, 0)
        XCTAssertEqual(try contents(existing), "mine")
    }

    func test_reusesCompleteFile() async throws {
        let existing = try write("done", to: "tool.dmg")
        let calls = LockedBox(0)
        let downloader = ToolDownloader(usesAria2: false) { _, destination, _ in
            calls.increment()
            return destination.url
        }

        let paths = try await downloader.download([file("tool.dmg", size: 4)], to: directory, policy: .stop)

        XCTAssertEqual(paths, [existing])
        XCTAssertEqual(calls.value, 0)
    }

    func test_stopLeavesDifferentFile() async throws {
        let existing = try write("mine", to: "tool.dmg")

        await assertThrows(.fileExists(existing.string)) {
            _ = try await self.writing("new").download([self.file("tool.dmg", size: 3)], to: self.directory, policy: .stop)
        }
        XCTAssertEqual(try contents(existing), "mine")
    }

    func test_stopChecksEveryFileFirst() async throws {
        let existing = try write("mine", to: "second.dmg")
        let calls = LockedBox(0)
        let downloader = ToolDownloader(usesAria2: false) { _, destination, _ in
            calls.increment()
            return destination.url
        }

        await assertThrows(.fileExists(existing.string)) {
            _ = try await downloader.download([self.file("first.dmg", size: 3), self.file("second.dmg", size: 3)], to: self.directory, policy: .stop)
        }
        XCTAssertEqual(calls.value, 0)
    }

    func test_replaceRemovesOldFileFirst() async throws {
        let existing = try write("mine", to: "tool.dmg")
        let existedAtFetch = LockedBox(true)
        let downloader = ToolDownloader(usesAria2: false) { _, destination, _ in
            existedAtFetch.set(destination.exists)
            try Data("new".utf8).write(to: destination.url)
            return destination.url
        }

        _ = try await downloader.download([file("tool.dmg", size: 3)], to: directory, policy: .replace)

        XCTAssertFalse(existedAtFetch.value)
        XCTAssertEqual(try contents(existing), "new")
    }

    func test_unknownSizeIsAConflict() async throws {
        let existing = try write("mine", to: "tool.dmg")

        await assertThrows(.fileExists(existing.string)) {
            _ = try await self.writing("new").download([self.file("tool.dmg", size: nil)], to: self.directory, policy: .stop)
        }
    }

    func test_aria2PartialResumes() async throws {
        for policy in [ToolDownloader.ExistingFilePolicy.stop, .replace] {
            // The catalog size, because aria2 can preallocate a partial file.
            try write("part", to: "tool.dmg")
            try write("control", to: "tool.dmg.aria2")
            let seen = LockedBox<[String]>([])
            let downloader = ToolDownloader(usesAria2: true) { _, destination, _ in
                if destination.exists { seen.append("file") }
                if (destination.parent/"tool.dmg.aria2").exists { seen.append("control") }
                return destination.url
            }

            _ = try await downloader.download([file("tool.dmg", size: 4)], to: directory, policy: policy)

            XCTAssertEqual(seen.value, ["file", "control"], "\(policy)")
        }
    }

    func test_aria2PartialWithURLSession() async throws {
        let existing = try write("part", to: "tool.dmg")
        let control = try write("control", to: "tool.dmg.aria2")
        let seen = LockedBox<[String]>([])
        let downloader = ToolDownloader(usesAria2: false) { _, destination, _ in
            seen.append("fetch")
            if destination.exists { seen.append("file") }
            if (destination.parent/"tool.dmg.aria2").exists { seen.append("control") }
            try Data("done".utf8).write(to: destination.url)
            return destination.url
        }

        await assertThrows(.fileExists(existing.string)) {
            _ = try await downloader.download([self.file("tool.dmg", size: 4)], to: self.directory, policy: .stop)
        }
        XCTAssertTrue(control.exists)
        XCTAssertEqual(seen.value, [])

        _ = try await downloader.download([file("tool.dmg", size: 4)], to: directory, policy: .replace)

        XCTAssertEqual(seen.value, ["fetch"])
    }

    func test_unauthorizedPageIsRemoved() async throws {
        let downloader = ToolDownloader(usesAria2: false) { _, destination, _ in
            try Data("<html>".utf8).write(to: destination.url)
            throw XcodeInstaller.Error.unauthorized
        }

        do {
            _ = try await downloader.download([file("tool.dmg", size: 4)], to: directory, policy: .stop)
            XCTFail("Expected an error")
        } catch XcodeInstaller.Error.unauthorized {
        }
        XCTAssertFalse((directory/"tool.dmg").exists)
    }

    func test_successfulResponsesAreDownloads() async throws {
        for status in [200, 206] {
            stubResponse(status: status)

            let paths = try await ToolDownloader(downloader: .urlSession).download([file("\(status).dmg", size: 6)], to: directory, policy: .stop)

            XCTAssertEqual(paths, [directory/"\(status).dmg"])
            XCTAssertEqual(try contents(paths[0]), "<html>")
        }
    }

    func test_errorPagesAreRemovedWithoutRetrying() async throws {
        let cases: [(status: Int, page: String, error: XcodeInstaller.Error)] = [
            (404, "tool.dmg", .unsuccessfulResponse(statusCode: 404)),
            (503, "tool.dmg", .unsuccessfulResponse(statusCode: 503)),
            (200, "unauthorized", .unauthorized),
            (403, "unauthorized", .unauthorized),
        ]
        for (status, page, expected) in cases {
            let attempts = stubResponse(status: status, page: page)

            do {
                _ = try await ToolDownloader(downloader: .urlSession).download([file("tool.dmg", size: 6)], to: directory, policy: .stop)
                XCTFail("Expected an error for \(status)")
            } catch {
                XCTAssertEqual(error as? XcodeInstaller.Error, expected)
            }

            XCTAssertEqual(attempts.value, 1, "\(status)")
            XCTAssertFalse((directory/"tool.dmg").exists, "\(status)")
        }
    }

    func test_errorResponsesAreNotRetried() {
        XCTAssertFalse(Downloader.shouldRetryDownloadError(XcodeInstaller.Error.unsuccessfulResponse(statusCode: 503)))
        XCTAssertFalse(Downloader.shouldRetryDownloadError(XcodeInstaller.Error.unauthorized))
        XCTAssertTrue(Downloader.shouldRetryDownloadError(URLError(.networkConnectionLost)))
    }

    // Called directly because Xcode and runtime downloads would take a leftover page for a finished archive.
    func test_downloaderLeavesNothingAfterAnErrorResponse() async throws {
        let destination = directory/"Xcode.xip"
        let resumeData = try write("resume", to: "Xcode.xip.resumedata")
        stubResponse(status: 503)

        do {
            _ = try await Downloader.urlSession.download(url: file("Xcode.xip").url, to: destination) { _ in }
            XCTFail("Expected an error")
        } catch {
            XCTAssertEqual(error as? XcodeInstaller.Error, .unsuccessfulResponse(statusCode: 503))
        }

        XCTAssertFalse(destination.exists)
        XCTAssertFalse(resumeData.exists)
    }

    func test_errorResponseNamesTheStatus() {
        XCTAssertEqual(XcodeInstaller.Error.unsuccessfulResponse(statusCode: 503).errorDescription,
                       "The download failed because the server returned HTTP status 503. Try again later.")
    }

    func test_unauthorizedResumeKeepsPartial() async throws {
        let existing = try write("part", to: "tool.dmg")
        try write("control", to: "tool.dmg.aria2")
        let downloader = ToolDownloader(usesAria2: true) { _, _, _ in
            throw XcodeInstaller.Error.unauthorized
        }

        do {
            _ = try await downloader.download([file("tool.dmg", size: 4)], to: directory, policy: .stop)
            XCTFail("Expected an error")
        } catch XcodeInstaller.Error.unauthorized {
        }
        XCTAssertEqual(try contents(existing), "part")
    }

    func test_otherFailureKeepsPartial() async throws {
        let downloader = ToolDownloader(usesAria2: false) { _, destination, _ in
            try Data("pa".utf8).write(to: destination.url)
            throw URLError(.networkConnectionLost)
        }

        do {
            _ = try await downloader.download([file("tool.dmg", size: 4)], to: directory, policy: .stop)
            XCTFail("Expected an error")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .networkConnectionLost)
        }
        XCTAssertEqual(try contents(directory/"tool.dmg"), "pa")
    }

    func test_sizeMismatchWarns() async throws {
        let paths = try await writing("short").download([file("tool.dmg", size: 100)], to: directory, policy: .stop)

        XCTAssertEqual(paths, [directory/"tool.dmg"])
        XCTAssertTrue(log.value.contains("Warning"), log.value)
        XCTAssertTrue(log.value.contains("tool.dmg"), log.value)
    }

    private func file(_ filename: String, size: Int64? = nil) -> ToolDownload.File {
        ToolDownload.File(filename: filename, remotePath: "/Developer_Tools/\(filename)", size: size)
    }

    private func item(_ filenames: String...) -> ToolDownload {
        ToolDownload(name: "Tool", date: nil, files: filenames.map { file($0) })
    }

    private func writing(_ text: String) -> ToolDownloader {
        ToolDownloader(usesAria2: false) { _, destination, _ in
            try Data(text.utf8).write(to: destination.url)
            return destination.url
        }
    }

    // Like URLSession, saves whatever body arrives, whatever the status.
    @discardableResult
    private func stubResponse(status: Int, page: String = "tool.dmg") -> LockedBox<Int> {
        let attempts = LockedBox(0)
        Current.network.downloadTask = { request, destination, _ in
            attempts.increment()
            return (Progress(), Task {
                try Data("<html>".utf8).write(to: destination)
                let url = request.url!.deletingLastPathComponent().appendingPathComponent(page)
                return (destination, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
            })
        }
        return attempts
    }

    @discardableResult
    private func write(_ text: String, to filename: String) throws -> Path {
        let path = directory/filename
        try Data(text.utf8).write(to: path.url)
        return path
    }

    private func contents(_ path: Path) throws -> String {
        String(decoding: try Data(contentsOf: path.url), as: UTF8.self)
    }

    private func assertThrows(_ expected: ToolError, file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> Void) {
        XCTAssertThrowsError(try body(), file: file, line: line) {
            XCTAssertEqual($0 as? ToolError, expected, file: file, line: line)
        }
    }

    private func assertThrows(_ expected: ToolError, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ToolError, expected, file: file, line: line)
        }
    }
}
