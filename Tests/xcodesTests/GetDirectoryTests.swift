import XCTest
import Path
@testable import xcodes

final class GetDirectoryTests: XCTestCase {
    private var root: Path!
    private var fallback: Path!
    private var previousDirectory: String!
    private var previousVariable: String?

    override func setUpWithError() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        root = try XCTUnwrap(Path(url: url))
        fallback = try (root/"fallback").mkdir()
        try (root/"x").mkdir()
        try (root/"current").mkdir()
        try (root/"current/sub").mkdir()

        previousVariable = ProcessInfo.processInfo.environment["XCODES_DIRECTORY"]
        unsetenv("XCODES_DIRECTORY")
        previousDirectory = FileManager.default.currentDirectoryPath
        XCTAssertTrue(FileManager.default.changeCurrentDirectoryPath((root/"current").string))
    }

    override func tearDownWithError() throws {
        XCTAssertTrue(FileManager.default.changeCurrentDirectoryPath(previousDirectory))
        if let previousVariable {
            setenv("XCODES_DIRECTORY", previousVariable, 1)
        } else {
            unsetenv("XCODES_DIRECTORY")
        }
        try FileManager.default.removeItem(at: root.url)
    }

    func test_optionResolvesAgainstTheCurrentDirectory() {
        XCTAssertEqual(directory("."), root/"current")
        XCTAssertEqual(directory("sub"), root/"current/sub")
        XCTAssertEqual(directory("../x"), root/"x")
    }

    func test_absoluteAndHomeOptionsAreUnchanged() {
        XCTAssertEqual(directory("~"), Path(Path.home))
        XCTAssertEqual(directory((root/"x").string), root/"x")
    }

    func test_optionWinsOverTheVariable() {
        setenv("XCODES_DIRECTORY", (root/"x").string, 1)

        XCTAssertEqual(directory("sub"), root/"current/sub")
    }

    func test_variableResolvesAgainstTheCurrentDirectory() {
        setenv("XCODES_DIRECTORY", "sub", 1)

        XCTAssertEqual(directory(nil), root/"current/sub")
        XCTAssertEqual(directory(""), root/"current/sub")
    }

    func test_emptyValuesAreNotSet() {
        XCTAssertEqual(directory(""), fallback)

        setenv("XCODES_DIRECTORY", "", 1)
        XCTAssertEqual(directory(nil), fallback)
        XCTAssertEqual(directory(""), fallback)
    }

    private func directory(_ option: String?) -> Path {
        getDirectory(possibleDirectory: option, default: fallback)
    }
}
