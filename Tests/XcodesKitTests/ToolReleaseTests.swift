import XCTest
@testable import XcodesCLIKit

final class ToolReleaseTests: XCTestCase {
    func test_splitsProductAndVersion() {
        assertRelease("Icon Composer 27.3", "Icon Composer", [27, 3])
        assertRelease("Command Line Tools (OS X 10.11) for Xcode 7.3.1", "Command Line Tools (OS X 10.11) for Xcode", [7, 3, 1])
        assertRelease("Kernel Debug Kit 14.2 build 23C5041e", "Kernel Debug Kit", [14, 2], prerelease: true)
        assertRelease("Kernel Debug Kit 14.1 build 23B74", "Kernel Debug Kit", [14, 1])
        assertRelease("Bonjour SDK for Windows v3.0", "Bonjour SDK for Windows", [3, 0])
        assertRelease("OS X Font Tools", "OS X Font Tools", [])
        assertRelease(" Icon   Composer  27.3 ", "Icon Composer", [27, 3])
    }

    func test_prereleaseWords() {
        let names = [
            "Icon Composer 1.6 Release Candidate 2",
            "Icon Composer 27.2 beta 3",
            "Icon Composer 27.2 Beta3",
            "Icon Composer 27.2 RC",
            "Additional Tools for Xcode 11 GM Seed",
            "Safari Technology Preview",
            "Kernel Debug Kit 14.2 (23C5041e)",
        ]

        for name in names {
            XCTAssertTrue(ToolRelease(name: name).isPrerelease, name)
        }
        for name in ["Alphabet Tools", "Seedling 2", "Arc Kit 1.0", "Kit build 23B5041E"] {
            XCTAssertFalse(ToolRelease(name: name).isPrerelease, name)
        }
    }

    func test_prereleaseMarkersAreNotPartOfTheProductOrVersion() {
        assertRelease("Icon Composer 1.6 Release Candidate 2", "Icon Composer", [1, 6], prerelease: true)
        assertRelease("Icon Composer 27.2 beta 3", "Icon Composer", [27, 2], prerelease: true)
        assertRelease("Additional Tools for Xcode 11 GM Seed 2", "Additional Tools for Xcode", [11], prerelease: true)
        assertRelease("Server beta 5.2", "Server", [5, 2], prerelease: true)
    }

    func test_letteredBuildsArePrereleases() {
        assertRelease("Kernel Debug Kit 10.14 build 18A384a", "Kernel Debug Kit", [10, 14], prerelease: true)
        assertRelease("Kernel Debug Kit 10.11.6 15G7a", "Kernel Debug Kit", [10, 11, 6], prerelease: true)
        assertRelease("Kernel Debug Kit 10.12.1 build 16B2327e", "Kernel Debug Kit", [10, 12, 1], prerelease: true)
        assertRelease("Kernel Debug Kit 12.5 build 21G72", "Kernel Debug Kit", [12, 5])
        assertRelease("Kernel Debug Kit 14.1.1 build 23B2082", "Kernel Debug Kit", [14, 1, 1])
    }

    func test_hugeNumberIsNotAVersion() {
        assertRelease("Kit 99999999999999999999", "Kit 99999999999999999999", [])
    }

    private func assertRelease(_ name: String, _ product: String, _ version: [Int], prerelease: Bool = false, file: StaticString = #filePath, line: UInt = #line) {
        let release = ToolRelease(name: name)
        XCTAssertEqual(release.product, product, name, file: file, line: line)
        XCTAssertEqual(release.version, version, name, file: file, line: line)
        XCTAssertEqual(release.isPrerelease, prerelease, name, file: file, line: line)
    }
}
