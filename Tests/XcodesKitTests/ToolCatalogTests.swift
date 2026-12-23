import XCTest
import XcodesKit
@testable import XcodesCLIKit

final class ToolCatalogTests: XCTestCase {
    func test_decodesItem() throws {
        let items = try ToolCatalog(data: catalog(item("Icon Composer 1.2", path: "/Developer_Tools/Icon_Composer_1.2/Icon_Composer_1.2.dmg", size: 33_100_000))).items

        XCTAssertEqual(items.map(\.name), ["Icon Composer 1.2"])
        let file = try XCTUnwrap(items.first?.files.first)
        XCTAssertEqual(file.filename, "Icon_Composer_1.2.dmg")
        XCTAssertEqual(file.fileExtension, "dmg")
        XCTAssertEqual(file.size, 33_100_000)
        XCTAssertEqual(file.url.absoluteString, "https://download.developer.apple.com/Developer_Tools/Icon_Composer_1.2/Icon_Composer_1.2.dmg")
    }

    func test_dateFallsBackToModified() throws {
        let files = #""files": [{"remotePath": "/a/b.dmg"}]"#
        let items = try ToolCatalog(data: catalog("""
            {"name": "published", "datePublished": "11/09/23 13:01", "dateModified": "01/02/24 08:00", \(files)},
            {"name": "missing", "dateModified": "01/02/22 08:00", \(files)},
            {"name": "unparseable", "datePublished": "soon", "dateModified": "01/02/21 08:00", \(files)},
            {"name": "neither", \(files)}
            """)).items
        let dates = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.date) })

        XCTAssertEqual(dates["published"], date("11/09/23 13:01"))
        XCTAssertEqual(dates["missing"], date("01/02/22 08:00"))
        XCTAssertEqual(dates["unparseable"], date("01/02/21 08:00"))
        XCTAssertEqual(dates["neither"], .some(nil))
        XCTAssertEqual(items.map(\.name), ["published", "missing", "unparseable", "neither"])
    }

    func test_badItemDoesNotLoseOthers() throws {
        let items = try ToolCatalog(data: catalog("""
            {"files": [{"remotePath": "/a/b.dmg"}]},
            {"name": "empty", "files": []},
            {"name": "wrong type", "files": "oops"},
            \(item("good"))
            """)).items

        XCTAssertEqual(items.map(\.name), ["good"])
    }

    func test_unsafeRemotePathsAreDropped() throws {
        let paths = ["/a/../b.dmg", "https://evil.example/b.dmg", "//evil.example/b.dmg", "", #"/a/b\u001b.dmg"#, "/a/", "/"]
        let files = (paths + ["/a/good file.dmg"]).map { #"{"remotePath": "\#($0)"}"# }.joined(separator: ",")
        let items = try ToolCatalog(data: catalog(#"{"name": "mixed", "files": [\#(files)]}"#)).items

        XCTAssertEqual(items.first?.files.map(\.remotePath), ["/a/good file.dmg"])
        XCTAssertEqual(items.first?.files.first?.url.absoluteString, "https://download.developer.apple.com/a/good%20file.dmg")
    }

    func test_mergesRepeatedFiles() throws {
        let files = [
            #"{"remotePath": "/a/same.dmg", "fileSize": 5}"#,
            #"{"remotePath": "/a/differs.dmg", "fileSize": 3512798}"#,
            #"{"remotePath": "/a/partly.dmg", "fileSize": 5}"#,
            #"{"remotePath": "/a/same.dmg", "fileSize": 5}"#,
            #"{"remotePath": "/a/differs.dmg", "fileSize": 4673758}"#,
            #"{"remotePath": "/a/differs.dmg", "fileSize": 4673758}"#,
            #"{"remotePath": "/a/partly.dmg"}"#,
            #"{"remotePath": "/b/same.dmg", "fileSize": 7}"#,
        ].joined(separator: ",")
        let item = try XCTUnwrap(ToolCatalog(data: catalog(#"{"name": "repeated", "files": [\#(files)]}"#)).items.first)

        XCTAssertEqual(item.files.map(\.remotePath), ["/a/same.dmg", "/a/differs.dmg", "/a/partly.dmg", "/b/same.dmg"])
        XCTAssertEqual(item.files.map(\.size), [5, nil, nil, 7])
    }

    func test_controlCharactersAreStripped() throws {
        let items = try ToolCatalog(data: catalog(item(#"Icon\u001b[31m Composer"#))).items

        XCTAssertEqual(items.map(\.name), ["Icon[31m Composer"])
    }

    func test_whitespaceIsNormalized() throws {
        XCTAssertEqual(try ToolCatalog(data: catalog(item(" Icon  Composer 1.2 "))).items.map(\.name), ["Icon Composer 1.2"])

        let items = try ToolCatalog(data: catalog(item(#" Icon \n Composer\t1.2 "#))).items

        XCTAssertEqual(items.map(\.name), ["Icon Composer 1.2"])
    }

    func test_hidesXcodeAndRuntimes() throws {
        let catalog = try ToolCatalog(data: catalog([
            item("Xcode 27.3"),
            item("iOS 17 Simulator Runtime"),
            item("Command Line Tools for Xcode 27.3"),
        ].joined(separator: ",")))

        XCTAssertEqual(catalog.items.map(\.name), ["Command Line Tools for Xcode 27.3"])
        XCTAssertEqual(catalog.search("27.3").map(\.name), ["Command Line Tools for Xcode 27.3"])
        XCTAssertEqual(catalog.search("runtime"), [])
    }

    func test_errorCodeUsesUserString() {
        assertThrows(
            try ToolCatalog(data: Data(#"{"resultCode": 1100, "userString": "Your session has expired. Please log in.", "resultString": "other"}"#.utf8)),
            .catalogUnavailable("Your session has expired. Please log in.")
        )
        assertThrows(
            try ToolCatalog(data: Data(#"{"resultCode": 1100, "resultString": "Session\u001b expired"}"#.utf8)),
            .catalogUnavailable("Session expired")
        )
        assertThrows(
            try ToolCatalog(data: Data(#"{"resultCode": 1100, "userString": " ", "resultString": "Expired"}"#.utf8)),
            .catalogUnavailable("Expired")
        )
        XCTAssertThrowsError(try ToolCatalog(data: catalog("", resultCode: 1100))) { error in
            XCTAssertTrue(error.localizedDescription.contains("1100"), error.localizedDescription)
        }
    }

    func test_nonJSONIsReadableError() {
        let expected = ToolError.catalogUnavailable("Apple returned an unexpected response instead of the downloads list. Try again later.")
        assertThrows(try ToolCatalog(data: Data("<html>".utf8)), expected)
        assertThrows(try ToolCatalog(data: Data(#"{"resultCode": 0}"#.utf8)), expected)
    }

    func test_searchMatchesAllWords() throws {
        let catalog = try ToolCatalog(data: catalog([
            item("Additional Tools for Xcode 27.3"),
            item("Additional Tools for Xcode 26"),
        ].joined(separator: ",")))

        XCTAssertEqual(catalog.search("27.3  TOOLS").map(\.name), ["Additional Tools for Xcode 27.3"])
        XCTAssertEqual(catalog.search("tools 27.3").map(\.name), ["Additional Tools for Xcode 27.3"])
        XCTAssertEqual(catalog.search(""), catalog.items)
    }

    func test_exactNameBeatsPartial() throws {
        let catalog = try ToolCatalog(data: catalog([
            item("Additional Tools for Xcode 27.3"),
            item("Additional Tools for Xcode 27"),
        ].joined(separator: ",")))

        XCTAssertEqual(try catalog.item(named: " additional  tools for xcode 27 ").name, "Additional Tools for Xcode 27")
    }

    func test_singlePartialMatch() throws {
        let catalog = try ToolCatalog(data: catalog([item("Icon Composer 1.2"), item("Kernel Debug Kit")].joined(separator: ",")))

        XCTAssertEqual(try catalog.item(named: "composer").name, "Icon Composer 1.2")
    }

    func test_ambiguous() throws {
        let catalog = try ToolCatalog(data: catalog([
            item("Additional Tools for Xcode 26", date: "01/02/22 08:00"),
            item("Additional Tools for Xcode 27", date: "01/02/23 08:00"),
        ].joined(separator: ",")))

        assertThrows(
            try catalog.item(named: "additional"),
            .ambiguous(query: "additional", names: ["Additional Tools for Xcode 27", "Additional Tools for Xcode 26"])
        )
        XCTAssertEqual(
            ToolError.ambiguous(query: "additional", names: ["A", "B"]).errorDescription,
            "\"additional\" matches 2 downloads. Use one of these names:\n  A\n  B"
        )
    }

    func test_noMatch() throws {
        let catalog = try ToolCatalog(data: catalog(item("Icon Composer 1.2")))

        assertThrows(try catalog.item(named: "nope"), .noMatch("nope"))
        assertThrows(try catalog.item(named: " "), .noMatch(" "))
    }

    func test_redirects() throws {
        let catalog = try ToolCatalog(data: catalog([
            item("Xcode 27.3"),
            item("Command Line Tools for Xcode 27.3"),
            item("Additional Tools for Xcode 27.3"),
            item("iOS 17 Simulator Runtime"),
        ].joined(separator: ",")))

        assertThrows(try catalog.item(named: "Xcode 27.3"), .useInstallCommand("Xcode 27.3"))
        assertThrows(try catalog.item(named: "iOS 17 Simulator Runtime"), .useRuntimesCommand("iOS 17 Simulator Runtime"))
        assertThrows(try catalog.item(named: "simulator"), .useRuntimesCommand("iOS 17 Simulator Runtime"))
    }

    private func catalog(_ downloads: String, resultCode: Int = 0) -> Data {
        Data(#"{"resultCode": \#(resultCode), "downloads": [\#(downloads)]}"#.utf8)
    }

    private func item(_ name: String, path: String = "/a/b.dmg", size: Int = 1, date: String = "11/09/23 13:01") -> String {
        #"{"name": "\#(name)", "dateModified": "\#(date)", "files": [{"remotePath": "\#(path)", "fileSize": \#(size)}]}"#
    }

    private func date(_ string: String) -> Date? {
        DateFormatter.downloadsDateModified.date(from: string)
    }

    private func assertThrows<T>(_ expression: @autoclosure () throws -> T, _ expected: ToolError, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try expression(), file: file, line: line) { error in
            XCTAssertEqual(error as? ToolError, expected, file: file, line: line)
        }
    }
}
