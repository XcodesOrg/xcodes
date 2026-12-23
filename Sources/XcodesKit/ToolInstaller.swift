import Foundation
@preconcurrency import Path

enum ToolImageContents: Equatable {
    case package(URL), app(URL), folder([URL])

    init(entries: [URL], isSymbolicLink: (URL) -> Bool) throws {
        let visible = entries
            .filter { !$0.lastPathComponent.hasPrefix(".") && !isSymbolicLink($0) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let packages = visible.filter { ["pkg", "mpkg"].contains($0.pathExtension.lowercased()) }
        let apps = visible.filter { $0.pathExtension.lowercased() == "app" }

        if packages.count > 1 {
            throw ToolError.severalPackages(packages.map(\.lastPathComponent))
        } else if let package = packages.first {
            self = .package(package)
        } else if apps.count == 1 {
            self = .app(apps[0])
        } else if visible.isEmpty {
            // The caller knows the image's name and fills it in.
            throw ToolError.emptyImage("")
        } else {
            self = .folder(visible)
        }
    }
}

public struct ToolInstaller: Sendable {
    public enum InstallResult: Equatable, Sendable {
        case placed(Path), package(String)
    }

    public init() {}

    public func install(archive: URL, itemName: String, to directory: Path, force: Bool) async throws -> InstallResult {
        guard archive.pathExtension.lowercased() != "pkg" else { throw ToolError.notInstallable(itemName) }

        let mountPoint = try await mount(archive)
        let result: Result<InstallResult, Error>
        do {
            result = .success(try await install(from: mountPoint, archive: archive, itemName: itemName, to: directory, force: force))
        } catch {
            result = .failure(error)
        }
        await unmount(mountPoint)
        return try result.get()
    }

    private func mount(_ archive: URL) async throws -> URL {
        guard
            let output = try? await Current.shell.mountToolImage(archive),
            let plist = try? PropertyListSerialization.propertyList(from: Data(output.out.utf8), format: nil) as? [String: Any],
            let entities = plist["system-entities"] as? [[String: Any]],
            let mountPoint = entities.lazy.compactMap({ $0["mount-point"] as? String }).first
        else { throw ToolError.cannotMount(archive.path) }
        return URL(fileURLWithPath: mountPoint)
    }

    private func unmount(_ mountPoint: URL) async {
        do {
            _ = try await Current.shell.unmountDmg(mountPoint)
        } catch {
            Current.logging.log("Warning: could not unmount \(mountPoint.path): \(error.localizedDescription)")
        }
    }

    private func install(from mountPoint: URL, archive: URL, itemName: String, to directory: Path, force: Bool) async throws -> InstallResult {
        let contents: ToolImageContents
        do {
            contents = try ToolImageContents(entries: Current.files.contentsOfDirectory(mountPoint), isSymbolicLink: isSymbolicLink)
        } catch ToolError.emptyImage {
            throw ToolError.emptyImage(archive.lastPathComponent)
        }

        switch contents {
        case .package:
            throw ToolError.notInstallable(itemName)
        case let .app(app):
            let appName = app.lastPathComponent.lowercased()
            if appName == "xcode.app" || appName.hasPrefix("xcode-") || appName.hasPrefix("xcode_") {
                throw ToolError.useInstallCommand(app.lastPathComponent)
            }
            try await verifyApps(in: [app])
            let destination = directory/app.lastPathComponent
            try await place(at: destination, force: force) { temporary in
                _ = try await Current.shell.copyBundle(app, temporary.url)
            }
            return .placed(destination)
        case let .folder(entries):
            let name = itemName.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            // The name comes from Apple's catalog, and "." or ".." would point outside the destination.
            guard !name.isEmpty, !name.hasPrefix(".") else { throw ToolError.notInstallable(itemName) }
            try await verifyApps(in: entries)
            let destination = directory/name
            try await place(at: destination, force: force) { temporary in
                try Current.files.createDirectory(at: temporary.url, withIntermediateDirectories: true)
                for entry in entries {
                    _ = try await Current.shell.copyBundle(entry, (temporary/entry.lastPathComponent).url)
                }
            }
            return .placed(destination)
        }
    }

    // Hidden items are searched too, because copying a folder brings them along.
    private func verifyApps(in urls: [URL]) async throws {
        for url in urls where !isSymbolicLink(url) {
            if url.pathExtension.lowercased() == "app" {
                do {
                    _ = try await Current.shell.verifyAppleCode(url)
                } catch {
                    throw ToolError.notSignedByApple(url.lastPathComponent)
                }
            } else if try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                try await verifyApps(in: Current.files.contentsOfDirectory(url))
            }
        }
    }

    private func isSymbolicLink(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == true
    }

    private func place(at destination: Path, force: Bool, copy: (Path) async throws -> Void) async throws {
        let exists = Current.files.fileExistsAtPath(destination.string)
        if exists, !force {
            throw ToolError.destinationExists(destination.string)
        }

        try Current.files.createDirectory(at: destination.parent.url, withIntermediateDirectories: true)
        let temporary = destination.parent/".\(destination.basename()).xcodes-\(UUID().uuidString)"
        var trashed: URL?
        do {
            try await copy(temporary)
            if exists {
                trashed = try Current.files.trashItem(at: destination.url)
            }
            try Current.files.moveItem(at: temporary.url, to: destination.url)
        } catch {
            if let trashed {
                restore(trashed, to: destination)
            }
            try? Current.files.removeItem(at: temporary.url)
            throw error
        }
    }

    private func restore(_ trashed: URL, to destination: Path) {
        do {
            try Current.files.moveItem(at: trashed, to: destination.url)
        } catch {
            Current.logging.log("Warning: could not put \(destination.string) back. It is in the Trash at \(trashed.path): \(error.localizedDescription)")
        }
    }
}
