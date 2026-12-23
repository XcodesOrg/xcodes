import Foundation
@preconcurrency import ArgumentParser
import Version
import XcodesCLIKit
import XcodesKit
import LegibleError
import Path
@preconcurrency import Rainbow

func configureRainbow(enabled: Bool) {
    Rainbow.enabled = Rainbow.enabled && enabled
}

private func resolvedDirectory(_ value: String) -> Path? {
    guard let first = value.first, first != "/", first != "~" else { return Path(value) }
    return Path("\(FileManager.default.currentDirectoryPath)/\(value)")
}

func getDirectory(possibleDirectory: String?, default: Path = Path.root.join("Applications")) -> Path {
    let directory = possibleDirectory.flatMap(resolvedDirectory) ??
        ProcessInfo.processInfo.environment["XCODES_DIRECTORY"].flatMap(resolvedDirectory) ??
        `default`
    guard directory.isDirectory else {
        Current.logging.log("Directory argument must be a directory, but was provided \(directory.string).".red)
        exit(1)
    }
    return directory
}

struct GlobalDirectoryOption: ParsableArguments {
    @Option(help: "The directory where your Xcodes are installed. Defaults to /Applications.",
            completion: .directory)
    var directory: String?
}

struct GlobalDataSourceOption: ParsableArguments {
    @Option(
        help: ArgumentParser.ArgumentHelp(
            "The data source for available Xcode versions.",
            discussion: """
                The Apple data source ("apple") scrapes the Apple Developer website. It will always show the latest releases that are available, but is more fragile.

                Xcode Releases ("xcodeReleases") is an unofficial list of Xcode releases. It's provided as well-formed data, contains extra information that is not readily available from Apple, and is less likely to break if Apple redesigns their developer website.
                """
        )
    )
    var dataSource: DataSource = .xcodeReleases
}

struct GlobalColorOption: ParsableArguments {
    @Flag(
        inversion: .prefixedNo,
        help: ArgumentHelp(
            "Determines whether output should be colored.",
            discussion: """
                xcodes will also disable colored output if its not running in an interactive terminal, if the NO_COLOR environment variable is set, or if the TERM environment variable is set to "dumb".
                """
        )
    )
    var color: Bool = true
}

struct ToolsSessionOptions: ParsableArguments {
    @Flag(help: "Use fastlane spaceship session.")
    var useFastlaneAuth: Bool = false

    @Option(help: "The fastlane spaceship user.",
            completion: .shellCommand("ls \(FastlaneSessionManager.Constants.fastlaneSpaceshipDir)"))
    var fastlaneUser: String = FastlaneSessionManager.Constants.fastlaneSessionEnvVarName
}

extension ArchitectureFilter: @retroactive ExpressibleByArgument {
    public init?(argument: String) {
        self.init(argument)
    }
}

