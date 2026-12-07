import CoreDomain
import Foundation
import Network

// MARK: - Wi-Fi Transport

/// ELM327 Wi-Fi adapter transport using `NWConnection` (TCP on port 35000).
///
/// Most ELM327 WiFi adapters run a TCP server on port 35000. This transport
/// opens a single TCP connection, sends command bytes, and buffers the response
/// until the ELM327 `>` prompt delimiter.
public final class WifiTransport: ObdTransport, @unchecked Sendable {

    // MARK: - Constants

    private enum Constant {
        static let defaultPort: UInt16 = 35000
        /// Ceiling on a black-holed TCP connect (no SYN-ACK, no RST): without this,
        /// connect(device:) suspends forever on a dead adapter.
        static let connectTimeoutSeconds: TimeInterval = 10
    }

    // MARK: - Private state (guarded by responseLock)

    private let responseLock = NSLock()
    private let queue = DispatchQueue(label: "com.fmz.ioniqtelemetry.wifi", qos: .userInitiated)

    private var _state: ObdConnectionState = .disconnected
    private var stateContinuations: [UUID: AsyncStream<ObdConnectionState>.Continuation] = [:]
    private var connection: NWConnection?
    private var responseBuffer = ""
    private var pendingSend: CheckedContinuation<String, Error>?
    private var pendingSendToken: UUID?
    private var pendingSendTimeoutTask: Task<Void, Never>?
    private var pendingConnect: CheckedContinuation<Void, Error>?
    private var pendingConnectToken: UUID?
    private var pendingConnectTimeoutTask: Task<Void, Never>?

    // MARK: - Public properties

    public var state: ObdConnectionState {
        responseLock.withLock { _state }
    }

