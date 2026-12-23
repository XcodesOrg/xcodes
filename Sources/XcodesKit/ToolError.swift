import Foundation

public enum ToolError: LocalizedError, Equatable {
    case catalogUnavailable(String)
    case noMatch(String)
    case ambiguous(query: String, names: [String])
    case useInstallCommand(String)
    case useRuntimesCommand(String)

    public var errorDescription: String? {
        switch self {
        case let .catalogUnavailable(message):
            return message
        case let .noMatch(query):
            return "No downloads match \"\(query)\". Run `xcodes tools` to see what is available."
        case let .ambiguous(query, names):
            let list = names.map { "  \($0)" }.joined(separator: "\n")
            return "\"\(query)\" matches \(names.count) downloads. Use one of these names:\n\(list)"
        case let .useInstallCommand(name):
            return "\"\(name)\" is a version of Xcode. Use `xcodes install` instead."
        case let .useRuntimesCommand(name):
            return "\"\(name)\" is a simulator runtime. Use `xcodes runtimes` instead."
        }
    }
}
