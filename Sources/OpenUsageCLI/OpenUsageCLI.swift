import Darwin
import Foundation
import OpenUsageLimits

@main
struct OpenUsageCLI {
    static func main() {
        let rawArguments = Array(CommandLine.arguments.dropFirst())
        let fallbackErrorFormat = detectErrorFormat(in: rawArguments)

        do {
            let arguments = try CLIArguments.parse(rawArguments)
            let errorFormat = arguments.errorFormat ?? fallbackErrorFormat

            if arguments.showHelp {
                writeStdout(help)
                return
            }

            let needsVersion = arguments.showVersion || arguments.mode == .schema
            let app = AppBundleLocator.locate(explicitBundleID: arguments.bundleID, needsVersion: needsVersion)
            if arguments.showVersion {
                writeStdout(app.version.map { "openusage \($0)" } ?? "openusage (development build)")
                return
            }

            if arguments.mode == .schema {
                let pretty = arguments.format == .pretty
                let data = LimitsFormatter.renderSchema(
                    version: app.version,
                    bundleIdentifier: app.bundleIdentifier,
                    pretty: pretty
                )
                writeStdout(data)
                return
            }

            if arguments.force && !arguments.quiet {
                writeStderr("openusage: --force does nothing; the command prints what the app last fetched")
            }

            let query = LimitsQuery(
                providerFilter: arguments.providerID,
                resources: Set(arguments.resources),
                freshOnly: arguments.freshOnly,
                availableOnly: arguments.availableOnly
            )
            let report: LimitsReport
            do {
                report = try LimitsReader.read(bundleIdentifier: app.bundleIdentifier, query: query)
            } catch let detail as UnknownProviderDetail {
                var hintParts: [String] = []
                if let suggested = detail.suggestedKind, detail.availableKinds.contains(suggested) {
                    hintParts.append("Did you mean '\(suggested)'?")
                } else if let suggested = detail.suggestedKind {
                    hintParts.append("'\(detail.requested)' maps to provider kind '\(suggested)', which has no configured accounts.")
                }
                if !detail.availableKinds.isEmpty {
                    hintParts.append("Available kinds: \(detail.availableKinds.joined(separator: ", ")).")
                }
                if !detail.availableAccounts.isEmpty {
                    hintParts.append("Available accounts: \(detail.availableAccounts.joined(separator: ", ")).")
                } else {
                    hintParts.append("No accounts are configured in \(app.bundleIdentifier).")
                }
                fail(
                    code: "unknown_provider",
                    message: "Unknown provider: \(detail.requested)",
                    exitCode: 2,
                    hint: hintParts.joined(separator: " "),
                    availableKinds: detail.availableKinds,
                    availableAccounts: detail.availableAccounts,
                    format: errorFormat
                )
            }

            switch arguments.mode {
            case .accounts:
                writeStdout(LimitsFormatter.renderAccounts(report, format: arguments.format))
                return

            case .best:
                writeStdout(LimitsFormatter.renderBest(report, format: arguments.format))
                if !report.hasAnyFetchedSnapshots {
                    fail(
                        code: "no_snapshots",
                        message: "nothing fetched yet; open OpenUsage and add or refresh an account",
                        exitCode: 4,
                        hint: "Run 'openusage --accounts' to inspect configured accounts.",
                        format: errorFormat
                    )
                }
                if arguments.checkFresh && report.hasStaleSnapshots {
                    exit(3)
                }

            case .limits:
                writeStdout(LimitsFormatter.renderLimits(report, format: arguments.format))
                if !report.hasAnyFetchedSnapshots {
                    fail(
                        code: "no_snapshots",
                        message: "nothing fetched yet; open OpenUsage and add or refresh an account",
                        exitCode: 4,
                        hint: "Run 'openusage --accounts' to inspect configured accounts.",
                        format: errorFormat
                    )
                }
                if arguments.checkFresh && report.hasStaleSnapshots {
                    exit(3)
                }

            case .schema:
                break
            }
        } catch CLIError.usage(let message) {
            fail(
                code: "invalid_arguments",
                message: message,
                exitCode: 2,
                hint: "Run 'openusage --help' for usage.",
                format: fallbackErrorFormat
            )
        } catch {
            fail(
                code: "internal_error",
                message: error.localizedDescription,
                exitCode: 4,
                format: fallbackErrorFormat
            )
        }
    }

