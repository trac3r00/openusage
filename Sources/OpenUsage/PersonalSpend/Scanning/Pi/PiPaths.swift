import Foundation

enum PiPaths {
    static func sessionsDirectory(environment: EnvironmentReading, homeDirectory: URL) -> URL {
        sessionsDirectories(environment: environment, homeDirectory: homeDirectory)[0]
    }

    static func sessionsDirectories(environment: EnvironmentReading, homeDirectory: URL) -> [URL] {
        if let override = environment.value(for: "PI_CODING_AGENT_SESSION_DIR")?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            return [URL(fileURLWithPath: expandHome(override))]
        }
        if let configDir = environment.value(for: "PI_CODING_AGENT_DIR")?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            return [URL(fileURLWithPath: expandHome(configDir)).appendingPathComponent("sessions")]
        }
        return [
            homeDirectory.appendingPathComponent(".pi/agent/sessions"),
            homeDirectory.appendingPathComponent(".omo/agent/sessions")
        ]
    }
}
