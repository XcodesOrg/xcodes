import XCTest
import Path
import XcodesKit
@testable import XcodesCLIKit

final class ToolInstallerTests: XCTestCase {
    private var root: Path!
    private var volume: Path!
    private var directory: Path!
    private var archive: URL!
    private let log = LockedBox("")
    private let unmounted = LockedBox<[String]>([])
    private let verified = LockedBox<[String]>([])
    private let copied = LockedBox<[String]>([])
    private let trashed = LockedBox<[String]>([])

    override func setUpWithError() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        root = try XCTUnwrap(Path(url: url))
        volume = try (root/"volume").mkdir()
        directory = try (root/"Applications").mkdir()
        archive = (root/"Tool.dmg").url

        Current = .mock
        Current.files = Files()
        let trash = try (root/"Trash").mkdir()
        let trashed = trashed
        Current.files.trashItem = { url in
            trashed.append(url.path)
            let destination = (trash/url.lastPathComponent).url
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        }
        let log = log
        Current.logging.log = { log.append($0 + "\n") }
        let plist = try plist(mountPoint: volume.string)
        Current.shell.mountToolImage = { _ in (0, plist, "") }
        let unmounted = unmounted
        Current.shell.unmountDmg = { url in
            unmounted.append(url.path)
            return Shell.processOutputMock
        }
        let verified = verified
        Current.shell.verifyAppleCode = { url in
            verified.append(url.lastPathComponent)
            return Shell.processOutputMock
        }
        let copied = copied
        Current.shell.copyBundle = { from, to in
            copied.append(from.lastPathComponent)
            try FileManager.default.copyItem(at: from, to: to)
            return Shell.processOutputMock
        }
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: root.url)
    }

    func test_oneAppAmongHiddenAndLinks() throws {
        XCTAssertEqual(try contents(["Tool.app", "Applications", ".background"], links: ["Applications"]), .app(entry("Tool.app")))
    }

    func test_packageBesideOtherFiles() throws {
        XCTAssertEqual(try contents(["Kit.pkg", "README.rtf"]), .package(entry("Kit.pkg")))
        XCTAssertEqual(try contents(["Kit.pkg", "Tool.app"]), .package(entry("Kit.pkg")))
        XCTAssertEqual(try contents(["Old.mpkg"]), .package(entry("Old.mpkg")))
    }

    func test_severalPackages() {
        assertThrows(.severalPackages(["A.pkg", "B.pkg"])) {
            _ = try self.contents(["B.pkg", "A.pkg"])
        }
    }

    func test_anythingElseIsAFolder() throws {
        XCTAssertEqual(try contents(["Graphics", "Read Me.rtf", "Utilities"]),
                       .folder([entry("Graphics"), entry("Read Me.rtf"), entry("Utilities")]))
        XCTAssertEqual(try contents(["A.app", "B.app"]), .folder([entry("A.app"), entry("B.app")]))
        XCTAssertEqual(try contents(["Tool.app", "README.rtf"]), .app(entry("Tool.app")))
    }

    func test_nothingVisibleIsEmpty() {
        assertThrows(.emptyImage("")) {
            _ = try self.contents([".DS_Store"])
        }
    }

    func test_installsApp() async throws {
        try makeApp(volume/"Tool.app")

        let result = try await install()

        XCTAssertEqual(result, .placed(directory/"Tool.app"))
        XCTAssertEqual(try text(directory/"Tool.app/Contents/binary"), "new")
        XCTAssertEqual(try names(directory), ["Tool.app"])
        XCTAssertEqual(unmounted.value, [volume.string])
        XCTAssertEqual(trashed.value, [])
    }

    func test_installsFolder() async throws {
        try (volume/"Graphics").mkdir()
        try (volume/"Utilities").mkdir()
        try write("hidden", to: volume/".DS_Store")

        let result = try await install("Tools 1/2: A")

        let folder = directory/"Tools 1-2- A"
        XCTAssertEqual(result, .placed(folder))
        XCTAssertEqual(try names(folder), ["Graphics", "Utilities"])
        XCTAssertEqual(try names(directory), ["Tools 1-2- A"])
    }

    func test_verifiesNestedApps() async throws {
        let graphics = try (volume/"Graphics").mkdir()
        try makeApp(graphics/"Nested.app")
        try makeApp(graphics/"Nested.app/Contents/Helper.app")
        try makeApp(volume/"Top.app")
        try makeApp(volume/"Other.app")
        try makeApp(try (graphics/".extras").mkdir()/"Hidden.app")
        try makeApp(try (root/"elsewhere").mkdir()/"Outside.app")
        try FileManager.default.createSymbolicLink(at: (graphics/"link").url, withDestinationURL: (root/"elsewhere").url)

        _ = try await install("Tools")

        XCTAssertEqual(verified.value.sorted(), ["Hidden.app", "Nested.app", "Other.app", "Top.app"])
    }

    func test_badSignatureStops() async throws {
        try makeApp(volume/"Tool.app")
        Current.shell.verifyAppleCode = { _ in throw CocoaError(.featureUnsupported) }

        await assertThrows(.notSignedByApple("Tool.app")) { _ = try await self.install() }

        XCTAssertEqual(copied.value, [])
        XCTAssertEqual(try names(directory), [])
        XCTAssertEqual(unmounted.value.count, 1)
    }

    func test_existingDestinationStops() async throws {
        try makeApp(volume/"Tool.app")
        try makeApp(directory/"Tool.app", binary: "old")

        await assertThrows(.destinationExists((directory/"Tool.app").string)) { _ = try await self.install() }

        XCTAssertEqual(try text(directory/"Tool.app/Contents/binary"), "old")
        XCTAssertEqual(trashed.value, [])
        XCTAssertEqual(copied.value, [])
        XCTAssertEqual(unmounted.value.count, 1)
    }

    func test_forceTrashesExisting() async throws {
        try makeApp(volume/"Tool.app")
        try makeApp(directory/"Tool.app", binary: "old")

        let result = try await install(force: true)

        XCTAssertEqual(result, .placed(directory/"Tool.app"))
        XCTAssertEqual(trashed.value, [(directory/"Tool.app").string])
        XCTAssertEqual(try text(root/"Trash/Tool.app/Contents/binary"), "old")
        XCTAssertEqual(try text(directory/"Tool.app/Contents/binary"), "new")
        XCTAssertEqual(try names(directory), ["Tool.app"])
    }

    func test_failedCopyCleansUp() async throws {
        try makeApp(volume/"Tool.app")
        try makeApp(directory/"Tool.app", binary: "old")
        Current.shell.copyBundle = { _, to in
            try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
            throw ProcessExecutionError(process: Process(), terminationStatus: 1, standardOutput: "", standardError: "ditto: No space left on device\n")
        }

        await assertThrows(.copyFailed(name: "Tool.app", detail: "ditto: No space left on device")) {
            _ = try await self.install(force: true)
        }

        XCTAssertEqual(try names(directory), ["Tool.app"])
        XCTAssertEqual(try text(directory/"Tool.app/Contents/binary"), "old")
        XCTAssertEqual(trashed.value, [])
        XCTAssertEqual(unmounted.value.count, 1)
    }

    func test_failedFolderCopyNamesTheItem() async throws {
        try (volume/"Graphics").mkdir()
        try (volume/"Utilities").mkdir()
        Current.shell.copyBundle = { from, to in
            if from.lastPathComponent == "Utilities" { throw CocoaError(.fileWriteOutOfSpace) }
            try FileManager.default.copyItem(at: from, to: to)
            return Shell.processOutputMock
        }

        await assertThrows(.copyFailed(name: "Utilities", detail: CocoaError(.fileWriteOutOfSpace).localizedDescription)) {
            _ = try await self.install()
        }

        XCTAssertEqual(try names(directory), [])
        XCTAssertEqual(unmounted.value.count, 1)
    }

    func test_unwritableDirectoryStopsBeforeCopying() async throws {
        try makeApp(directory/"Tool.app", binary: "old")
        try makeUnwritable(directory)

        try makeApp(volume/"Tool.app")
        await assertThrows(.notWritable(directory.string)) { _ = try await self.install(force: true) }

        try makeApp(volume/"Other.app")
        await assertThrows(.notWritable(directory.string)) { _ = try await self.install("Folder") }

        XCTAssertEqual(copied.value, [])
        XCTAssertEqual(trashed.value, [])
        XCTAssertEqual(unmounted.value.count, 2)
    }

    func test_packageIgnoresAnUnwritableDirectory() async throws {
        _ = stubPackageShell()
        try makeUnwritable(directory)
        try write("pkg", to: volume/"Kit.pkg")

        let fromImage = try await install()
        let bare = try await installBarePackage()

        XCTAssertEqual(fromImage, .package("Kit.pkg"))
        XCTAssertEqual(bare, .package("Kit.PKG"))
    }

    func test_missingDirectoryIsCreated() async throws {
        try directory.delete()
        try makeApp(volume/"Tool.app")

        let result = try await install()

        XCTAssertEqual(result, .placed(directory/"Tool.app"))
    }

    func test_copyErrorMessages() {
        XCTAssertEqual(ToolError.copyFailed(name: "Tool.app", detail: "ditto: No space left on device").errorDescription,
                       "Could not copy Tool.app: ditto: No space left on device")
        XCTAssertEqual(ToolError.notWritable("/Applications").errorDescription,
                       "Cannot write to /Applications. Choose another directory with `--directory`.")
    }

    func test_failedRenameRestoresExisting() async throws {
        try makeApp(volume/"Tool.app")
        try makeApp(directory/"Tool.app", binary: "old")
        let moves = LockedBox(0)
        Current.files.moveItem = { from, to in
            if moves.increment() == 1 { throw CocoaError(.fileWriteNoPermission) }
            try FileManager.default.moveItem(at: from, to: to)
        }

        do {
            _ = try await install(force: true)
            XCTFail("Expected an error")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteNoPermission)
        }

        XCTAssertEqual(try names(directory), ["Tool.app"])
        XCTAssertEqual(try text(directory/"Tool.app/Contents/binary"), "old")
        XCTAssertEqual(try names(root/"Trash"), [])
        XCTAssertEqual(unmounted.value.count, 1)
    }

    func test_failedRestoreNamesTrashPath() async throws {
        try makeApp(volume/"Tool.app")
        try makeApp(directory/"Tool.app", binary: "old")
        Current.files.moveItem = { from, _ in
            throw CocoaError(from.lastPathComponent.hasPrefix(".") ? .fileWriteNoPermission : .fileWriteUnknown)
        }

        do {
            _ = try await install(force: true)
            XCTFail("Expected an error")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteNoPermission)
        }

        XCTAssertTrue(log.value.contains("Warning"), log.value)
        XCTAssertTrue(log.value.contains((root/"Trash/Tool.app").string), log.value)
        XCTAssertEqual(try text(root/"Trash/Tool.app/Contents/binary"), "old")
        XCTAssertEqual(try names(directory), [])
    }

    func test_refusesToPlaceXcode() async throws {
        let names = ["Xcode.app", "xcode-27.3.0.app", "Xcode_27.app"]
        for name in names {
            try makeApp(volume/name)
            try makeApp(directory/name, binary: "old")
            for force in [false, true] {
                await assertThrows(.useInstallCommand(name)) { _ = try await self.install(force: force) }
            }
            XCTAssertEqual(try text(directory/name/"Contents/binary"), "old")
            try (volume/name).delete()
        }
        XCTAssertEqual(verified.value, [])
        XCTAssertEqual(copied.value, [])
        XCTAssertEqual(trashed.value, [])
        XCTAssertEqual(unmounted.value.count, names.count * 2)

        try makeApp(volume/"XcodeHelper.app")
        let result = try await install()
        XCTAssertEqual(result, .placed(directory/"XcodeHelper.app"))
    }

    func test_mountFailure() async throws {
        let plist = try plist(mountPoint: nil)
        let mounts: [@Sendable (URL) async throws -> ProcessOutput] = [
            { _ in throw CocoaError(.fileReadCorruptFile) },
            { _ in (0, plist, "") },
            { _ in (0, "not a plist", "") },
        ]
        for mount in mounts {
            Current.shell.mountToolImage = mount
            await assertThrows(.cannotMount(archive.path)) { _ = try await self.install() }
        }
        XCTAssertEqual(unmounted.value, [])
    }

    func test_unmountFailureOnlyWarns() async throws {
        try makeApp(volume/"Tool.app")
        Current.shell.unmountDmg = { _ in throw CocoaError(.featureUnsupported) }

        let result = try await install()

        XCTAssertEqual(result, .placed(directory/"Tool.app"))
        XCTAssertTrue(log.value.contains("Warning"), log.value)
    }

    func test_unmountFailureKeepsOriginalError() async throws {
        Current.shell.unmountDmg = { _ in throw CocoaError(.featureUnsupported) }

        await assertThrows(.emptyImage("Tool.dmg")) { _ = try await self.install() }

        XCTAssertTrue(log.value.contains("Warning"), log.value)
    }

    func test_installsPackageFromImage() async throws {
        try write("pkg", to: volume/"Kit.pkg")
        let events = stubPackageShell()

        let result = try await install()

        XCTAssertEqual(result, .package("Kit.pkg"))
        XCTAssertEqual(events.value, ["check Kit.pkg", "install Kit.pkg", "unmount"])
    }

    func test_installsBarePackage() async throws {
        let events = stubPackageShell()

        let result = try await installBarePackage()

        XCTAssertEqual(result, .package("Kit.PKG"))
        XCTAssertEqual(events.value, ["check Kit.PKG", "install Kit.PKG"])
    }

    func test_rejectsDeveloperIDPackage() async throws {
        let events = stubPackageShell(signature: """
            Package "Kit.pkg":
               Status: signed by a developer certificate issued by Apple for distribution
               Certificate Chain:
            """)

        await assertThrows(.notSignedByApple("Kit.PKG")) { _ = try await self.installBarePackage() }

        XCTAssertEqual(events.value, ["check Kit.PKG"])
    }

    func test_rejectsStatusTextInsideAnotherLine() async throws {
        let events = stubPackageShell(signature: """
            Package "Status: signed Apple Software.pkg":
               Status: signed by a developer certificate issued by Apple for distribution
            """)

        await assertThrows(.notSignedByApple("Kit.PKG")) { _ = try await self.installBarePackage() }

        XCTAssertEqual(events.value, ["check Kit.PKG"])
    }

    func test_rejectsUnsignedPackage() async throws {
        let events = stubPackageShell()
        Current.shell.checkPackageSignature = { _ in throw CocoaError(.featureUnsupported) }
        Current.shell.validateSudoAuthentication = { throw CocoaError(.featureUnsupported) }
        let prompts = LockedBox(0)
        Current.shell.readSecureLine = { _, _ in
            prompts.increment()
            return "secret"
        }
        try write("pkg", to: volume/"Kit.pkg")

        await assertThrows(.notSignedByApple("Kit.pkg")) { _ = try await self.install() }

        XCTAssertEqual(prompts.value, 0)
        XCTAssertEqual(events.value, ["unmount"])
    }

    func test_asksForPasswordOnlyWhenNeeded() async throws {
        _ = stubPackageShell()
        let passwords = LockedBox<[String?]>([])
        Current.shell.installPackageAsRoot = { _, password in
            passwords.update { $0.append(password) }
            return Shell.processOutputMock
        }

        _ = try await installBarePackage()

        Current.shell.validateSudoAuthentication = { throw CocoaError(.featureUnsupported) }
        Current.shell.readSecureLine = { _, _ in "secret" }
        _ = try await installBarePackage()

        XCTAssertEqual(passwords.value, [nil, "secret\n"])

        Current.shell.readSecureLine = { _, _ in nil }
        try write("pkg", to: volume/"Kit.pkg")
        do {
            _ = try await install()
            XCTFail("Expected an error")
        } catch XcodeInstaller.Error.missingSudoerPassword {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(passwords.value.count, 2)
        XCTAssertEqual(unmounted.value.count, 1)
    }

    func test_namesPackageBeforePrompt() async throws {
        _ = stubPackageShell()
        Current.shell.validateSudoAuthentication = { throw CocoaError(.featureUnsupported) }
        let logAtPrompt = LockedBox("")
        let log = log
        Current.shell.readSecureLine = { _, _ in
            logAtPrompt.set(log.value)
            return "secret"
        }

        _ = try await installBarePackage()

        XCTAssertTrue(logAtPrompt.value.contains("Kit.PKG"), logAtPrompt.value)
    }

    func test_namesPackageWithCachedSudo() async throws {
        let events = stubPackageShell()
        let log = log
        Current.logging.log = { message in
            log.append(message + "\n")
            events.append(message)
        }
        let prompts = LockedBox(0)
        Current.shell.readSecureLine = { _, _ in
            prompts.increment()
            return nil
        }
        try write("pkg", to: volume/"Kit.pkg")

        _ = try await install()

        XCTAssertEqual(events.value, ["check Kit.pkg", "Installing Kit.pkg", "install Kit.pkg", "unmount"])
        XCTAssertEqual(prompts.value, 0)
    }

    func test_promptIgnoresInterruptThenRestores() async throws {
        let original = signal(SIGINT) { _ in }
        defer { signal(SIGINT, original) }
        let before = interruptHandler()
        let events = stubPackageShell()
        Current.shell.validateSudoAuthentication = { throw CocoaError(.featureUnsupported) }
        let atPrompt = LockedBox(0)
        Current.shell.readSecureLine = { _, _ in
            atPrompt.set(interruptHandler())
            return nil
        }
        try write("pkg", to: volume/"Kit.pkg")

        do {
            _ = try await install()
            XCTFail("Expected an error")
        } catch XcodeInstaller.Error.missingSudoerPassword {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(atPrompt.value, unsafeBitCast(SIG_IGN, to: Int.self))
        XCTAssertEqual(interruptHandler(), before)
        XCTAssertEqual(events.value, ["check Kit.pkg", "unmount"])
    }

    func test_failedPackageInstallReportsOutputWithoutPassword() async throws {
        _ = stubPackageShell()
        Current.shell.validateSudoAuthentication = { throw CocoaError(.featureUnsupported) }
        Current.shell.readSecureLine = { _, _ in "hunter2" }
        try write("pkg", to: volume/"Kit.pkg")

        let outputs = [
            (out: "ignored", err: " Sorry, try again. hunter2\n", detail: "Sorry, try again."),
            (out: "installer: failed\n", err: " \n", detail: "installer: failed"),
        ]
        for (out, err, detail) in outputs {
            Current.shell.installPackageAsRoot = { _, _ in
                throw ProcessExecutionError(process: Process(), terminationStatus: 1, standardOutput: out, standardError: err)
            }
            await assertThrows(.packageInstallFailed(name: "Kit.pkg", detail: detail)) { _ = try await self.install() }
        }

        XCTAssertEqual(unmounted.value.count, 2)
    }

    func test_unsafeFolderNamesAreRefused() async throws {
        try (volume/"Graphics").mkdir()

        for name in ["", ".", "..", "../Tools", ".hidden"] {
            await assertThrows(.notInstallable(name)) { _ = try await self.install(name, force: true) }
        }

        XCTAssertEqual(try names(directory), [])
        XCTAssertEqual(trashed.value, [])
        XCTAssertEqual(unmounted.value.count, 5)
    }

    private func install(_ itemName: String = "Tool", force: Bool = false) async throws -> ToolInstaller.InstallResult {
        try await ToolInstaller().install(archive: archive, itemName: itemName, to: directory, force: force)
    }

    private func installBarePackage() async throws -> ToolInstaller.InstallResult {
        try await ToolInstaller().install(archive: (root/"Kit.PKG").url, itemName: "Tool", to: directory, force: false)
    }

    private func stubPackageShell(signature: String = "Package \"Kit.pkg\":\n   Status: signed Apple Software\n") -> LockedBox<[String]> {
        let events = LockedBox<[String]>([])
        Current.shell.checkPackageSignature = { url in
            events.append("check \(url.lastPathComponent)")
            return (0, signature, "")
        }
        Current.shell.installPackageAsRoot = { url, _ in
            events.append("install \(url.lastPathComponent)")
            return Shell.processOutputMock
        }
        let unmounted = unmounted
        Current.shell.unmountDmg = { url in
            events.append("unmount")
            unmounted.append(url.path)
            return Shell.processOutputMock
        }
        return events
    }

    private func entry(_ name: String) -> URL {
        URL(fileURLWithPath: "/Volumes/Test/\(name)")
    }

    private func contents(_ names: [String], links: Set<String> = []) throws -> ToolImageContents {
        try ToolImageContents(entries: names.map(entry)) { links.contains($0.lastPathComponent) }
    }

    private func plist(mountPoint: String?) throws -> String {
        var entity = ["dev-entry": "/dev/disk9"]
        entity["mount-point"] = mountPoint
        let data = try PropertyListSerialization.data(
            fromPropertyList: ["system-entities": [["dev-entry": "/dev/disk8"], entity]],
            format: .xml,
            options: 0
        )
        return String(decoding: data, as: UTF8.self)
    }

    private func makeUnwritable(_ directory: Path) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.string)
        addTeardownBlock {
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.string)
        }
    }

    private func makeApp(_ app: Path, binary: String = "new") throws {
        try FileManager.default.createDirectory(at: (app/"Contents").url, withIntermediateDirectories: true)
        try write(binary, to: app/"Contents/binary")
    }

    private func write(_ string: String, to path: Path) throws {
        try Data(string.utf8).write(to: path.url)
    }

    private func text(_ path: Path) throws -> String {
        String(decoding: try Data(contentsOf: path.url), as: UTF8.self)
    }

    private func names(_ path: Path) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: path.string).sorted()
    }

    private func assertThrows(_ expected: ToolError, file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> Void) {
        XCTAssertThrowsError(try body(), file: file, line: line) {
            XCTAssertEqual($0 as? ToolError, expected, file: file, line: line)
        }
    }

    private func assertThrows(_ expected: ToolError, file: StaticString = #filePath, line: UInt = #line, _ body: () async throws -> Void) async {
        do {
            try await body()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ToolError, expected, file: file, line: line)
        }
    }
}

// Reads the disposition without changing it, as an integer because C function pointers cannot be compared.
private func interruptHandler() -> Int {
    var current = sigaction()
    sigaction(SIGINT, nil, &current)
    return unsafeBitCast(current.__sigaction_u.__sa_handler, to: Int.self)
}
