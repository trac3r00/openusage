import Foundation
import Network
import os

final class MultiHostSyncServer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.openusage.multihost-sync-server", qos: .utility)
    private let stateLock = NSLock()
    private var listener: NWListener?
    private var payloadData: Data
    private var listeningPortValue: UInt16?

    init(initialPayload: HostSpendPayload) {
        self.payloadData = Self.encode(initialPayload)
    }

    var listeningPort: UInt16? {
        stateLock.withLock { listeningPortValue }
    }

    func updatePayload(_ payload: HostSpendPayload) {
        let encoded = Self.encode(payload)
        stateLock.withLock { payloadData = encoded }
    }

    func startAsync(port: UInt16, onReady: @escaping @Sendable (UInt16?) -> Void) {
        stop()
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let nwPort: NWEndpoint.Port = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
        guard let listener = try? NWListener(using: parameters, on: nwPort) else {
            AppLog.warn(.refresh, "multi-host sync server failed to create listener on port \(port)")
            onReady(nil)
            return
        }
        let notified = OSAllocatedUnfairLock(initialState: false)
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                let bound = listener.port?.rawValue
                self?.stateLock.withLock { self?.listeningPortValue = bound }
                let shouldNotify = notified.withLock { flag -> Bool in
                    guard !flag else { return false }
                    flag = true
                    return true
                }
                if shouldNotify { onReady(bound) }
            case .failed(let error):
                AppLog.warn(.refresh, "multi-host sync server failed: \(error.localizedDescription)")
                self?.stateLock.withLock { self?.listeningPortValue = nil }
                let shouldNotify = notified.withLock { flag -> Bool in
                    guard !flag else { return false }
                    flag = true
                    return true
                }
                if shouldNotify { onReady(nil) }
            case .cancelled:
                self?.stateLock.withLock { self?.listeningPortValue = nil }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        stateLock.withLock { self.listener = listener }
        listener.start(queue: queue)
    }

    @discardableResult
    func start(port: UInt16) -> UInt16? {
        stop()
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let nwPort: NWEndpoint.Port = port == 0 ? .any : (NWEndpoint.Port(rawValue: port) ?? .any)
        guard let listener = try? NWListener(using: parameters, on: nwPort) else {
            AppLog.warn(.refresh, "multi-host sync server failed to create listener on port \(port)")
            return nil
        }

        let readySemaphore = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                let bound = listener.port?.rawValue
                self?.stateLock.withLock { self?.listeningPortValue = bound }
                readySemaphore.signal()
            case .failed(let error):
                AppLog.warn(.refresh, "multi-host sync server failed: \(error.localizedDescription)")
                self?.stateLock.withLock { self?.listeningPortValue = nil }
                readySemaphore.signal()
            case .cancelled:
                self?.stateLock.withLock { self?.listeningPortValue = nil }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        stateLock.withLock { self.listener = listener }
        listener.start(queue: queue)
        _ = readySemaphore.wait(timeout: .now() + 2)
        return listeningPort
    }

    func stop() {
        let existing: NWListener? = stateLock.withLock {
            let current = listener
            listener = nil
            listeningPortValue = nil
            return current
        }
        existing?.cancel()
    }

    private func handle(_ connection: NWConnection) {
        if case .hostPort(let host, _) = connection.endpoint {
            let hostString = Self.endpointHostString(host)
            if !MultiHostSyncSettings.isAllowedPeerAddress(hostString) {
                connection.cancel()
                return
            }
        }
        connection.start(queue: queue)
        let timeoutTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            connection.cancel()
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, _, error in
            timeoutTask.cancel()
            guard let self, error == nil, let data, !data.isEmpty else {
                connection.cancel()
                return
            }
            let response = self.httpResponse(for: data)
            connection.send(content: response, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    private func httpResponse(for requestData: Data) -> Data {
        let requestText = String(decoding: requestData, as: UTF8.self)
        let firstLine = requestText.split(separator: "\r\n", maxSplits: 1).first
            ?? requestText.split(separator: "\n", maxSplits: 1).first
            ?? ""
        let parts = firstLine.split(separator: " ")
        let method = parts.first.map(String.init) ?? ""
        let path = parts.dropFirst().first.map(String.init) ?? ""

        guard method == "GET" else {
            return Self.formatHTTP(status: "405 Method Not Allowed", body: Data("{\"error\":\"method_not_allowed\"}".utf8))
        }
        switch path {
        case "/v1/spend":
            let body = stateLock.withLock { payloadData }
            return Self.formatHTTP(status: "200 OK", body: body)
        case "/health":
            return Self.formatHTTP(status: "200 OK", body: Data("{\"ok\":true}".utf8))
        default:
            return Self.formatHTTP(status: "404 Not Found", body: Data("{\"error\":\"not_found\"}".utf8))
        }
    }

    private static func formatHTTP(status: String, body: Data) -> Data {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        return response
    }

    private static func encode(_ payload: HostSpendPayload) -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(payload)) ?? Data("{}".utf8)
    }

    private static func endpointHostString(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let addr): return addr.debugDescription
        case .ipv6(let addr): return addr.debugDescription
        case .name(let name, _): return name
        @unknown default: return ""
        }
    }
}
