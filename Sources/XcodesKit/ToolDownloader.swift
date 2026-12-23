import Foundation
@preconcurrency import Path
import XcodesKit

public struct ToolDownloader: Sendable {
    public enum ExistingFilePolicy: Sendable { case stop, replace }
    public typealias Fetch = @Sendable (URL, Path, @escaping @Sendable (Progress) -> Void) async throws -> URL

    private enum Action { case fetch, reuse, replace }

    private static let installableExtensions = ["dmg", "pkg"]

    private let usesAria2: Bool
    private let fetch: Fetch

    public init(downloader: Downloader) {
        self.init(usesAria2: downloader.aria2Path != nil) { url, destination, progressChanged in
            try await downloader.download(url: url, to: destination, progressChanged: progressChanged)
        }
    }

    init(usesAria2: Bool, fetch: @escaping Fetch) {
        self.usesAria2 = usesAria2
        self.fetch = fetch
    }

    public static func filesToDownload(from item: ToolDownload, named: String?) throws -> [ToolDownload.File] {
        guard let named else { return item.files }
        guard let file = item.files.first(where: { $0.filename.caseInsensitiveCompare(named) == .orderedSame }) else {
            throw ToolError.noSuchFile(named, available: item.files.map(\.filename))
        }
        return [file]
    }

    public static func fileToInstall(from item: ToolDownload, named: String?) throws -> ToolDownload.File {
        let installable = try filesToDownload(from: item, named: named)
            .filter { installableExtensions.contains($0.fileExtension) }
        guard let file = installable.first else { throw ToolError.notInstallable(item.name) }
        guard installable.count == 1 else { throw ToolError.chooseFile(installable.map(\.filename)) }
        return file
    }

    // Keeps Apple's folders, so equally named files from different items do not collide.
    public static func cacheDirectory(for file: ToolDownload.File) -> Path {
        Path.xcodesCaches/"tools"/(file.remotePath as NSString).deletingLastPathComponent
    }

    // Under sudo, folders left to root would make every later install without sudo fail.
    public static func prepareCacheDirectory(for file: ToolDownload.File) throws -> Path {
        let directory = cacheDirectory(for: file)
        try Current.files.createDirectory(at: directory.url, withIntermediateDirectories: true)
        var folder = Path.xcodesCaches
        Current.files.setCurrentUserAsOwner(folder)
        for component in directory.relative(to: folder).split(separator: "/") {
            folder = folder/component
            Current.files.setCurrentUserAsOwner(folder)
        }
        return directory
    }

    public func download(_ files: [ToolDownload.File], to directory: Path, policy: ExistingFilePolicy) async throws -> [Path] {
        // APFS usually ignores case, so names differing only in case are one file on disk.
        var remotePaths: [String: String] = [:]
        for file in files {
            if let other = remotePaths.updateValue(file.remotePath, forKey: file.filename.lowercased()), other != file.remotePath {
                throw ToolError.sameFilename(file.filename)
            }
        }

        try Current.files.createDirectory(at: directory.url, withIntermediateDirectories: true)

        // Every file is checked before any is fetched, so a conflict costs no downloading.
        let plan = try files.map { file in
            let destination = directory/file.filename
            let action = action(for: file, at: destination)
            if action == .replace, policy == .stop {
                throw ToolError.fileExists(destination.string)
            }
            return (file: file, destination: destination, action: action)
        }

        var paths: [Path] = []
        for (file, destination, action) in plan {
            guard action != .reuse else {
                Current.files.setCurrentUserAsOwner(destination)
                paths.append(destination)
                continue
            }
            if action == .replace {
                // Neither downloader can overwrite: aria2 saves under another name and URLSession fails at the end.
                try Current.files.removeItem(at: destination.url)
                let control = controlFile(for: destination)
                if Current.files.fileExistsAtPath(control.string) {
                    try Current.files.removeItem(at: control.url)
                }
            }
            paths.append(try await fetchFile(file, to: destination))
        }
        return paths
    }

    private func action(for file: ToolDownload.File, at destination: Path) -> Action {
        guard Current.files.fileExistsAtPath(destination.string) else { return .fetch }
        // Checked before the size because aria2 can give a partial file its full size up front.
        if Current.files.fileExistsAtPath(controlFile(for: destination).string) {
            return usesAria2 ? .fetch : .replace
        }
        let attributes = try? Current.files.attributesOfItem(atPath: destination.string)
        guard let size = file.size, (attributes?[.size] as? NSNumber)?.int64Value == size else { return .replace }
        return .reuse
    }

    private func controlFile(for destination: Path) -> Path {
        destination.parent/(destination.basename() + ".aria2")
    }

    private func fetchFile(_ file: ToolDownload.File, to destination: Path) async throws -> Path {
        if Current.shell.isatty() {
            // Stays blank: the progress line overwrites a second blank line, which Downloader prints.
            Current.logging.log("")
        } else {
            Current.logging.log("Downloading \(file.filename)")
        }

        let observation = ProgressObservation()
        defer { observation.invalidate() }
        let url: URL
        do {
            url = try await fetch(file.url, destination) { progress in
                observation.observe(progress) { progress in
                    guard Current.shell.isatty() else { return }
                    let percent = NumberFormatter.localizedString(from: NSNumber(value: progress.fractionCompleted), number: .percent)
                    Current.logging.log("\u{1B}[1A\u{1B}[KDownloading \(file.filename): \(percent)")
                }
            }
        } catch XcodeInstaller.Error.unauthorized {
            // Apple's error page was saved under the file's name, unless a control file marks it as a real partial.
            if !Current.files.fileExistsAtPath(controlFile(for: destination).string) {
                try? Current.files.removeItem(at: destination.url)
            }
            throw XcodeInstaller.Error.unauthorized
        }

        let path = Path(url: url) ?? destination
        Current.files.setCurrentUserAsOwner(path)
        let attributes = try? Current.files.attributesOfItem(atPath: path.string)
        let actualSize = (attributes?[.size] as? NSNumber)?.int64Value
        if let expected = file.size, actualSize != expected {
            Current.logging.log("Warning: \(file.filename) is \(actualSize ?? 0) bytes, but Apple lists \(expected) bytes.")
        }
        return path
    }
}
