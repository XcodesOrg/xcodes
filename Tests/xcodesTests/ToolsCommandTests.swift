import XCTest
import XcodesCLIKit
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
}
