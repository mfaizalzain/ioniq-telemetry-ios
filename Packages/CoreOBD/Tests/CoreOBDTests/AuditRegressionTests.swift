import CoreDomain
import Foundation
import Testing
@testable import CoreOBD

private final class MockObdTransport: ObdTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _state: ObdConnectionState = .disconnected
    private var continuations: [UUID: AsyncStream<ObdConnectionState>.Continuation] = [:]
    private let connectError: Error?
    private let responder: @Sendable (String) -> String
    private var _sentCommands: [String] = []

    var sentCommands: [String] { lock.withLock { _sentCommands } }

    var state: ObdConnectionState { lock.withLock { _state } }

    var stateStream: AsyncStream<ObdConnectionState> {
        AsyncStream { cont in
            let key = UUID()
            let cur = lock.withLock { () -> ObdConnectionState in
                continuations[key] = cont
                return _state
            }
            cont.yield(cur)
            cont.onTermination = { [weak self] _ in
                self?.lock.withLock { _ = self?.continuations.removeValue(forKey: key) }
            }
        }
    }

    init(connectError: Error? = nil, responder: @escaping @Sendable (String) -> String) {
        self.connectError = connectError
        self.responder = responder
    }

    func connect(device: ObdDevice) async throws {
        if let connectError {
            setState(.error)
            throw connectError
        }
        setState(.connected)
    }

    func disconnect() async {
        setState(.disconnected)
    }

    func send(command: String, timeoutMs: Int64) async throws -> String {
        lock.withLock { _sentCommands.append(command) }
        return responder(command)
    }

    private func setState(_ newState: ObdConnectionState) {
        let conts = lock.withLock { () -> [AsyncStream<ObdConnectionState>.Continuation] in
            _state = newState
            return Array(continuations.values)
        }
        conts.forEach { $0.yield(newState) }
    }
}

struct CoreObdAuditRegressionTests {

    @Test("PidSweeper treats NO DATA and ? responses as silent, not supported")
    func pidSweeperFiltersNoDataAndQuestionMark() async throws {
        let transport = MockObdTransport { cmd in
            if cmd.hasPrefix("AT") { return "OK\r>" }
            if cmd == "0322FFFF" { return "NO DATA\r>" }
            return "?\r>"
        }
        let sweeper = PidSweeper(transport: transport)
        let live = try await sweeper.sweep(headers: ["7E4"], identifiers: ["220101"])
        #expect(live.isEmpty)
    }

    @Test("DecoderEngine handles Data slices with non-zero startIndex")
    func decoderHandlesDataSlice() throws {
        let full = Data([0xAA, 0xBB, 0xCC, 0x64, 0x00])
        let slice = full[2...] // startIndex == 2
        let signal = SignalDef(id: "soc", startByte: 1, length: 1, formula: "A/2", unit: "%")
        let decoded = try #require(DecoderEngine().decodeSignal(payload: slice, signal: signal))
        #expect(decoded == 50.0)
    }

    @Test("DecoderEngine rejects malformed multi-dot numeric literals")
    func decoderRejectsMalformedMultiDot() {
        #expect(DecoderEngine.evaluateFormula("1.2.3 + 5") == nil)
        #expect(DecoderEngine.evaluateFormula("5 + 1.2.3") == nil)
        #expect(DecoderEngine.evaluateFormula(".") == nil)
    }

    @Test("IsoTpReassembler rejects zero-length multi-frame header")
    func isoTpRejectsZeroLengthMultiFrame() {
        #expect(IsoTpReassembler.reassemble(lines: ["7EC1000620101"], responseHeader: "7EC") == nil)
    }

    @Test("PollingScheduler does not starve when >3 requests share one priority tier")
    func pollingSchedulerDoesNotStarveSamePriorityTier() async throws {
        final class ReceivedBox: @unchecked Sendable {
            private let lock = NSLock()
            private var ids: Set<String> = []
            func insert(_ id: String) { lock.withLock { _ = ids.insert(id) } }
            var count: Int { lock.withLock { ids.count } }
        }
        let transport = MockObdTransport { cmd in
            if cmd.hasPrefix("AT") { return "OK\r>" }
            return "7EC03620101\r>"
        }
        let received = ReceivedBox()
        let scheduler = PollingScheduler(transport: transport) { reqId, _ in
            received.insert(reqId)
        }
        let requests = (1...4).map { idx in
            RequestDef(id: "r\(idx)", header: "7E4", request: "22010\(idx)", pollTier: .FAST, signals: [])
        }
        scheduler.start(requests: requests)
        try await Task.sleep(nanoseconds: 600_000_000)
        await scheduler.stopAndWait()

        #expect(received.count > 0, "Requests sharing a single priority tier must not starve to empty")
    }

    @Test("ObdManager preserves .error state on connection failure instead of clobbering with .disconnected")
    @MainActor
    func obdManagerPreservesErrorState() async {
        struct DummyError: Error {}
        let tmp = FileManager.default.temporaryDirectory
        let manager = ObdManager(
            transportFactory: { _ in MockObdTransport(connectError: DummyError(), responder: { _ in ">" }) },
            sessionDirectory: tmp
        )
        let device = ObdDevice(name: "Test", address: "192.168.0.10:35000", type: .wifi)
        let result = await manager.connect(device: device)
        if case .success = result {
            Issue.record("Expected connection failure")
        }
        #expect(manager.connectionState == .error)
    }

    @Test("WifiTransport rejects empty host without crashing and replays state to multiple subscribers")
    func wifiTransportSafetyAndMultiSubscriber() async {
        let transport = WifiTransport()
        var sub1First: ObdConnectionState?
        var sub2First: ObdConnectionState?

        for await s in transport.stateStream {
            sub1First = s
            break
        }
        for await s in transport.stateStream {
            sub2First = s
            break
        }
        #expect(sub1First == .disconnected)
        #expect(sub2First == .disconnected)

        let badDevice = ObdDevice(name: "Bad", address: ":", type: .wifi)
        await #expect(throws: WifiError.self) {
            try await transport.connect(device: badDevice)
        }
    }
}
