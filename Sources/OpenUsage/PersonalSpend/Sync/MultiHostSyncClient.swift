import Foundation

struct MultiHostSyncClient: Sendable {
    var http: any HTTPClient = URLSessionHTTPClient()
    var timeout: TimeInterval = 4

    struct FetchResult: Sendable {
        var payloads: [HostSpendPayload]
        var statuses: [MultiHostPeerStatus]
    }

    func fetchPeers(_ endpoints: [String], selfHostID: String, now: Date = Date()) async -> FetchResult {
        guard !endpoints.isEmpty else { return FetchResult(payloads: [], statuses: []) }
        let client = self
        return await withTaskGroup(of: (Int, HostSpendPayload?, MultiHostPeerStatus).self) { group in
            for (index, endpoint) in endpoints.enumerated() {
                group.addTask {
                    let (payload, status) = await client.fetchOne(endpoint: endpoint, selfHostID: selfHostID, now: now)
                    return (index, payload, status)
                }
            }
            var ordered: [(Int, HostSpendPayload?, MultiHostPeerStatus)] = []
            for await item in group {
                ordered.append(item)
            }
            ordered.sort { $0.0 < $1.0 }
            let payloads = ordered.compactMap(\.1)
            let statuses = ordered.map(\.2)
            return FetchResult(payloads: payloads, statuses: statuses)
        }
    }

    private func fetchOne(endpoint: String, selfHostID: String, now: Date) async -> (HostSpendPayload?, MultiHostPeerStatus) {
        do {
            let body: Data
            if let ssh = MultiHostSyncSettings.sshTarget(for: endpoint) {
                body = try await fetchViaSSH(target: ssh.target, port: ssh.port)
            } else if let url = MultiHostSyncSettings.spendURL(for: endpoint) {
                let response = try await http.get(url, headers: ["Accept": "application/json"], timeout: timeout)
                guard response.isSuccess else {
                    return (nil, MultiHostPeerStatus(endpoint: endpoint, error: "HTTP \(response.statusCode)"))
                }
                body = response.body
            } else {
                return (nil, MultiHostPeerStatus(endpoint: endpoint, error: "Invalid peer address"))
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let payload = try decoder.decode(HostSpendPayload.self, from: body)
            guard payload.schemaVersion == HostSpendPayload.currentSchemaVersion else {
                return (nil, MultiHostPeerStatus(endpoint: endpoint, error: "Unsupported sync schema v\(payload.schemaVersion)"))
            }
            if payload.hostID == selfHostID {
                return (nil, MultiHostPeerStatus(
                    endpoint: endpoint, hostID: payload.hostID, hostName: payload.hostName, lastSyncedAt: now, error: nil
                ))
            }
            return (payload, MultiHostPeerStatus(
                endpoint: endpoint, hostID: payload.hostID, hostName: payload.hostName, lastSyncedAt: now, error: nil
            ))
        } catch {
            return (nil, MultiHostPeerStatus(endpoint: endpoint, error: error.localizedDescription))
        }
    }

    private func fetchViaSSH(target: String, port: Int) async throws -> Data {
        let timeoutSec = max(1, Int(timeout.rounded(.up)))
        return try await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = [
                "-o", "BatchMode=yes",
                "-o", "ConnectTimeout=\(timeoutSec)",
                target,
                "/usr/bin/curl -fsS -m \(timeoutSec) http://127.0.0.1:\(port)/v1/spend"
            ]
            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr
            try process.run()
            let outputData = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0, !outputData.isEmpty else {
                let errText = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw ProviderError.unreachable(LocalizedStringResource(stringLiteral: errText.isEmpty ? "SSH sync failed" : errText))
            }
            return outputData
        }.value
    }
}