    private static func detectErrorFormat(in arguments: [String]) -> CLIErrorFormat {
        var index = 0
        while index < arguments.count {
            let arg = arguments[index]
            if arg == "--errors", index + 1 < arguments.count,
               let parsed = CLIErrorFormat(rawValue: arguments[index + 1].lowercased()) {
                return parsed
            }
            if arg.hasPrefix("--errors="),
               let parsed = CLIErrorFormat(rawValue: String(arg.dropFirst("--errors=".count)).lowercased()) {
                return parsed
            }
            index += 1
        }
        if let envValue = ProcessInfo.processInfo.environment["OPENUSAGE_ERROR_FORMAT"],
           let parsed = CLIErrorFormat(rawValue: envValue.lowercased()) {
            return parsed
        }
        return .text
    }

    private static func writeFD(_ fd: Int32, _ data: Data, appendNewline: Bool) {
        data.withUnsafeBytes { raw in
            guard var base = raw.baseAddress, raw.count > 0 else { return }
            var remaining = raw.count
            while remaining > 0 {
                let written = Darwin.write(fd, base, remaining)
                if written <= 0 { break }
                remaining -= written
                base = base.advanced(by: written)
            }
        }
        if appendNewline && data.last != UInt8(ascii: "\n") {
            var nl: UInt8 = UInt8(ascii: "\n")
            _ = Darwin.write(fd, &nl, 1)
        }
    }

    private static func writeStdout(_ text: String) {
        writeStdout(Data(text.utf8))
    }

    private static func writeStdout(_ data: Data) {
        guard !data.isEmpty else { return }
        writeFD(STDOUT_FILENO, data, appendNewline: true)
    }

    private static func writeStderr(_ text: String) {
        writeFD(STDERR_FILENO, Data(text.utf8), appendNewline: true)
    }

    private static func fail(
        code: String,
        message: String,
        exitCode: Int32,
        hint: String? = nil,
        availableKinds: [String]? = nil,
        availableAccounts: [String]? = nil,
        format: CLIErrorFormat
    ) -> Never {
        let data = LimitsFormatter.renderError(
            code: code,
            message: message,
            exitCode: exitCode,
            hint: hint,
            availableKinds: availableKinds,
            availableAccounts: availableAccounts,
            format: format
        )
        writeFD(STDERR_FILENO, data, appendNewline: true)
        exit(exitCode)
    }

    private static let help = """
    Usage: openusage [options] [provider]

    Print the usage OpenUsage last fetched, as openusage.limits.v2 JSON by default, and exit.
    The app refreshes on its own schedule; this command never refreshes, signs in, or reads credentials.

    Arguments:
      provider                Account id (codex@1a2b3c4d) or provider kind (claude, codex).
                              Omit for every configured account.

    Modes:
      --accounts              List configured accounts and snapshot freshness (exits 0 even if empty).
      --best                  Rank matching accounts by remaining headroom (fresh first).
      --schema                Print machine-readable CLI schema, formats, exit codes, and resource keys.

    Filtering & Output:
      -f, --format <fmt>      Output format: json (default), pretty, ndjson, tsv, summary.
      -r, --resource <keys>   Include only these resource keys (repeatable or comma-separated).
      --fresh-only            Exclude accounts whose cached snapshot is stale.
      --available-only        Exclude exhausted resources (100% used or 0 remaining).
      --check-fresh           Exit 3 if any returned snapshot is stale (still prints output).
      --errors <fmt>          Error format on stderr: text (default), json (or OPENUSAGE_ERROR_FORMAT).
      --bundle-id <id>        Override macOS defaults suite (or OPENUSAGE_BUNDLE_ID).
      -q, --quiet             Suppress non-fatal stderr notices.
      -v, --version           Print CLI version and exit.
      -h, --help              Print this help and exit.

    Examples:
      openusage                                 # full openusage.limits.v2 JSON
      openusage claude --format summary         # compact token-efficient status
      openusage claude --best --resource weekly # pick Claude account with most weekly headroom
      openusage --accounts --errors json        # discover configured accounts with JSON errors

    Exit codes: 0 ok, 2 bad arguments or unknown provider, 3 stale (--check-fresh), 4 nothing fetched yet.
    """
}
