import Foundation
import XcodesKit

public struct ToolDownload: Equatable, Sendable {
    public struct File: Equatable, Sendable {
        public let filename: String
        public let remotePath: String
        public let size: Int64?
        public var url: URL {
            var components = URLComponents()
            components.scheme = "https"
            components.host = "download.developer.apple.com"
            components.path = remotePath
            // Cannot fail: decoding only accepts paths that start with a single slash.
            return components.url!
        }
        public var fileExtension: String { (filename as NSString).pathExtension.lowercased() }
    }

    public let name: String
    public let date: Date?
    public let files: [File]
}

public struct ToolCatalog: Sendable {
    public let items: [ToolDownload]
    private let hiddenItems: [ToolDownload]

    public init(data: Data) throws {
        let unexpected = ToolError.catalogUnavailable("Apple returned an unexpected response instead of the downloads list. Try again later.")
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else { throw unexpected }
        // Checked first because error responses carry no downloads.
        if let code = response.resultCode, code != 0 {
            let message = [response.userString, response.resultString].compactMap { $0.map(sanitized) }.first { !$0.isEmpty }
            throw ToolError.catalogUnavailable(message ?? "Apple could not provide the downloads list (error \(code)).")
        }
        guard let downloads = response.downloads else { throw unexpected }

        // Swift's sort is not guaranteed stable, so ties fall back to the name.
        let sorted = downloads.compactMap { $0.value.flatMap(ToolDownload.init) }.sorted {
            let (lhs, rhs) = ($0.date ?? .distantPast, $1.date ?? .distantPast)
            return lhs == rhs ? $0.name < $1.name : lhs > rhs
        }
        items = sorted.filter { !$0.isXcode && !$0.isRuntime }
        hiddenItems = sorted.filter { $0.isXcode || $0.isRuntime }
    }

    public func search(_ query: String) -> [ToolDownload] {
        matches(query, in: items)
    }

    public func item(named name: String) throws -> ToolDownload {
        let wanted = sanitized(name)
        // An empty query matches everything, which must not select an item.
        guard !wanted.isEmpty else { throw ToolError.noMatch(name) }
        let isExact = { (item: ToolDownload) in item.name.caseInsensitiveCompare(wanted) == .orderedSame }

        if let item = items.first(where: isExact) { return item }
        if let hidden = hiddenItems.first(where: isExact) { throw redirect(for: hidden) }

        let partial = search(wanted)
        if partial.count > 1 { throw ToolError.ambiguous(query: name, names: partial.map(\.name)) }
        if let item = partial.first { return item }
        if let hidden = matches(wanted, in: hiddenItems).first { throw redirect(for: hidden) }
        throw ToolError.noMatch(name)
    }

    /// The newest release among the matches, skipping prereleases.
    public func latestItem(matching query: String) throws -> ToolDownload {
        let wanted = sanitized(query)
        guard !wanted.isEmpty else { throw ToolError.noMatch(query) }

        var found = search(wanted).map { (item: $0, release: ToolRelease(name: $0.name)) }
        if found.isEmpty {
            if let hidden = matches(wanted, in: hiddenItems).first { throw redirect(for: hidden) }
            throw ToolError.noMatch(query)
        }

        // Narrowed before dropping prereleases, so a product that only has betas does not give way to another.
        let named = found.filter { $0.release.product.caseInsensitiveCompare(wanted) == .orderedSame }
        if !named.isEmpty { found = named }

        let released = found.filter { !$0.release.isPrerelease }
        guard var newest = released.first else {
            throw ToolError.onlyPrereleases(query: query, names: found.map(\.item.name))
        }

        let products = Dictionary(released.map { ($0.release.product.lowercased(), $0.release.product) }) { first, _ in first }
        guard products.count == 1 else {
            throw ToolError.severalProducts(query: query, products: products.values.sorted())
        }

        // Matches are newest date first, so only a higher version replaces one, and dates break ties.
        for candidate in released where newest.release.isOlder(than: candidate.release) {
            newest = candidate
        }
        return newest.item
    }

    public static func fetch(sessionService: AppleSessionService) async throws -> ToolCatalog {
        try await sessionService.loginIfNeeded()
        let (data, _) = try await Current.network.data(for: URLRequest.developerDownloads)
        return try ToolCatalog(data: data)
    }

    private func matches(_ query: String, in candidates: [ToolDownload]) -> [ToolDownload] {
        let words = query.split(whereSeparator: \.isWhitespace)
        return candidates.filter { item in
            words.allSatisfy { item.name.range(of: $0, options: .caseInsensitive) != nil }
        }
    }

    private func redirect(for item: ToolDownload) -> ToolError {
        item.isRuntime ? .useRuntimesCommand(item.name) : .useInstallCommand(item.name)
    }
}

private extension ToolDownload {
    var isXcode: Bool { name.range(of: "^Xcode [0-9]", options: .regularExpression) != nil }
    var isRuntime: Bool { name.contains("Simulator Runtime") }

    init?(_ entry: Response.Download) {
        let name = sanitized(entry.name)
        let files = mergingRepeats(entry.files.compactMap { $0.value.flatMap(File.init) })
        guard !name.isEmpty, !files.isEmpty else { return nil }

        let parse = { (string: String?) in string.flatMap(DateFormatter.downloadsDateModified.date(from:)) }
        self.init(name: name, date: parse(entry.datePublished) ?? parse(entry.dateModified), files: files)
    }
}

private extension ToolDownload.File {
    init?(_ entry: Response.File) {
        let path = entry.remotePath
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), !path.hasPrefix("//"),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !components.contains(".."),
              let filename = components.last.map(String.init), !filename.isEmpty, filename != "."
        else { return nil }

        self.init(filename: filename, remotePath: path, size: entry.fileSize)
    }
}

// Apple can list one file twice with different sizes. It is one download, and then neither size can be trusted.
private func mergingRepeats(_ files: [ToolDownload.File]) -> [ToolDownload.File] {
    var merged: [ToolDownload.File] = []
    for file in files {
        guard let index = merged.firstIndex(where: { $0.remotePath == file.remotePath }) else {
            merged.append(file)
            continue
        }
        if merged[index].size != file.size {
            merged[index] = ToolDownload.File(filename: file.filename, remotePath: file.remotePath, size: nil)
        }
    }
    return merged
}

// Whitespace is collapsed before control characters are removed, so newlines and tabs still separate words.
private func sanitized(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace)
        .map { word in String(String.UnicodeScalarView(word.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })) }
        .filter { !$0.isEmpty }
        .joined(separator: " ")
}

private struct Response: Decodable {
    let resultCode: Int?
    let resultString: String?
    let userString: String?
    let downloads: [Lossy<Download>]?

    struct Download: Decodable {
        let name: String
        let files: [Lossy<File>]
        let datePublished: String?
        let dateModified: String?
    }

    struct File: Decodable {
        let remotePath: String
        let fileSize: Int64?

        enum CodingKeys: CodingKey {
            case remotePath, fileSize
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            remotePath = try container.decode(String.self, forKey: .remotePath)
            fileSize = try? container.decode(Int64.self, forKey: .fileSize)
        }
    }
}

/// Decodes to nil instead of failing, so one bad element does not lose the whole array.
private struct Lossy<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}
