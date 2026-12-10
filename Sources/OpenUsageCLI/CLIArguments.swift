import Foundation
import OpenUsageLimits

struct CLIArguments: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case limits
        case accounts
        case best
        case schema
    }

    var providerID: String?
    var showHelp = false
    var showVersion = false
    var force = false
    var mode: Mode = .limits
    var format: CLIOutputFormat = .json
    var errorFormat: CLIErrorFormat?
    var resources: [String] = []
    var freshOnly = false
    var availableOnly = false
    var checkFresh = false
    var quiet = false
    var bundleID: String?

    init(
        providerID: String? = nil,
        showHelp: Bool = false,
        showVersion: Bool = false,
        force: Bool = false,
        mode: Mode = .limits,
        format: CLIOutputFormat = .json,
        errorFormat: CLIErrorFormat? = nil,
        resources: [String] = [],
        freshOnly: Bool = false,
        availableOnly: Bool = false,
        checkFresh: Bool = false,
        quiet: Bool = false,
        bundleID: String? = nil
    ) {
        self.providerID = providerID
        self.showHelp = showHelp
        self.showVersion = showVersion
        self.force = force
        self.mode = mode
        self.format = format
        self.errorFormat = errorFormat
        self.resources = resources
        self.freshOnly = freshOnly
        self.availableOnly = availableOnly
        self.checkFresh = checkFresh
        self.quiet = quiet
        self.bundleID = bundleID
    }

    static func parse(_ arguments: [String]) throws -> CLIArguments {
        var parsed = CLIArguments()
        var index = 0
        var acceptOptions = true

        while index < arguments.count {
            let argument = arguments[index]

            if acceptOptions && argument == "--" {
                acceptOptions = false
                index += 1
                continue
            }

            if acceptOptions {
                switch argument {
                case "-h", "--help":
                    parsed.showHelp = true
                    index += 1
                    continue
                case "-v", "--version":
                    parsed.showVersion = true
                    index += 1
                    continue
                case "--force":
                    parsed.force = true
                    index += 1
                    continue
                case "-q", "--quiet":
                    parsed.quiet = true
                    index += 1
                    continue
                case "--accounts":
                    try setMode(.accounts, on: &parsed)
                    index += 1
                    continue
                case "--best":
                    try setMode(.best, on: &parsed)
                    index += 1
                    continue
                case "--schema":
                    try setMode(.schema, on: &parsed)
                    index += 1
                    continue
                case "--fresh-only":
                    parsed.freshOnly = true
                    index += 1
                    continue
                case "--available-only":
                    parsed.availableOnly = true
                    index += 1
                    continue
                case "--check-fresh":
                    parsed.checkFresh = true
                    index += 1
                    continue
                case "-f", "--format":
                    let value = try requireValue(for: argument, in: arguments, index: &index)
                    parsed.format = try parseFormat(value)
                    index += 1
                    continue
                case "--errors":
                    let value = try requireValue(for: argument, in: arguments, index: &index)
                    parsed.errorFormat = try parseErrorFormat(value)
                    index += 1
                    continue
                case "-r", "--resource":
                    let value = try requireValue(for: argument, in: arguments, index: &index)
                    try appendResources(value, to: &parsed)
                    index += 1
                    continue
                case "--bundle-id":
                    let value = try requireValue(for: argument, in: arguments, index: &index)
                    guard !value.isEmpty else {
                        throw CLIError.usage("--bundle-id requires a non-empty bundle identifier.")
                    }
                    parsed.bundleID = value
                    index += 1
                    continue
                default:
                    if let value = splitLongOption(argument, prefix: "--format=") {
                        parsed.format = try parseFormat(value)
                        index += 1
                        continue
                    }
                    if let value = splitLongOption(argument, prefix: "--errors=") {
                        parsed.errorFormat = try parseErrorFormat(value)
                        index += 1
                        continue
                    }
                    if let value = splitLongOption(argument, prefix: "--resource=") {
                        try appendResources(value, to: &parsed)
                        index += 1
                        continue
                    }
                    if let value = splitLongOption(argument, prefix: "--bundle-id=") {
                        guard !value.isEmpty else {
                            throw CLIError.usage("--bundle-id requires a non-empty bundle identifier.")
                        }
                        parsed.bundleID = value
                        index += 1
                        continue
                    }
                    if argument.hasPrefix("-") {
                        throw CLIError.usage("Unknown option: \(argument)")
                    }
                }
            }

            guard parsed.providerID == nil else {
                throw CLIError.usage("Only one provider can be requested at a time.")
            }
            parsed.providerID = argument.lowercased()
            index += 1
        }
        return parsed
    }

    private static func setMode(_ mode: Mode, on parsed: inout CLIArguments) throws {
        guard parsed.mode == .limits || parsed.mode == mode else {
            throw CLIError.usage("Choose only one mode: --accounts, --best, or --schema.")
        }
        parsed.mode = mode
    }

    private static func requireValue(for flag: String, in arguments: [String], index: inout Int) throws -> String {
        let next = index + 1
        guard next < arguments.count else {
            throw CLIError.usage("\(flag) requires a value.")
        }
        index = next
        return arguments[next]
    }

    private static func splitLongOption(_ argument: String, prefix: String) -> String? {
        guard argument.hasPrefix(prefix) else { return nil }
        return String(argument.dropFirst(prefix.count))
    }

    private static func parseFormat(_ raw: String) throws -> CLIOutputFormat {
        guard let format = CLIOutputFormat(rawValue: raw.lowercased()) else {
            let allowed = CLIOutputFormat.allCases.map(\.rawValue).joined(separator: ", ")
            throw CLIError.usage("Unknown format: \(raw). Expected one of: \(allowed).")
        }
        return format
    }

    private static func parseErrorFormat(_ raw: String) throws -> CLIErrorFormat {
        guard let format = CLIErrorFormat(rawValue: raw.lowercased()) else {
            let allowed = CLIErrorFormat.allCases.map(\.rawValue).joined(separator: ", ")
            throw CLIError.usage("Unknown error format: \(raw). Expected one of: \(allowed).")
        }
        return format
    }

    private static func appendResources(_ raw: String, to parsed: inout CLIArguments) throws {
        let items = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !items.isEmpty else {
            throw CLIError.usage("--resource requires at least one resource key.")
        }
        for item in items where !parsed.resources.contains(item) {
            parsed.resources.append(item)
        }
    }
}

enum CLIError: Error, Equatable {
    case usage(String)
}