    public var stateStream: AsyncStream<ObdConnectionState> {
        AsyncStream { continuation in
            let key = UUID()
            let current: ObdConnectionState = responseLock.withLock {
                stateContinuations[key] = continuation
                return _state
            }
            continuation.yield(current)
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.responseLock.withLock { _ = self.stateContinuations.removeValue(forKey: key) }
            }
        }
    }

    // MARK: - Init

    public init() {}

    deinit {
        let (conts, conn, sendTask, connectTask) = responseLock.withLock {
            () -> ([AsyncStream<ObdConnectionState>.Continuation], NWConnection?, Task<Void, Never>?, Task<Void, Never>?) in
            let values = Array(stateContinuations.values)
            stateContinuations.removeAll()
            let c = connection
            connection = nil
            let st = pendingSendTimeoutTask
            let ct = pendingConnectTimeoutTask
            pendingSendTimeoutTask = nil
            pendingConnectTimeoutTask = nil
            return (values, c, st, ct)
        }
        sendTask?.cancel()
        connectTask?.cancel()
        conn?.cancel()
        conts.forEach { $0.finish() }
    }

    // MARK: - ObdTransport

    public func connect(device: ObdDevice) async throws {
        await disconnect()
        setState(.connecting)

        let host: String
        let port: UInt16

        if let colon = device.address.lastIndex(of: ":") {
            let hostPart = String(device.address[..<colon])
            let portPart = String(device.address[device.address.index(after: colon)...])
            host = hostPart
            port = UInt16(portPart) ?? Constant.defaultPort
        } else {
            host = device.address
            port = Constant.defaultPort
        }

        guard !host.isEmpty else {
            setState(.error)
            throw WifiError.connectFailed
        }

        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: port))
        let conn = NWConnection(to: endpoint, using: .tcp)
        responseLock.withLock {
            connection = conn
        }

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let token = UUID()
            responseLock.withLock {
                pendingConnect = cont
                pendingConnectToken = token
            }

            // A black-holed TCP connect would suspend connect(device:) forever without
            // this ceiling. The task takes and resumes the pending continuation (so the
            // state handler's `.cancelled` below is a no-op) and cancels the connection.
            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Constant.connectTimeoutSeconds) * 1_000_000_000)
                guard !Task.isCancelled else { return }
                guard let self else { return }
                if let pending = self.takePendingConnect(matching: token) {
                    let timedOutConn = self.responseLock.withLock { () -> NWConnection? in
                        guard self.connection === conn else { return nil }
                        self.connection = nil
                        return conn
                    }
                    timedOutConn?.cancel()
                    self.setState(.error)
                    pending.resume(throwing: WifiError.connectTimeout)
                }
            }

            let installed = responseLock.withLock { () -> Bool in
                guard pendingConnectToken == token else { return false }
                pendingConnectTimeoutTask = timeoutTask
                return true
            }
            if !installed {
                timeoutTask.cancel()
                return
            }

            conn.stateUpdateHandler = { [weak self] nwState in
                guard let self else { return }
                let isCurrent = self.responseLock.withLock { self.connection === conn }
                guard isCurrent else { return }

                switch nwState {
                case .ready:
                    self.setState(.connected)
                    self.receiveLoop(on: conn)
                    self.takePendingConnect(matching: token)?.resume()
                case .failed(let error):
                    self.setState(.error)
                    self.takePendingConnect(matching: token)?.resume(throwing: error)
                    self.takePendingSend()?.resume(throwing: error)
                case .cancelled:
                    // Either the timeout task already resumed (and took the
                    // continuation) or the connection was cancelled externally —
                    // resolve any still-pending continuation.
                    self.takePendingConnect(matching: token)?.resume(throwing: WifiError.connectFailed)
                default:
                    break
                }
            }
            conn.start(queue: self.queue)
        }
    }

    public func disconnect() async {
        let (conn, sendCont, sendTask, connectCont, connectTask) = responseLock.withLock {
            () -> (NWConnection?, CheckedContinuation<String, Error>?, Task<Void, Never>?, CheckedContinuation<Void, Error>?, Task<Void, Never>?) in
            let c = connection
            connection = nil
            responseBuffer = ""

            let sc = pendingSend
            let st = pendingSendTimeoutTask
            pendingSend = nil
            pendingSendToken = nil
            pendingSendTimeoutTask = nil

            let cc = pendingConnect
            let ct = pendingConnectTimeoutTask
            pendingConnect = nil
            pendingConnectToken = nil
            pendingConnectTimeoutTask = nil

            return (c, sc, st, cc, ct)
        }

        sendTask?.cancel()
        connectTask?.cancel()
        conn?.cancel()

        // Resume outside the lock so callbacks cannot deadlock on responseLock.
        sendCont?.resume(throwing: WifiError.disconnected)
        connectCont?.resume(throwing: WifiError.disconnected)

        setState(.disconnected)
    }

    public func send(command: String, timeoutMs: Int64) async throws -> String {
        let conn: NWConnection? = responseLock.withLock {
            guard _state == .connected else { return nil }
            return connection
        }
        guard let conn else {
            throw WifiError.notConnected
        }

        let payload = Data((command + "\r").utf8)
        let clampedTimeoutMs = max(timeoutMs, 0)

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
            let token = UUID()
            let alreadyPending = responseLock.withLock { () -> Bool in
                guard pendingSend == nil else { return true }
                responseBuffer = ""
                pendingSend = cont
                pendingSendToken = token
                return false
            }
            guard !alreadyPending else {
                cont.resume(throwing: WifiError.notConnected)
                return
            }

            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(clampedTimeoutMs) * 1_000_000)
                guard !Task.isCancelled else { return }
                self?.takePendingSend(matching: token)?.resume(throwing: WifiError.sendTimeout)
            }
            let installed = responseLock.withLock { () -> Bool in
                guard pendingSendToken == token else { return false }
                pendingSendTimeoutTask = timeoutTask
                return true
            }
            if !installed {
                timeoutTask.cancel()
                return
            }

            conn.send(content: payload, completion: .contentProcessed({ [weak self] error in
                if let error {
                    self?.takePendingSend(matching: token)?.resume(throwing: error)
                }
            }))
        }
    }

    private func takePendingSend(matching token: UUID? = nil) -> CheckedContinuation<String, Error>? {
        let (cont, timeoutTask) = responseLock.withLock { () -> (CheckedContinuation<String, Error>?, Task<Void, Never>?) in
            if let token, pendingSendToken != token { return (nil, nil) }
            let c = pendingSend
            let t = pendingSendTimeoutTask
            pendingSend = nil
            pendingSendToken = nil
            pendingSendTimeoutTask = nil
            return (c, t)
        }
        timeoutTask?.cancel()
        return cont
    }

    private func takePendingConnect(matching token: UUID? = nil) -> CheckedContinuation<Void, Error>? {
        let (cont, timeoutTask) = responseLock.withLock { () -> (CheckedContinuation<Void, Error>?, Task<Void, Never>?) in
            if let token, pendingConnectToken != token { return (nil, nil) }
            let c = pendingConnect
            let t = pendingConnectTimeoutTask
            pendingConnect = nil
            pendingConnectToken = nil
            pendingConnectTimeoutTask = nil
            return (c, t)
        }
        timeoutTask?.cancel()
        return cont
    }

    private func setState(_ newState: ObdConnectionState) {
        let conts = responseLock.withLock { () -> [AsyncStream<ObdConnectionState>.Continuation] in
            guard _state != newState else { return [] }
            _state = newState
            return Array(stateContinuations.values)
        }
        conts.forEach { $0.yield(newState) }
    }

    // MARK: - Receive loop

    private func receiveLoop(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            let isCurrent = self.responseLock.withLock { self.connection === conn }
            guard isCurrent else { return }

            if let error {
                self.setState(.error)
                self.takePendingSend()?.resume(throwing: error)
                return
            }

            if let data, !data.isEmpty {
                self.onChunk(data)
            }

            // A graceful close reports isComplete = true. Transition to .disconnected
            // and fail any pending send so callers don't wait for a timeout on a closed socket.
            if isComplete {
                self.responseLock.withLock {
                    if self.connection === conn {
                        self.connection = nil
                    }
                }
                conn.cancel()
                self.takePendingSend()?.resume(throwing: WifiError.disconnected)
                self.setState(.disconnected)
                return
            }

            if self.state == .connected {
                self.receiveLoop(on: conn)
            }
        }
    }

    private func onChunk(_ bytes: Data) {
        guard let chunk = String(data: bytes, encoding: .ascii) else { return }
        let ready: (CheckedContinuation<String, Error>, Task<Void, Never>?, String)? = responseLock.withLock {
            guard pendingSend != nil else { return nil }
            responseBuffer.append(chunk)
            guard responseBuffer.contains(ELM_PROMPT) else { return nil }
            let full = responseBuffer
            responseBuffer = ""
            let cont = pendingSend!
            let timeout = pendingSendTimeoutTask
            pendingSend = nil
            pendingSendToken = nil
            pendingSendTimeoutTask = nil
            return (cont, timeout, full)
        }
        if let (cont, timeout, full) = ready {
            timeout?.cancel()
            cont.resume(returning: full)
        }
    }
}

// MARK: - Errors

public enum WifiError: Error, LocalizedError {
    case connectFailed
    case connectTimeout
    case notConnected
    case disconnected
    case sendTimeout

    public var errorDescription: String? {
        switch self {
        case .connectFailed:   "Wi-Fi connection failed"
        case .connectTimeout:  "Wi-Fi connection timed out"
        case .notConnected:    "Not connected"
        case .disconnected:    "Disconnected"
        case .sendTimeout:     "Send timed out"
        }
    }
}