@main
struct Xcodes: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Manage the Xcodes installed on your Mac",
        shouldDisplay: true,
        subcommands: [Download.self, Install.self, Installed.self, List.self, Runtimes.self, Select.self, Uninstall.self, Update.self, Version.self, Signout.self, Tools.self]
    )

    private struct Services {
        let sessionService: AppleSessionService
        let xcodeList: XcodeList
        let runtimeInstaller: RuntimeInstaller
        let xcodeInstaller: XcodeInstaller
        let fastlaneSessionManager: FastlaneSessionManager
    }

    private static func makeServices() -> Services {
        var xcodesConfiguration = Configuration()
        try? xcodesConfiguration.load()
        let sessionService = AppleSessionService(configuration: xcodesConfiguration)
        let xcodeList = XcodeList()
        let runtimeList = RuntimeList()
        return Services(
            sessionService: sessionService,
            xcodeList: xcodeList,
            runtimeInstaller: RuntimeInstaller(runtimeList: runtimeList, sessionService: sessionService),
            xcodeInstaller: XcodeInstaller(xcodeList: xcodeList, sessionService: sessionService),
            fastlaneSessionManager: FastlaneSessionManager()
        )
    }

    private static func availableXcodeCompletions() -> [String] {
        XcodeList().availableXcodes
            .sorted { $0.version < $1.version }
            .map { $0.version.appleDescription }
    }

    static func main() async {
        migrateApplicationSupportFiles()
        do {
            var command = try parseAsRoot()
            if var asyncCommand = command as? AsyncParsableCommand {
                try await asyncCommand.run()
            } else {
                try command.run()
            }
        } catch {
            exit(withError: error)
        }
    }

    struct Download: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Download a specific version of Xcode",
            discussion: """
                        By default, xcodes will use a URLSession to download the specified version. If aria2 (https://aria2.github.io, available in Homebrew) is installed, either somewhere in PATH or at the path specified by the --aria2 flag, then it will be used instead. aria2 will use up to 16 connections to download Xcode 3-5x faster. If you have aria2 installed and would prefer to not use it, you can use the --no-aria2 flag.

                        EXAMPLES:
                          xcodes download 10.2.1
                          xcodes download 11 Beta 7
                          xcodes download 11.2 GM seed
                          xcodes download 9.0 --directory ~/Archive
                          xcodes download --latest-prerelease
                        """
        )

        @Argument(help: "The version to download",
                  completion: .custom { _ in Xcodes.availableXcodeCompletions() })
        var version: [String] = []

        @Flag(help: "Update and then download the latest release version available.")
        var latest: Bool = false

        @Flag(help: "Update and then download the latest prerelease version available, including GM seeds and GMs.")
        var latestPrerelease = false

        @Option(help: "The path to an aria2 executable. Searches $PATH by default.",
                completion: .file())
        var aria2: String?

        @Flag(help: "Don't use aria2 to download Xcode, even if its available.")
        var noAria2: Bool = false

        @Option(help: "The directory to download Xcode to. Defaults to ~/Downloads.",
                completion: .directory)
        var directory: String?

        @Flag(help: "Use fastlane spaceship session.")
        var useFastlaneAuth: Bool = false

        @Option(help: "The fastlane spaceship user",
                completion: .shellCommand("ls \(FastlaneSessionManager.Constants.fastlaneSpaceshipDir)"))
        var fastlaneUser: String = FastlaneSessionManager.Constants.fastlaneSessionEnvVarName

        @OptionGroup
        var globalDataSource: GlobalDataSourceOption

        @OptionGroup
        var globalColor: GlobalColorOption

        func run() async throws {
            configureRainbow(enabled: globalColor.color)
            let services = Xcodes.makeServices()

            let versionString = version.joined(separator: " ")

            let installation: XcodeInstaller.InstallationType
            // A local archive is already downloaded.
            if latest {
                installation = .latest
            } else if latestPrerelease {
                installation = .latestPrerelease
            } else {
                installation = .version(versionString)
            }
            
            let downloader = noAria2 ? Downloader.urlSession : Downloader(aria2Path: aria2)

            let destination = getDirectory(possibleDirectory: directory, default: .environmentDownloads)

            if useFastlaneAuth {
                services.fastlaneSessionManager.setupFastlaneAuth(fastlaneUser: fastlaneUser)
            }

            do {
                try await services.xcodeInstaller.download(installation, dataSource: globalDataSource.dataSource, downloader: downloader, destinationDirectory: destination)
            } catch {
                Install.processDownloadOrInstall(error: error)
            }
        }
    }

    struct Install: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Download and install a specific version of Xcode",
            discussion: """
                        By default, xcodes will use a URLSession to download the specified version. If aria2 (https://aria2.github.io, available in Homebrew) is installed, either somewhere in PATH or at the path specified by the --aria2 flag, then it will be used instead. aria2 will use up to 16 connections to download Xcode 3-5x faster. If you have aria2 installed and would prefer to not use it, you can use the --no-aria2 flag.

                        EXAMPLES:
                          xcodes install 10.2.1
                          xcodes install 11 Beta 7
                          xcodes install 11.2 GM seed
                          xcodes install 9.0 --path ~/Archive/Xcode_9.xip
                          xcodes install --latest-prerelease
                          xcodes install --latest --directory "/Volumes/Bag Of Holding/"
                        """
        )

        @Argument(help: "The version to install",
                  completion: .custom { _ in Xcodes.availableXcodeCompletions() })
        var version: [String] = []

        @Option(name: .customLong("path"),
                help: "Local path to an Xcode .xip or .aea archive",
                completion: .file(extensions: ["xip", "aea"]))
        var pathString: String?

        @Flag(help: "Update and then install the latest release version available.")
        var latest: Bool = false

        @Flag(help: "Update and then install the latest prerelease version available, including GM seeds and GMs.")
        var latestPrerelease = false

        @Option(help: "The path to an aria2 executable. Searches $PATH by default.",
                completion: .file())
        var aria2: String?

        @Flag(help: "Don't use aria2 to download Xcode, even if its available.")
        var noAria2: Bool = false

        @Flag(help: "Select the installed xcode version after installation.")
        var select: Bool = false

        @Flag(help: "Whether to update the list before installing")
        var update: Bool = false

        @ArgumentParser.Flag(name: [.customShort("p"), .customLong("print-path")], help: "Print the path of the selected Xcode")
        var print: Bool = false

        @Flag(help: "Use experimental unxip for .xip archives. May speed up unarchiving by up to 2-3x.")
        var experimentalUnxip: Bool = false

        @Flag(help: "Don't ask for superuser (root) permission. Some optional steps of the installation will be skipped.")
        var noSuperuser: Bool = false

        @Flag(help: "Permanently delete the Xcode archive after installation instead of moving it to the Trash.")
        var emptyTrash: Bool = false

        @Option(help: "The directory to install Xcode into. Defaults to /Applications.",
                completion: .directory)
        var directory: String?

        @Flag(help: "Use fastlane spaceship session.")
        var useFastlaneAuth: Bool = false

        @Option(help: "The fastlane spaceship user.",
                completion: .shellCommand("ls \(FastlaneSessionManager.Constants.fastlaneSpaceshipDir)"))
        var fastlaneUser: String = FastlaneSessionManager.Constants.fastlaneSessionEnvVarName

        @OptionGroup
        var globalDataSource: GlobalDataSourceOption

        @OptionGroup
        var globalColor: GlobalColorOption

        func run() async throws {
            configureRainbow(enabled: globalColor.color)
            let services = Xcodes.makeServices()

            let versionString = version.joined(separator: " ")

            let installation: XcodeInstaller.InstallationType
            if latest {
                installation = .latest
            } else if latestPrerelease {
                installation = .latestPrerelease
            } else if let pathString = pathString, let path = Path(pathString) {
                installation = .path(versionString, path)
            } else {
                installation = .version(versionString)
            }
            
            let downloader = noAria2 ? Downloader.urlSession : Downloader(aria2Path: aria2)

            let destination = getDirectory(possibleDirectory: directory)

            if select, case .version(let version) = installation {
                do {
                    try await selectXcodeAsync(shouldPrint: print, pathOrVersion: version, directory: destination, fallbackToInteractive: false)
                } catch {
                    try await install(installation, using: downloader, to: destination, services: services)
                }
            } else {
                try await install(installation, using: downloader, to: destination, services: services)
            }
        }

        private func install(_ installation: XcodeInstaller.InstallationType,
                             using downloader: Downloader,
                             to destination: Path,
                             services: Xcodes.Services) async throws {
            do {
                if useFastlaneAuth { services.fastlaneSessionManager.setupFastlaneAuth(fastlaneUser: fastlaneUser) }
                // update the list before installing only for version type because the other types already update internally
                if update, case .version = installation {
                    Current.logging.log("Updating...")
                    _ = try await services.xcodeList.updateAvailableXcodes(dataSource: globalDataSource.dataSource)
                }

                let xcode = try await services.xcodeInstaller.install(installation, dataSource: globalDataSource.dataSource, downloader: downloader, destination: destination, experimentalUnxip: experimentalUnxip, emptyTrash: emptyTrash, noSuperuser: noSuperuser)
                if select {
                    try await selectXcodeAsync(shouldPrint: print, pathOrVersion: xcode.path.string, directory: destination, fallbackToInteractive: false)
                }
                Install.exit()
            } catch {
                if select, case let XcodeInstaller.Error.versionAlreadyInstalled(installedXcode) = error {
                    Current.logging.log(error.legibleLocalizedDescription.green)
                    if select {
                        try await selectXcodeAsync(shouldPrint: print, pathOrVersion: installedXcode.path.string, directory: destination, fallbackToInteractive: false)
                    }
                    Install.exit()
                } else {
                    Install.processDownloadOrInstall(error: error)
                }
            }
        }
    }

    struct Installed: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the versions of Xcode that are installed"
        )

        @Argument(help: "The version installed to which to print the path for",
                  completion: .custom { _ in Current.files.installedXcodes(getDirectory(possibleDirectory: nil)).sorted { $0.version < $1.version }.map { $0.version.appleDescription } })
        var version: [String] = []

        @OptionGroup
        var globalDirectory: GlobalDirectoryOption

        @OptionGroup
        var globalColor: GlobalColorOption

        func run() async throws {
            configureRainbow(enabled: globalColor.color)

            let directory = getDirectory(possibleDirectory: globalDirectory.directory)
            let services = Xcodes.makeServices()

            do {
                try await services.xcodeInstaller.printXcodePath(ofVersion: version.joined(separator: " "), searchingIn: directory)
                Installed.exit()
            } catch XcodeInstaller.Error.invalidVersion {
                try await services.xcodeInstaller.printInstalledXcodes(directory: directory)
                Installed.exit()
            } catch {
                Installed.exit(withLegibleError: error)
            }
        }
    }

    struct List: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List all versions of Xcode that are available to install"
        )

        @Option(help: "Only list Xcodes matching the specified architecture: arm64, x86_64, appleSilicon, or universal. Can be used multiple times.")
        var architecture: [ArchitectureFilter] = []

        @OptionGroup
        var globalDirectory: GlobalDirectoryOption

        @OptionGroup
        var globalDataSource: GlobalDataSourceOption

        @OptionGroup
        var globalColor: GlobalColorOption

        func run() async throws {
            configureRainbow(enabled: globalColor.color)

            let directory = getDirectory(possibleDirectory: globalDirectory.directory)
            let services = Xcodes.makeServices()

            do {
                if services.xcodeList.shouldUpdateBeforeListingVersions {
                    try await services.xcodeInstaller.updateAndPrint(dataSource: globalDataSource.dataSource, directory: directory, architectures: architecture)
                }
                else {
                    try await services.xcodeInstaller.printAvailableXcodes(services.xcodeList.availableXcodes, installed: Current.files.installedXcodes(directory), architectures: architecture)
                }
                List.exit()
            } catch {
                List.exit(withLegibleError: error)
            }
        }
    }

    struct Runtimes: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List all simulator runtimes that are available to install",
            subcommands: [Download.self, Install.self]
        )

        @Flag(help: "Include beta runtimes available to install")
        var includeBetas: Bool = false

        @Option(help: "Only list runtimes matching the specified architecture: arm64, x86_64, appleSilicon, or universal. Can be used multiple times.")
        var architecture: [ArchitectureFilter] = []

        @OptionGroup
        var globalColor: GlobalColorOption

        func run() async throws {
            configureRainbow(enabled: globalColor.color)

            let services = Xcodes.makeServices()
            try await services.runtimeInstaller.printAvailableRuntimes(includeBetas: includeBetas, architectures: architecture)
        }

        struct Install: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Download and install a specific simulator runtime"
            )

            @Argument(help: "The runtime to install")
            var version: String

            @Option(help: "The path to an aria2 executable. Searches $PATH by default.",
                    completion: .file())
            var aria2: String?

            @Flag(help: "Don't use aria2 to download the runtime, even if its available.")
            var noAria2: Bool = false

            @Option(help: "The directory to download the runtime archive to. Defaults to ~/Downloads.",
                    completion: .directory)
            var directory: String?

            @Option(help: "Install the runtime matching the specified architecture: arm64, x86_64, appleSilicon, or universal. Can be used multiple times.")
            var architecture: [ArchitectureFilter] = []

            @Flag(help: "Do not delete the runtime archive after the installation is finished.")
            var keepArchive = false

            @OptionGroup
            var globalColor: GlobalColorOption

            func run() async throws {
                configureRainbow(enabled: globalColor.color)

                let downloader = noAria2 ? Downloader.urlSession : Downloader(aria2Path: aria2)

                let destination = getDirectory(possibleDirectory: directory, default: .environmentDownloads)
                let services = Xcodes.makeServices()

                try await services.runtimeInstaller.downloadAndInstallRuntime(identifier: version, to: destination, with: downloader, shouldDelete: !keepArchive, architectures: architecture)
                Current.logging.log("Finished")
            }
        }

        struct Download: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Download a specific simulator runtime"
            )

            @Argument(help: "The runtime to download")
            var version: String

            @Option(help: "The path to an aria2 executable. Searches $PATH by default.",
                    completion: .file())
            var aria2: String?

            @Flag(help: "Don't use aria2 to download the runtime, even if its available.")
            var noAria2: Bool = false

            @Option(help: "The directory to download the runtime archive to. Defaults to ~/Downloads.",
                    completion: .directory)
            var directory: String?

            @Option(help: "Download the runtime matching the specified architecture: arm64, x86_64, appleSilicon, or universal. Can be used multiple times.")
            var architecture: [ArchitectureFilter] = []

            @OptionGroup
            var globalColor: GlobalColorOption

            func run() async throws {
                configureRainbow(enabled: globalColor.color)

                let downloader = noAria2 ? Downloader.urlSession : Downloader(aria2Path: aria2)

                let destination = getDirectory(possibleDirectory: directory, default: .environmentDownloads)
                let services = Xcodes.makeServices()

                try await services.runtimeInstaller.downloadRuntime(identifier: version, to: destination, with: downloader, architectures: architecture)
                Current.logging.log("Finished")
            }
        }

    }

    struct Select: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Change the selected Xcode",
            discussion: """
                        Select a version of Xcode by specifying a version number or an absolute path. Run without arguments to select the version specified in your .xcode-version file. If no version file is found, you will be prompted to interactively select from a list.

                        EXAMPLES:
                          xcodes select
                          xcodes select 11.4.0
                          xcodes select /Applications/Xcode-11.4.0.app
                          xcodes select -p
                        """
        )

        @ArgumentParser.Flag(name: [.customShort("p"), .customLong("print-path")], help: "Print the path of the selected Xcode")
        var print: Bool = false

        @Argument(help: "Version or path",
                  completion: .custom { _ in Current.files.installedXcodes(getDirectory(possibleDirectory: nil)).sorted { $0.version < $1.version }.map { $0.version.appleDescription } })
        var versionOrPath: [String] = []

        @OptionGroup
        var globalDirectory: GlobalDirectoryOption

        @OptionGroup
        var globalColor: GlobalColorOption

        func run() async throws {
            configureRainbow(enabled: globalColor.color)

            let directory = getDirectory(possibleDirectory: globalDirectory.directory)

            do {
                try await selectXcodeAsync(shouldPrint: print, pathOrVersion: versionOrPath.joined(separator: " "), directory: directory)
                Select.exit()
            } catch {
                Select.exit(withLegibleError: error)
            }
        }
    }

    struct Uninstall: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Uninstall a version of Xcode",
            discussion: """
                        Run without any arguments to interactively select from a list.

                        EXAMPLES:
                          xcodes uninstall
                          xcodes uninstall 11.4.0
                        """
        )

        @Argument(help: "The version to uninstall",
                  completion: .custom { _ in Current.files.installedXcodes(getDirectory(possibleDirectory: nil)).sorted { $0.version < $1.version }.map { $0.version.appleDescription } })
        var version: [String] = []

        @Flag(help: "Completely delete Xcode, instead of keeping it on the user's Trash.")
        var emptyTrash: Bool = false

        @OptionGroup
        var globalDirectory: GlobalDirectoryOption

        @OptionGroup
        var globalColor: GlobalColorOption

        func run() async throws {
            configureRainbow(enabled: globalColor.color)

            let directory = getDirectory(possibleDirectory: globalDirectory.directory)
            let services = Xcodes.makeServices()

            do {
                try await services.xcodeInstaller.uninstallXcode(version.joined(separator: " "), directory: directory, emptyTrash: emptyTrash)
                Uninstall.exit()
            } catch {
                Uninstall.exit(withLegibleError: error)
            }
        }
    }

    struct Update: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Update the list of available versions of Xcode"
        )

        @OptionGroup
        var globalDirectory: GlobalDirectoryOption

        @OptionGroup
        var globalDataSource: GlobalDataSourceOption

        @OptionGroup
        var globalColor: GlobalColorOption

        func run() async throws {
            configureRainbow(enabled: globalColor.color)

            let directory = getDirectory(possibleDirectory: globalDirectory.directory)
            let services = Xcodes.makeServices()

            do {
                try await services.xcodeInstaller.updateAndPrint(dataSource: globalDataSource.dataSource, directory: directory)
                Update.exit()
            } catch {
                Update.exit(withLegibleError: error)
            }
        }
    }

    struct Version: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the version number of xcodes itself"
        )

        @OptionGroup
        var globalColor: GlobalColorOption

        func run() {
            configureRainbow(enabled: globalColor.color)

            Current.logging.log(XcodesCLIKit.version.description)
        }
    }

    struct Signout: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Clears the stored username and password"
        )

        @OptionGroup
        var globalColor: GlobalColorOption

        func run() async throws {
            configureRainbow(enabled: globalColor.color)
            let services = Xcodes.makeServices()
            
            do {
                try await services.sessionService.logout()
                Current.logging.log("Successfully signed out".green)
                Signout.exit()
            } catch {
                Current.logging.log(error.legibleLocalizedDescription)
                Signout.exit()
            }
        }
    }

    struct Tools: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List other downloads from Apple's developer site, such as Additional Tools",
            subcommands: [List.self, Download.self, Install.self],
            defaultSubcommand: List.self
        )

        static func chooseItem(from catalog: ToolCatalog, words: [String], latest: Bool) throws -> ToolDownload {
            let query = words.joined(separator: " ")
            guard latest else { return try catalog.item(named: query) }
            let item = try catalog.latestItem(matching: query)
            Current.logging.log("Latest release: \(item.name)")
            return item
        }

        struct Download: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Download the files of one item",
                discussion: """
                            EXAMPLES:
                              xcodes tools download Additional Tools for Xcode 26
                              xcodes tools download Additional Tools for Xcode --latest
                              xcodes tools download <name> --file <filename> --directory ~/Archive
                            """
            )

            @Argument(help: "The name of the download, or words from it that match only one")
            var name: [String]

            @Flag(help: "Choose the newest release that matches, skipping betas and release candidates.")
            var latest = false

            @Option(help: "Only download the file with this name.")
            var file: String?

            @Option(help: "The directory to download to. Defaults to ~/Downloads.",
                    completion: .directory)
            var directory: String?

            @Option(help: "The path to an aria2 executable. Searches $PATH by default.",
                    completion: .file())
            var aria2: String?

            @Flag(help: "Don't use aria2 to download, even if its available.")
            var noAria2: Bool = false

            @OptionGroup
            var sessionOptions: ToolsSessionOptions

            @OptionGroup
            var globalColor: GlobalColorOption

            func run() async throws {
                configureRainbow(enabled: globalColor.color)

                let downloader = noAria2 ? Downloader.urlSession : Downloader(aria2Path: aria2)
                let destination = getDirectory(possibleDirectory: directory, default: .environmentDownloads)
                guard destination.isWritable else { throw ToolError.notWritable(destination.string) }
                let services = Xcodes.makeServices()

                if sessionOptions.useFastlaneAuth {
                    services.fastlaneSessionManager.setupFastlaneAuth(fastlaneUser: sessionOptions.fastlaneUser)
                }

                // Fetched even when nothing needs listing: the response sets the cookie that authorizes the download.
                let catalog = try await ToolCatalog.fetch(sessionService: services.sessionService)
                let item = try Tools.chooseItem(from: catalog, words: name, latest: latest)
                let files = try ToolDownloader.filesToDownload(from: item, named: file)
                let paths = try await ToolDownloader(downloader: downloader).download(files, to: destination, policy: .stop)
                paths.forEach { Current.logging.log("Saved \($0.string)") }
            }
        }

        struct Install: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Download and install one item",
                discussion: """
                            Installs apps, folders and packages from a .dmg or .pkg. Packages ask for your macOS password.

                            EXAMPLES:
                              xcodes tools install Additional Tools for Xcode 26
                              xcodes tools install Icon Composer --latest
                              xcodes tools install <name> --file <filename> --force
                            """
            )

            @Argument(help: "The name of the download, or words from it that match only one")
            var name: [String]

            @Flag(help: "Choose the newest release that matches, skipping betas and release candidates.")
            var latest = false

            @Option(help: "Install the file with this name.")
            var file: String?

            @Option(help: "The directory to install apps and folders to, not packages. Defaults to /Applications.",
                    completion: .directory)
            var directory: String?

            @Flag(help: "Replace an existing app or folder, moving it to the Trash.")
            var force: Bool = false

            @Flag(help: "Don't delete the downloaded archive after installing.")
            var keepArchive: Bool = false

            @Option(help: "The path to an aria2 executable. Searches $PATH by default.",
                    completion: .file())
            var aria2: String?

            @Flag(help: "Don't use aria2 to download, even if its available.")
            var noAria2: Bool = false

            @OptionGroup
            var sessionOptions: ToolsSessionOptions

            @OptionGroup
            var globalColor: GlobalColorOption

            func run() async throws {
                configureRainbow(enabled: globalColor.color)

                let downloader = noAria2 ? Downloader.urlSession : Downloader(aria2Path: aria2)
                let destination = getDirectory(possibleDirectory: directory)
                let services = Xcodes.makeServices()

                if sessionOptions.useFastlaneAuth {
                    services.fastlaneSessionManager.setupFastlaneAuth(fastlaneUser: sessionOptions.fastlaneUser)
                }

                let catalog = try await ToolCatalog.fetch(sessionService: services.sessionService)
                let item = try Tools.chooseItem(from: catalog, words: name, latest: latest)
                let file = try ToolDownloader.fileToInstall(from: item, named: file)
                let archive = ToolDownloader.cacheDirectory(for: file)/file.filename
                try await Self.finish(archive: archive, keepArchive: keepArchive) {
                    let cache = try ToolDownloader.prepareCacheDirectory(for: file)
                    _ = try await ToolDownloader(downloader: downloader).download([file], to: cache, policy: .replace)
                    return try await ToolInstaller().install(archive: archive.url, itemName: item.name, to: destination, force: force)
                }
            }

            static func finish(archive: Path, keepArchive: Bool, install: () async throws -> ToolInstaller.InstallResult) async throws {
                let reportArchive = {
                    guard Current.files.fileExistsAtPath(archive.string) else { return }
                    Current.logging.log("Archive kept at \(archive.string)")
                }

                do {
                    switch try await install() {
                    case let .placed(path): Current.logging.log("Installed \(path.string)")
                    case let .package(name): Current.logging.log("Installed \(name)")
                    }
                } catch {
                    reportArchive()
                    throw error
                }

                // A failed delete must not turn a finished install into a failed command.
                if keepArchive || (try? Current.files.removeItem(at: archive.url)) == nil {
                    reportArchive()
                }
            }
        }

        struct List: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "List the available downloads, newest first"
            )

            @Argument(help: "Only list downloads whose names contain all of these words")
            var query: [String] = []

            @OptionGroup
            var sessionOptions: ToolsSessionOptions

            @OptionGroup
            var globalColor: GlobalColorOption

            func run() async throws {
                configureRainbow(enabled: globalColor.color)
                let services = Xcodes.makeServices()

                if sessionOptions.useFastlaneAuth {
                    services.fastlaneSessionManager.setupFastlaneAuth(fastlaneUser: sessionOptions.fastlaneUser)
                }

                let catalog = try await ToolCatalog.fetch(sessionService: services.sessionService)
                let search = query.joined(separator: " ")
                let items = catalog.search(search)
                guard !items.isEmpty else {
                    Current.logging.log("No downloads match \"\(search)\".")
                    return
                }
                Self.table(items).forEach { Current.logging.log($0) }
            }

            static func table(_ items: [ToolDownload]) -> [String] {
                let dateFormatter = DateFormatter()
                dateFormatter.locale = Locale(identifier: "en_US_POSIX")
                dateFormatter.dateFormat = "yyyy-MM-dd"

                let rows = items.map { item in
                    let sizes = item.files.compactMap(\.size)
                    let size = sizes.count == item.files.count
                        ? ByteCountFormatter.string(fromByteCount: sizes.reduce(0, +), countStyle: .file)
                        : ""
                    var types: [String] = []
                    for type in item.files.map(\.fileExtension) where !types.contains(type) {
                        types.append(type)
                    }
                    return [item.name, item.date.map(dateFormatter.string(from:)) ?? "", size, types.joined(separator: ", ")]
                }
                let widths = (0..<4).map { column in rows.map { $0[column].utf16.count }.max() ?? 0 }

                return rows.map { row in
                    var line = zip(row, widths)
                        .map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }
                        .joined(separator: "   ")
                    while line.hasSuffix(" ") { line.removeLast() }
                    return line
                }
            }
        }
    }
}
