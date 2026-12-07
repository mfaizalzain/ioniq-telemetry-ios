import Foundation

/// Single-consumer request queue. All adapter access is serialized.
public final class PollingScheduler: @unchecked Sendable {

    private let transport: any ObdTransport
    private let recorder: ObdSessionRecorder?
    private let onPayload: @Sendable (String, Data) async -> Void
    private let onRawLine: @Sendable (String) -> Void

    private var task: Task<Void, Never>?
    private let lock = NSLock()
    private var lastRunAt: [String: Int64] = [:]
    private var consecutiveFailures: [String: Int] = [:]
    private var mutedUntil: [String: Int64] = [:]
    private var currentHeader: String?

    private static let muteCooldownMs: Int64 = 30_000

    public init(
        transport: any ObdTransport,
        recorder: ObdSessionRecorder? = nil,
        onPayload: @escaping @Sendable (String, Data) async -> Void,
        onRawLine: @escaping @Sendable (String) -> Void = { _ in }
    ) {
        self.transport = transport
        self.recorder = recorder
        self.onPayload = onPayload
        self.onRawLine = onRawLine
    }

    public func start(requests: [RequestDef]) {
        let prevTask = lock.withLock { () -> Task<Void, Never>? in
            let old = task
            task = nil
            lastRunAt.removeAll()
            consecutiveFailures.removeAll()
            mutedUntil.removeAll()
            currentHeader = nil
            return old
        }
        prevTask?.cancel()

        let newTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let now = Int64(Date().timeIntervalSince1970 * 1000)
                let snapshot = self.lock.withLock { (self.lastRunAt, self.mutedUntil) }

                var due = requests
                    .filter { now >= (snapshot.1[$0.id] ?? 0) }
                    .filter { now - (snapshot.0[$0.id] ?? 0) >= $0.pollTier.intervalMs }
                    .sorted {
                        if $0.pollTier.priority != $1.pollTier.priority {
                            return $0.pollTier.priority < $1.pollTier.priority
                        }
                        return (snapshot.0[$0.id] ?? 0) < (snapshot.0[$1.id] ?? 0)
                    }

                if due.count > 3 {
                    let minPriority = due.map(\.pollTier.priority).min()
                    let maxPriority = due.map(\.pollTier.priority).max()
                    if let minPriority, let maxPriority, minPriority < maxPriority {
                        due = due.filter { $0.pollTier.priority != maxPriority }
                    }
                    if due.count > 3 {
                        due = Array(due.prefix(3))
                    }
                }

                for request in due.sorted(by: { $0.header < $1.header }) {
                    if Task.isCancelled { break }
                    await self.execute(request: request)
                }

                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
        lock.withLock { task = newTask }
    }

    public func stop() {
        let running = lock.withLock { () -> Task<Void, Never>? in
            let t = task
            task = nil
            currentHeader = nil
            return t
        }
        running?.cancel()
    }

    /// Cancels the polling loop and waits for any in-flight adapter exchange to finish.
    public func stopAndWait() async {
        let running = lock.withLock { () -> Task<Void, Never>? in
            let t = task
            task = nil
            currentHeader = nil
            return t
        }
        running?.cancel()
        await running?.value
    }

    private func execute(request: RequestDef) async {
        lock.withLock { lastRunAt[request.id] = Int64(Date().timeIntervalSince1970 * 1000) }

        if lock.withLock({ currentHeader }) != request.header {
            guard await configureHeader(header: request.header) else {
                registerFailure(request: request)
                return
            }
            lock.withLock { currentHeader = request.header }
        }

        // A request profile longer than 7 bytes cannot be a single frame; treating
        // the failure as a timeout surfaces the misconfiguration instead of silently
        // mis-framing it.
        guard let framed = try? isoTpSingleFrame(requestHex: request.request) else {
            registerFailure(request: request)
            return
        }

        // Retry with exponential backoff
        var raw: String?
        for timeout in [300, 600, 1200] {
            do {
                raw = try await transport.send(command: framed, timeoutMs: Int64(timeout))
                break
            } catch { continue }
        }

        guard let raw else {
            registerFailure(request: request)
            return
        }

        recorder?.record(command: framed, rawResponse: raw)

        let lines = cleanResponse(raw: raw, sentCommand: framed)
        for line in lines { onRawLine(line) }

        let responseHeader = IsoTpReassembler.responseHeaderFor(requestHeader: request.header)
        guard let payload = IsoTpReassembler.reassemble(lines: lines, responseHeader: responseHeader) else {
            registerFailure(request: request)
            return
        }

        lock.withLock { consecutiveFailures[request.id] = 0 }
        await onPayload(request.id, payload)
    }

    private func configureHeader(header: String) async -> Bool {
        for cmd in ["ATSH\(header)", "ATFCSH\(header)", "ATFCSD300000", "ATFCSM1"] {
            do {
                // A '?' reply means the command wasn't applied — treat it like a timeout.
                if isErrorResponse(try await transport.send(command: cmd, timeoutMs: 500)) {
                    return false
                }
            } catch { return false }
        }
        return true
    }

    private func registerFailure(request: RequestDef) {
        lock.withLock {
            let f = (consecutiveFailures[request.id] ?? 0) + 1
            consecutiveFailures[request.id] = f
            if f >= 3 {
                mutedUntil[request.id] = Int64(Date().timeIntervalSince1970 * 1000) + Self.muteCooldownMs
                consecutiveFailures[request.id] = 0
            }
            currentHeader = nil
        }
    }
}
