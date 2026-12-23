import XCTest
import os
import Path
@testable import XcodesCLIKit
@testable import xcodes

final class ToolsCommandTests: XCTestCase {
    func test_listIsTheDefaultSubcommand() throws {
        let cases: [([String], [String])] = [
            (["tools"], []),
            (["tools", "composer"], ["composer"]),
            (["tools", "icon", "composer"], ["icon", "composer"]),
            (["tools", "list", "composer"], ["composer"]),
        ]

        for (arguments, query) in cases {
            let command = try XCTUnwrap(Xcodes.parseAsRoot(arguments) as? Xcodes.Tools.List, "\(arguments)")
            XCTAssertEqual(command.query, query, "\(arguments)")
        }
    }

    func test_downloadParsesNameAndFile() throws {
        let arguments = ["tools", "download", "Icon", "Composer", "1.2", "--file", "a.dmg"]

        let command = try XCTUnwrap(Xcodes.parseAsRoot(arguments) as? Xcodes.Tools.Download)

        XCTAssertEqual(command.name, ["Icon", "Composer", "1.2"])
        XCTAssertEqual(command.file, "a.dmg")
        XCTAssertThrowsError(try Xcodes.parseAsRoot(["tools", "download"]))
    }

    func test_installParsesNameAndFlags() throws {
        let arguments = ["tools", "install", "Icon", "Composer", "--force", "--keep-archive"]

        let command = try XCTUnwrap(Xcodes.parseAsRoot(arguments) as? Xcodes.Tools.Install)

        XCTAssertEqual(command.name, ["Icon", "Composer"])
        XCTAssertTrue(command.force)
        XCTAssertTrue(command.keepArchive)
        XCTAssertThrowsError(try Xcodes.parseAsRoot(["tools", "install"]))
    }

    func test_latestFlagParses() throws {
        let download = try XCTUnwrap(Xcodes.parseAsRoot(["tools", "download", "icon", "composer", "--latest"]) as? Xcodes.Tools.Download)
        let install = try XCTUnwrap(Xcodes.parseAsRoot(["tools", "install", "icon", "composer", "--latest"]) as? Xcodes.Tools.Install)

        XCTAssertEqual(download.name, ["icon", "composer"])
        XCTAssertTrue(download.latest)
        XCTAssertEqual(install.name, ["icon", "composer"])
        XCTAssertTrue(install.latest)
        XCTAssertFalse(try XCTUnwrap(Xcodes.parseAsRoot(["tools", "download", "x"]) as? Xcodes.Tools.Download).latest)
        XCTAssertFalse(try XCTUnwrap(Xcodes.parseAsRoot(["tools", "install", "x"]) as? Xcodes.Tools.Install).latest)
    }

    func test_chooseItemPrintsTheLatestName() throws {
        let previous = Current
        defer { Current = previous }
        let log = Log()
        Current.logging.log = { log.append($0) }
        let json = #"""
            {"resultCode": 0, "downloads": [
                {"name": "Icon Composer 27", "files": [{"remotePath": "/a/b.dmg"}]},
                {"name": "Icon Composer 27.3", "files": [{"remotePath": "/a/c.dmg"}]}
            ]}
            """#
        let catalog = try ToolCatalog(data: Data(json.utf8))

        let latest = try Xcodes.Tools.chooseItem(from: catalog, words: ["icon", "composer"], latest: true)
        XCTAssertEqual(latest.name, "Icon Composer 27.3")
        XCTAssertEqual(log.take(), ["Latest release: Icon Composer 27.3"])

        XCTAssertEqual(try Xcodes.Tools.chooseItem(from: catalog, words: ["Icon", "Composer", "27"], latest: false).name, "Icon Composer 27")
        XCTAssertThrowsError(try Xcodes.Tools.chooseItem(from: catalog, words: ["icon", "composer"], latest: false))
        XCTAssertEqual(log.take(), [])
    }

    func test_archiveIsDeletedOnlyAfterSuccessfulInstall() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let archive = try XCTUnwrap(Path(url: url))/"Tool.dmg"
        let previous = Current
        defer { Current = previous }
        Current.files = Files()
        Current.files.trashItem = { $0 }
        let log = Log()
        Current.logging.log = { log.append($0) }
        let download: @Sendable () throws -> Void = { try Data("dmg".utf8).write(to: archive.url) }
        let placed = ToolInstaller.InstallResult.placed(Path.root/"Applications/Tool.app")

        try await Xcodes.Tools.Install.finish(archive: archive, keepArchive: false) {
            try download()
            return placed
        }
        XCTAssertFalse(archive.exists)
        XCTAssertTrue(archive.parent.exists)
        XCTAssertEqual(log.take(), ["Installed /Applications/Tool.app"])

        try await Xcodes.Tools.Install.finish(archive: archive, keepArchive: true) {
            try download()
            return .package("Kit.pkg")
        }
        XCTAssertTrue(archive.exists)
        XCTAssertEqual(log.take(), ["Installed Kit.pkg", "Archive kept at \(archive.string)"])

        await assertFails { try await Xcodes.Tools.Install.finish(archive: archive, keepArchive: false) { throw ToolError.noMatch("x") } }
        XCTAssertTrue(archive.exists)
        XCTAssertEqual(log.take(), ["Archive kept at \(archive.string)"])

        try archive.delete()
        await assertFails { try await Xcodes.Tools.Install.finish(archive: archive, keepArchive: true) { throw ToolError.noMatch("x") } }
        XCTAssertEqual(log.take(), [])

        Current.files.removeItem = { _ in throw CocoaError(.fileWriteNoPermission) }
        try await Xcodes.Tools.Install.finish(archive: archive, keepArchive: false) {
            try download()
            return placed
        }
        XCTAssertEqual(log.take(), ["Installed /Applications/Tool.app", "Archive kept at \(archive.string)"])
    }

    func test_tableAlignsColumnsAndBlanksUnknowns() throws {
        let json = #"""
            {"resultCode": 0, "downloads": [
                {"name": "Icon Composer 1.2", "dateModified": "11/09/23 13:01", "files": [
                    {"remotePath": "/a/b.dmg", "fileSize": 33000000},
                    {"remotePath": "/a/notes.pdf", "fileSize": 100000},
                    {"remotePath": "/a/c.DMG", "fileSize": 0}
                ]},
                {"name": "Old Kit", "files": [{"remotePath": "/a/b.pkg", "fileSize": 5}, {"remotePath": "/a/c.pkg"}]}
            ]}
            """#

        let lines = Xcodes.Tools.List.table(try ToolCatalog(data: Data(json.utf8)).items)

        // The decimal separator follows the locale.
        let size = ByteCountFormatter.string(fromByteCount: 33_100_000, countStyle: .file)
        XCTAssertEqual(lines, [
            "Icon Composer 1.2   2023-11-09   \(size)   dmg, pdf",
            "Old Kit" + String(repeating: " ", count: 29 + size.count) + "pkg",
        ])
    }

    private func assertFails(_ body: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            try await body()
            XCTFail("Expected an error", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ToolError, .noMatch("x"), file: file, line: line)
        }
    }
}

private final class Log: Sendable {
    private let lines = OSAllocatedUnfairLock<[String]>(initialState: [])

    func append(_ line: String) {
        lines.withLock { $0.append(line) }
    }

    func take() -> [String] {
        lines.withLock { lines in
            defer { lines = [] }
            return lines
        }
    }
}
