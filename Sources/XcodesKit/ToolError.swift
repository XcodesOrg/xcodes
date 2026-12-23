import Foundation

public enum ToolError: LocalizedError, Equatable {
    case catalogUnavailable(String)
    case noMatch(String)
    case ambiguous(query: String, names: [String])
    case severalProducts(query: String, products: [String])
    case onlyPrereleases(query: String, names: [String])
    case useInstallCommand(String)
    case useRuntimesCommand(String)
    case noSuchFile(String, available: [String])
    case chooseFile([String])
    case notInstallable(String)
    case fileExists(String)
    case sameFilename(String)
    case severalPackages([String])
    case emptyImage(String)
    case cannotMount(String)
    case notSignedByApple(String)
    case destinationExists(String)
    case packageInstallFailed(name: String, detail: String)
    case copyFailed(name: String, detail: String)
    case notWritable(String)

    public var errorDescription: String? {
        switch self {
        case let .catalogUnavailable(message):
            return message
        case let .noMatch(query):
            return "No downloads match \"\(query)\". Run `xcodes tools` to see what is available."
        case let .ambiguous(query, names):
            let list = names.map { "  \($0)" }.joined(separator: "\n")
            return "\"\(query)\" matches \(names.count) downloads. Use one of these names:\n\(list)\nOr add --latest to choose the newest release."
        case let .severalProducts(query, products):
            let list = products.map { "  \($0)" }.joined(separator: "\n")
            return "\"\(query)\" matches more than one product. Use one of these product names:\n\(list)"
        case let .onlyPrereleases(query, names):
            let list = names.map { "  \($0)" }.joined(separator: "\n")
            return "Only prereleases match \"\(query)\". To get one, use its name without --latest:\n\(list)"
        case let .useInstallCommand(name):
            return "\"\(name)\" is a version of Xcode. Use `xcodes install` instead."
        case let .useRuntimesCommand(name):
            return "\"\(name)\" is a simulator runtime. Use `xcodes runtimes` instead."
        case let .noSuchFile(filename, available):
            let list = available.map { "  \($0)" }.joined(separator: "\n")
            return "This download has no file named \"\(filename)\". Its files are:\n\(list)"
        case let .chooseFile(filenames):
            let list = filenames.map { "  \($0)" }.joined(separator: "\n")
            return "There is more than one installer. Choose one with `--file`:\n\(list)"
        case let .notInstallable(name):
            return "\"\(name)\" cannot be installed. Use `xcodes tools download` to get its files."
        case let .fileExists(path):
            return "\(path) already exists and is not a complete copy of this download. Move or delete it, then try again."
        case let .sameFilename(filename):
            return "Two different files in this download are named \"\(filename)\", so nothing was downloaded."
        case let .severalPackages(filenames):
            let list = filenames.map { "  \($0)" }.joined(separator: "\n")
            return "This disk image has more than one package. Open it and install the one you need:\n\(list)"
        case let .emptyImage(filename):
            return "\(filename) has nothing to install."
        case let .cannotMount(path):
            return "Could not mount \(path). Open it in Finder, which can show a license agreement or the reason it fails."
        case let .notSignedByApple(name):
            return "\(name) is not signed by Apple, so nothing was installed."
        case let .destinationExists(path):
            return "\(path) already exists. Use `--force` to move it to the Trash and install again."
        case let .packageInstallFailed(name, detail):
            return "Could not install \(name): \(detail)"
        case let .copyFailed(name, detail):
            return "Could not copy \(name): \(detail)"
        case let .notWritable(path):
            return "Cannot write to \(path). Choose another directory with `--directory`."
        }
    }
}
