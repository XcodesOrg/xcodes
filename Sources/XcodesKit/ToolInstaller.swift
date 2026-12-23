import Foundation
@preconcurrency import Path
import XcodesKit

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
        if archive.pathExtension.lowercased() == "pkg" {
            return try await installPackage(archive)
        }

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
        case let .package(package):
            return try await installPackage(package)
        case let .app(app):
            let appName = app.lastPathComponent.lowercased()
            if appName == "xcode.app" || appName.hasPrefix("xcode-") || appName.hasPrefix("xcode_") {
                throw ToolError.useInstallCommand(app.lastPathComponent)
            }
            try await verifyApps(in: [app])
            let destination = directory/app.lastPathComponent
            try await place(at: destination, force: force) { temporary in
                try await self.copy(app, to: temporary)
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
                    try await self.copy(entry, to: temporary/entry.lastPathComponent)
                }
            }
            return .placed(destination)
        }
    }

    private func installPackage(_ package: URL) async throws -> InstallResult {
        let name = package.lastPathComponent
        // pkgutil also succeeds for third-party signatures, so only its status line tells them apart.
        let signature = try? await Current.shell.checkPackageSignature(package)
        let isApple = signature?.out.split(whereSeparator: \.isNewline)
            .contains { $0.trimmingCharacters(in: .whitespaces) == "Status: signed Apple Software" }
        guard isApple == true else { throw ToolError.notSignedByApple(name) }

        Current.logging.log("Installing \(name)")
        let password = try await Current.shell.authenticateSudoerIfNecessaryAsync {
            Current.logging.log("xcodes requires superuser privileges in order to install \(name).")
            // Ctrl-C would otherwise kill the process with the image still mounted. Ignored, it just fails the prompt.
            let interruptHandler = signal(SIGINT, SIG_IGN)
            defer { signal(SIGINT, interruptHandler) }
            guard let password = Current.shell.readSecureLine(prompt: "macOS User Password: ") else { throw XcodeInstaller.Error.missingSudoerPassword }
            return password + "\n"
        }
        do {
            _ = try await Current.shell.installPackageAsRoot(package, password)
        } catch {
            throw ToolError.packageInstallFailed(name: name, detail: failureDetail(error, hiding: password))
        }
        return .package(name)
    }

    private func copy(_ source: URL, to destination: Path) async throws {
        do {
            _ = try await Current.shell.copyBundle(source, destination.url)
        } catch {
            throw ToolError.copyFailed(name: source.lastPathComponent, detail: failureDetail(error))
        }
    }

    private func failureDetail(_ error: Error, hiding password: String? = nil) -> String {
        var detail = error.localizedDescription
        if let error = error as? ProcessExecutionError {
            let stderr = error.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
            detail = stderr.isEmpty ? error.standardOutput : stderr
        }
        if let secret = password?.trimmingCharacters(in: .newlines) {
            detail = detail.replacingOccurrences(of: secret, with: "")
        }
        return detail.trimmingCharacters(in: .whitespacesAndNewlines)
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
        guard destination.parent.isWritable else { throw ToolError.notWritable(destination.parent.string) }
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
