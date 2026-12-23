import Foundation

/// What a download's name says about the release it holds.
struct ToolRelease: Equatable {
    let product: String
    let version: [Int]
    let isPrerelease: Bool

    init(name: String) {
        // Case sensitive: a build number ending in a lowercase letter, such as 18A384a, is a prerelease.
        let letteredBuild = #"(?<![A-Za-z0-9])[0-9]+[A-Z][0-9]+[a-z](?![A-Za-z0-9])"#
        // A number after the word counts it ("beta 3"), unless it is a dotted version.
        let word = #"(?i)(?<![A-Za-z0-9])(beta|release candidate|rc|gm|seed|preview)( ?[0-9]+(?![.A-Za-z0-9]))?(?![A-Za-z])"#

        var rest = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        isPrerelease = [letteredBuild, word].contains { rest.range(of: $0, options: .regularExpression) != nil }

        // Removed before looking for the version, so that "beta 3" is not read as version 3.
        for pattern in [#"(?i) \(?build [0-9].*$"#, letteredBuild, word, #"\( *\)"#] {
            rest = rest.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
        }

        var words = rest.split(separator: " ").map(String.init)
        var version: [Int] = []
        for index in words.indices.reversed() where words[index].range(of: #"^[vV]?[0-9]+(\.[0-9]+)*$"#, options: .regularExpression) != nil {
            let parts = words[index].drop { $0 == "v" || $0 == "V" }.split(separator: ".")
            let numbers = parts.compactMap { Int($0) }
            // A number too big for Int is not a version.
            guard numbers.count == parts.count else { continue }
            version = numbers
            words.remove(at: index)
            break
        }

        product = words.joined(separator: " ")
        self.version = version
    }

    /// Compares number by number, so that 13.4 comes before 13.10 and 27 equals 27.0.
    func isOlder(than other: ToolRelease) -> Bool {
        for index in 0..<max(version.count, other.version.count) {
            let lhs = index < version.count ? version[index] : 0
            let rhs = index < other.version.count ? other.version[index] : 0
            if lhs != rhs { return lhs < rhs }
        }
        return false
    }
}
