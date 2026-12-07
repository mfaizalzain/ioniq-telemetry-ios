import CoreBluetooth
import CoreDomain
import Foundation

/// BLE transport for ELM327 adapters (Vgate iCar Pro, LELink, OBDLink CX, …).
///
/// iOS has no Bluetooth Classic SPP for non-MFi accessories, so BLE GATT is the
/// only Bluetooth path. Adapters expose a write characteristic and a notify
/// characteristic, usually in one of three well-known services (see
/// `knownServiceUUIDs`); clones with custom UUIDs are handled by falling back to
/// the first service that contains a usable write/notify pair.
///
/// `ObdDevice.address` holds the `CBPeripheral.identifier` UUID string. iOS never
/// exposes the hardware MAC, and that identifier is stable per device+app install,
/// so it is what gets persisted for reconnection.
///
/// All CoreBluetooth work happens on a private serial queue. Public methods are
/// async and hop onto it, so callers may invoke them from any context.
///
/// Ported from Android BleTransport.kt.
public final class BleTransport: NSObject, ObdTransport, @unchecked Sendable {

    // MARK: - Errors

    public enum BleError: LocalizedError {
        case bluetoothUnavailable(CBManagerState)
        case invalidDeviceAddress(String)
        case deviceNotFound
        case connectFailed(String)
        case noUsableCharacteristics
        case notConnected
        case disconnected
        case sendTimeout

        public var errorDescription: String? {
            switch self {
            case .bluetoothUnavailable(let s):
                switch s {
                case .poweredOff: return "Bluetooth is turned off."
                case .unauthorized: return "Bluetooth permission was denied for this app."
                case .unsupported: return "This device does not support Bluetooth LE."
                default: return "Bluetooth is unavailable."
                }
            case .invalidDeviceAddress(let a): return "Not a valid adapter identifier: \(a)"
            case .deviceNotFound: return "Adapter not found. Make sure it is powered and in range."
            case .connectFailed(let m): return "Could not connect to the adapter: \(m)"
            case .noUsableCharacteristics: return "Adapter does not expose a usable serial service."
            case .notConnected: return "Not connected to an adapter."
            case .disconnected: return "The adapter disconnected."
            case .sendTimeout: return "The adapter stopped responding."
            }
        }
    }

    // MARK: - Known ELM327 BLE services

    /// Probed in order; anything else falls back to a generic write/notify search.
    nonisolated(unsafe) static let knownServiceUUIDs: [CBUUID] = [
        CBUUID(string: "FFE0"),                                   // HM-10 / Vgate iCar Pro
        CBUUID(string: "FFF0"),                                   // LELink and similar
        CBUUID(string: "18F0"),                                   // OBDLink CX
        CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")    // Nordic UART
    ]

    /// How long to scan for the adapter before giving up.
    private static let discoveryTimeout: TimeInterval = 12
    /// How long to wait for GATT connect + service/characteristic discovery.
    private static let setupTimeout: TimeInterval = 15
    /// How long to wait for Bluetooth to reach `poweredOn` after init.
    private static let powerOnTimeout: TimeInterval = 5

    // MARK: - State

    private let queue = DispatchQueue(label: "com.fmz.ioniqtelemetry.ble", qos: .userInitiated)
    private let lock = NSLock()

    /// All of the following are guarded by `lock`.
    private var _state: ObdConnectionState = .disconnected
    private var stateContinuations: [UUID: AsyncStream<ObdConnectionState>.Continuation] = [:]
    private var responseBuffer = ""
    private var pendingSend: CheckedContinuation<String, any Error>?
    private var pendingSendToken: UUID?
    private var pendingSendTimeoutTask: Task<Void, Never>?
    private var pendingStage: CheckedContinuation<Void, any Error>?
    private var pendingStageToken: UUID?
    private var pendingStageTimeoutTask: Task<Void, Never>?
    private var targetIdentifier: UUID?
    /// The last adapter this transport connected to, so a standing reconnect can
    /// find it again without a scan.
    private var lastIdentifier: UUID?

    private var centralManager: CBCentralManager!

    /// The launch-time manager owner, when one was injected. Its manager is reused
    /// rather than creating a second one, so the open link is the same one iOS
    /// restores after this process was terminated. Optional so the transport still
    /// works standalone (package tests, replay).
    private weak var host: BlePresenceHost?

    private var peripheral: CBPeripheral?
    private var writeCharacteristic: CBCharacteristic?
    private var notifyCharacteristic: CBCharacteristic?
    private var selectedServiceIsKnown = false
    private var pendingServiceCount = 0
    /// True while an untimed `connect` is outstanding. Discovery then has no
    /// continuation to resume — it has to finish the link on its own.
    private var standingReconnect = false
    /// The peripheral a standing reconnect is armed for, retained because
    /// CoreBluetooth drops an untimed request the moment its object is released.
    private var standingPeripheral: CBPeripheral?

    public var state: ObdConnectionState {
        lock.withLock { _state }
    }

    public var stateStream: AsyncStream<ObdConnectionState> {
        AsyncStream { continuation in
            let key = UUID()
            let current: ObdConnectionState = lock.withLock {
                stateContinuations[key] = continuation
                return _state
            }
            continuation.yield(current)
            continuation.onTermination = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { _ = self.stateContinuations.removeValue(forKey: key) }
            }
        }
    }

    // MARK: - Init

    /// - Parameter host: the process-wide `BlePresenceHost`. When supplied, its
    ///   central manager is reused and its delegate routes here while a session is
    ///   live, which is what makes a link restored after termination adoptable.
    public init(host: BlePresenceHost? = nil) {
        self.host = host
        super.init()
        centralManager = host?.central ?? CBCentralManager(delegate: self, queue: queue)
    }

    deinit {
        let conts = lock.withLock { () -> [AsyncStream<ObdConnectionState>.Continuation] in
            let values = Array(stateContinuations.values)
            stateContinuations.removeAll()
            return values
        }
        conts.forEach { $0.finish() }
    }

    // MARK: - ObdTransport

    public func connect(device: ObdDevice) async throws {
        await disconnect()
        // From here until `disconnect()`, the host's manager must report to this
        // transport rather than trying to build a session of its own.
        host?.forward(to: self)
        setState(.connecting)

        do {
            try await waitForPoweredOn()

            guard let identifier = UUID(uuidString: device.address) else {
                throw BleError.invalidDeviceAddress(device.address)
            }

            let target = try await resolvePeripheral(identifier: identifier)
            target.delegate = self
            lock.withLock {
                peripheral = target
                lastIdentifier = identifier
            }

            try await withStageTimeout(
                Self.setupTimeout,
                timeoutError: BleError.connectFailed("Timed out establishing the link.")
            ) {
                self.centralManager.connect(target, options: nil)
            }

            try await withStageTimeout(
                Self.setupTimeout,
                timeoutError: BleError.noUsableCharacteristics
            ) {
                target.discoverServices(nil)
            }

            guard writeCharacteristicSnapshot != nil, let notify = notifyCharacteristicSnapshot else {
                throw BleError.noUsableCharacteristics
            }
            if !notify.isNotifying {
                try await withStageTimeout(
                    Self.setupTimeout,
                    timeoutError: BleError.connectFailed("Timed out enabling adapter notifications.")
                ) {
                    target.setNotifyValue(true, for: notify)
                }
            }

            setState(.connected)
        } catch {
            await disconnect()
            setState(.error)
            throw error
        }
    }

    /// Arms an untimed CoreBluetooth connect for the adapter used last.
    ///
    /// `CBCentralManager.connect` never times out. Handing the request to iOS and
    /// walking away is what makes a parked car recoverable: the app can be
    /// suspended for hours, and the system still completes the connection — and
    /// wakes the app to hand it over — the moment the adapter powers back up.
    ///
    /// The link alone is not a session: `ObdManager` still has to re-run the
    /// ELM327 handshake once `.connected` comes back, which is why this only
    /// restores the GATT layer and reports the state change.
    public func beginStandingReconnect() -> Bool {
        guard centralManager.state == .poweredOn else { return false }
        // A fresh transport (rebuilt after the app was relaunched) has no
        // `lastIdentifier` yet; the host still remembers what it is holding.
        guard let identifier = lock.withLock({ lastIdentifier }) ?? host?.armed,
              let target = centralManager.retrievePeripherals(withIdentifiers: [identifier]).first
        else { return false }

        target.delegate = self
        lock.withLock {
            standingReconnect = true
            standingPeripheral = target
            peripheral = target
            writeCharacteristic = nil
            notifyCharacteristic = nil
            selectedServiceIsKnown = false
            pendingServiceCount = 0
            responseBuffer = ""
        }
        setState(.connecting)
        if let host {
            // Arm through the host so the request outlives this process: the host
            // is the delegate that gets `willRestoreState` after a relaunch.
            host.forward(to: self)
            host.arm(identifier: identifier)
        } else {
            centralManager.connect(target, options: nil)
        }
        return true
    }

    /// Takes over a GATT link that completed without this transport asking for it:
    /// a standing request that finished while the app was suspended, or a link iOS
    /// restored after terminating and relaunching the app.
    ///
    /// The link is only the radio half of a session — `ObdManager` still has to
    /// redo the ELM327 handshake — so this drives discovery and reports
    /// `.connected` through the same standing-reconnect path as a recovered drop.
    ///
    /// - Returns: false when the peripheral is not actually connected any more.
    public func adoptRestoredLink(_ link: BlePresenceHost.AdapterLink) -> Bool {
        guard link.peripheral.state == .connected else { return false }

        host?.forward(to: self)
        link.peripheral.delegate = self
        lock.withLock {
            standingReconnect = true
            standingPeripheral = link.peripheral
            peripheral = link.peripheral
            lastIdentifier = link.identifier
            writeCharacteristic = nil
            notifyCharacteristic = nil
            selectedServiceIsKnown = false
            pendingServiceCount = 0
            responseBuffer = ""
        }
        setState(.connecting)
        link.peripheral.discoverServices(nil)
        return true
    }

    /// Re-issues the untimed connect after a link came back unusable. Cheap, and
    /// it keeps the recovery path in iOS's hands rather than spinning here.
    private func rearmStandingReconnect() {
        let (target, identifier) = lock.withLock { () -> (CBPeripheral?, UUID?) in
            guard standingReconnect else { return (nil, nil) }
            writeCharacteristic = nil
            notifyCharacteristic = nil
            selectedServiceIsKnown = false
            pendingServiceCount = 0
            return (standingPeripheral, standingPeripheral?.identifier ?? lastIdentifier)
        }
        if let target {
            centralManager.cancelPeripheralConnection(target)
        }
        if let host, let identifier {
            host.forward(to: self)
            host.arm(identifier: identifier)
        } else if let target {
            centralManager.connect(target, options: nil)
        }
    }

    /// Drops a pending standing request. Called on explicit disconnect, and after
    /// the link is back, so a stale request cannot resurrect a session the user
    /// deliberately ended.
    private func cancelStandingReconnect() {
        let target = lock.withLock { () -> CBPeripheral? in
            guard standingReconnect else { return nil }
            standingReconnect = false
            let p = standingPeripheral
            standingPeripheral = nil
            return p
        }
        if let target { centralManager.cancelPeripheralConnection(target) }
    }

    public func disconnect() async {
        cancelStandingReconnect()
        // Clear the host's intent too: a request it is still holding would be
        // reissued from `didDisconnectPeripheral` and resurrect a session that is
        // being torn down on purpose.
        host?.stopForwarding()
        host?.disarm()
        let (target, stage, stageTimeout, send, sendTimeout) = lock.withLock {
            () -> (CBPeripheral?, CheckedContinuation<Void, any Error>?, Task<Void, Never>?, CheckedContinuation<String, any Error>?, Task<Void, Never>?) in
            let p = peripheral
            let st = pendingStage
            let stTask = pendingStageTimeoutTask
            let sd = pendingSend
            let sdTask = pendingSendTimeoutTask
            pendingStage = nil
            pendingStageToken = nil
            pendingStageTimeoutTask = nil
            pendingSend = nil
            pendingSendToken = nil
            pendingSendTimeoutTask = nil
            peripheral = nil
            writeCharacteristic = nil
            notifyCharacteristic = nil
            selectedServiceIsKnown = false
            pendingServiceCount = 0
            targetIdentifier = nil
            responseBuffer = ""
            return (p, st, stTask, sd, sdTask)
        }

        stageTimeout?.cancel()
        sendTimeout?.cancel()
        if centralManager.state == .poweredOn {
            centralManager.stopScan()
        }
        if let target {
            if let notify = target.services?.flatMap({ $0.characteristics ?? [] }).first(where: { $0.isNotifying }) {
                target.setNotifyValue(false, for: notify)
            }
            centralManager.cancelPeripheralConnection(target)
        }
        stage?.resume(throwing: BleError.disconnected)
        send?.resume(throwing: BleError.disconnected)

        setState(.disconnected)
    }

    public func send(command: String, timeoutMs: Int64) async throws -> String {
        let (target, characteristic) = lock.withLock { (peripheral, writeCharacteristic) }
        guard let target, let characteristic, target.state == .connected else {
            throw BleError.notConnected
        }

        let writeType: CBCharacteristicWriteType =
            characteristic.properties.contains(.write) ? .withResponse : .withoutResponse
        let step = max(target.maximumWriteValueLength(for: writeType), 1)
        let payload = Data((command + "\r").utf8)
        let clampedTimeoutMs = max(timeoutMs, 0)

        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, any Error>) in
            let token = UUID()
            let alreadyPending = lock.withLock { () -> Bool in
                guard pendingSend == nil else { return true }
                pendingSend = cont
                pendingSendToken = token
                responseBuffer = ""
                return false
            }
            // The scheduler serializes commands; a second concurrent send is a caller bug.
            guard !alreadyPending else {
                cont.resume(throwing: BleError.notConnected)
                return
            }

            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(clampedTimeoutMs) * 1_000_000)
                guard !Task.isCancelled else { return }
                self?.takePendingSend(matching: token)?.resume(throwing: BleError.sendTimeout)
            }
            let installed = lock.withLock { () -> Bool in
                guard pendingSendToken == token else { return false }
                pendingSendTimeoutTask = timeoutTask
                return true
            }
            if !installed {
                timeoutTask.cancel()
                return
            }

            for offset in stride(from: 0, to: payload.count, by: step) {
                let chunk = payload[offset ..< min(offset + step, payload.count)]
                target.writeValue(Data(chunk), for: characteristic, type: writeType)
            }
        }
    }

    // MARK: - Connection helpers

    private var writeCharacteristicSnapshot: CBCharacteristic? { lock.withLock { writeCharacteristic } }
    private var notifyCharacteristicSnapshot: CBCharacteristic? { lock.withLock { notifyCharacteristic } }

    private func waitForPoweredOn() async throws {
        let deadline = Date().addingTimeInterval(Self.powerOnTimeout)
        while Date() < deadline {
            switch centralManager.state {
            case .poweredOn: return
            case .unknown, .resetting: try await Task.sleep(nanoseconds: 200_000_000)
            default: throw BleError.bluetoothUnavailable(centralManager.state)
            }
        }
        throw BleError.bluetoothUnavailable(centralManager.state)
    }

    /// Returns a already-known peripheral if iOS still has it cached, otherwise
    /// scans until one with a matching identifier shows up.
    private func resolvePeripheral(identifier: UUID) async throws -> CBPeripheral {
        if let known = centralManager.retrievePeripherals(withIdentifiers: [identifier]).first {
            return known
        }

        lock.withLock { targetIdentifier = identifier }
        defer {
            if centralManager.state == .poweredOn {
                centralManager.stopScan()
            }
            lock.withLock { targetIdentifier = nil }
        }

        try await withStageTimeout(Self.discoveryTimeout, timeoutError: BleError.deviceNotFound) {
            // Nil services: ELM327 clones frequently omit their service UUIDs
            // from the advertisement packet, so filtering by UUID misses them.
            self.centralManager.scanForPeripherals(withServices: nil, options: nil)
        }

        guard let found = lock.withLock({ peripheral }) else { throw BleError.deviceNotFound }
        return found
    }

    /// Runs `action` and suspends until a delegate callback resumes the stage
    /// continuation, or the timeout elapses. `timeoutError` is what the caller will
    /// see — a discovery timeout is not "adapter not found", so the stage names its
    /// own failure instead of every timeout collapsing to deviceNotFound.
    private func withStageTimeout(
        _ seconds: TimeInterval,
        timeoutError: Error,
        _ action: @escaping () -> Void
    ) async throws {
        let clampedSeconds = max(seconds, 0)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, any Error>) in
            let token = UUID()
            let previousTimeout = lock.withLock { () -> Task<Void, Never>? in
                let oldTask = pendingStageTimeoutTask
                pendingStage = cont
                pendingStageToken = token
                pendingStageTimeoutTask = nil
                return oldTask
            }
            previousTimeout?.cancel()

            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(clampedSeconds * 1_000_000_000))
                guard !Task.isCancelled else { return }
                self?.takePendingStage(matching: token)?.resume(throwing: timeoutError)
            }
            let installed = lock.withLock { () -> Bool in
                guard pendingStageToken == token else { return false }
                pendingStageTimeoutTask = timeoutTask
                return true
            }
            if !installed {
                timeoutTask.cancel()
                return
            }
            action()
        }
    }

    private func takePendingStage(matching token: UUID? = nil) -> CheckedContinuation<Void, any Error>? {
        let (cont, timeoutTask) = lock.withLock { () -> (CheckedContinuation<Void, any Error>?, Task<Void, Never>?) in
            if let token, pendingStageToken != token { return (nil, nil) }
            let c = pendingStage
            let t = pendingStageTimeoutTask
            pendingStage = nil
            pendingStageToken = nil
            pendingStageTimeoutTask = nil
            return (c, t)
        }
        timeoutTask?.cancel()
        return cont
    }

    private func takePendingSend(matching token: UUID? = nil) -> CheckedContinuation<String, any Error>? {
        let (cont, timeoutTask) = lock.withLock { () -> (CheckedContinuation<String, any Error>?, Task<Void, Never>?) in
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

    private func setState(_ newState: ObdConnectionState) {
        let conts = lock.withLock { () -> [AsyncStream<ObdConnectionState>.Continuation] in
            guard _state != newState else { return [] }
            _state = newState
            return Array(stateContinuations.values)
        }
        conts.forEach { $0.yield(newState) }
    }
}

// MARK: - CBCentralManagerDelegate

extension BleTransport: CBCentralManagerDelegate {

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state != .poweredOn else { return }
        // Radio went away underneath us — tear down so ObdManager can react.
        takePendingStage()?.resume(throwing: BleError.bluetoothUnavailable(central.state))
        takePendingSend()?.resume(throwing: BleError.disconnected)
        setState(.error)
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let matched = lock.withLock { () -> Bool in
            guard let target = targetIdentifier, peripheral.identifier == target else { return false }
            self.peripheral = peripheral
            return true
        }
        guard matched else { return }
        central.stopScan()
        takePendingStage()?.resume()
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.delegate = self
        let standing = lock.withLock { () -> Bool in
            self.peripheral = peripheral
            return standingReconnect
        }
        // A standing reconnect has no `connect(device:)` call waiting on it — the
        // link came back on iOS's schedule, possibly while the app was suspended,
        // so discovery has to be driven from here.
        guard standing else {
            takePendingStage()?.resume()
            return
        }
        peripheral.discoverServices(nil)
    }

    public func centralManager(
        _ central: CBCentralManager,
        didFailToConnect peripheral: CBPeripheral,
        error: Error?
    ) {
        if lock.withLock({ standingReconnect }) {
            rearmStandingReconnect()
            return
        }
        takePendingStage()?.resume(throwing: BleError.connectFailed(error?.localizedDescription ?? "unknown"))
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDisconnectPeripheral peripheral: CBPeripheral,
        error: Error?
    ) {
        enum DisconnectAction { case ignore, standing, dropped }
        let action = lock.withLock { () -> DisconnectAction in
            let matchesActive = self.peripheral?.identifier == peripheral.identifier
            let matchesStanding = self.standingPeripheral?.identifier == peripheral.identifier
            guard matchesActive || matchesStanding else { return .ignore }

            writeCharacteristic = nil
            notifyCharacteristic = nil
            selectedServiceIsKnown = false
            pendingServiceCount = 0
            responseBuffer = ""
            if standingReconnect {
                return .standing
            }
            self.peripheral = nil
            return .dropped
        }
        guard action != .ignore else { return }

        takePendingStage()?.resume(throwing: BleError.disconnected)
        takePendingSend()?.resume(throwing: BleError.disconnected)
        // Mid-rearm: the state is already `.connecting` and the request is still
        // outstanding, so reporting a drop here would have ObdManager tear down a
        // recovery that is working.
        guard action == .dropped else { return }
        setState(error == nil ? .disconnected : .error)
    }
}

// MARK: - CBPeripheralDelegate

extension BleTransport: CBPeripheralDelegate {

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let services = error == nil ? (peripheral.services ?? []) : []
        guard !services.isEmpty else {
            if lock.withLock({ standingReconnect }) {
                // Connected but useless. Drop the link and re-arm rather than
                // sitting on a peripheral that will never yield a serial service.
                rearmStandingReconnect()
                return
            }
            let failure = error.map { BleError.connectFailed($0.localizedDescription) }
                ?? BleError.noUsableCharacteristics
            takePendingStage()?.resume(throwing: failure)
            return
        }
        // Probe every service and pick the best write/notify pair once they have
        // all reported back — a known ELM327 service wins over a generic one.
        lock.withLock { pendingServiceCount = services.count }
        services.forEach { peripheral.discoverCharacteristics(nil, for: $0) }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didDiscoverCharacteristicsFor service: CBService,
        error: Error?
    ) {
        let characteristics = error == nil ? (service.characteristics ?? []) : []
        let write = characteristics.first {
            $0.properties.contains(.write) || $0.properties.contains(.writeWithoutResponse)
        }
        let notify = characteristics.first {
            $0.properties.contains(.notify) || $0.properties.contains(.indicate)
        }
        let isKnown = Self.knownServiceUUIDs.contains(service.uuid)

        enum Outcome { case pending, ready, noneUsable }
        var outcome = Outcome.pending
        var standing = false
        var notifyTarget: CBCharacteristic?

        let (stage, stageTimeout) = lock.withLock { () -> (CheckedContinuation<Void, any Error>?, Task<Void, Never>?) in
            if let write, let notify, writeCharacteristic == nil || (isKnown && !selectedServiceIsKnown) {
                writeCharacteristic = write
                notifyCharacteristic = notify
                selectedServiceIsKnown = isKnown
            }
            pendingServiceCount = max(pendingServiceCount - 1, 0)
            guard pendingServiceCount == 0 else { return (nil, nil) }

            standing = standingReconnect
            outcome = writeCharacteristic == nil ? .noneUsable : .ready
            notifyTarget = notifyCharacteristic
            guard let c = pendingStage else { return (nil, nil) }
            let t = pendingStageTimeoutTask
            pendingStage = nil
            pendingStageToken = nil
            pendingStageTimeoutTask = nil
            return (c, t)
        }
        stageTimeout?.cancel()

        // Standing reconnects finish the handshake here: there is no `connect`
        // call to hand the result back to, so enable notifications and wait for
        // `didUpdateNotificationStateFor` before emitting `.connected`.
        if standing {
            guard outcome == .ready, let notifyTarget else {
                rearmStandingReconnect()
                return
            }
            if notifyTarget.isNotifying {
                lock.withLock {
                    standingReconnect = false
                    standingPeripheral = nil
                }
                setState(.connected)
            } else {
                peripheral.setNotifyValue(true, for: notifyTarget)
            }
            return
        }

        switch outcome {
        case .pending: break
        case .ready: stage?.resume()
        case .noneUsable: stage?.resume(throwing: BleError.noUsableCharacteristics)
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateNotificationStateFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        let (matches, isStanding) = lock.withLock { () -> (Bool, Bool) in
            guard characteristic.uuid == notifyCharacteristic?.uuid else { return (false, false) }
            return (true, standingReconnect)
        }
        guard matches else { return }

        if isStanding {
            guard error == nil, characteristic.isNotifying else {
                rearmStandingReconnect()
                return
            }
            lock.withLock {
                standingReconnect = false
                standingPeripheral = nil
            }
            setState(.connected)
            return
        }

        if let error {
            takePendingStage()?.resume(throwing: BleError.connectFailed(error.localizedDescription))
        } else if !characteristic.isNotifying {
            takePendingStage()?.resume(throwing: BleError.noUsableCharacteristics)
        } else {
            takePendingStage()?.resume()
        }
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didUpdateValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard error == nil, let value = characteristic.value,
              let text = String(data: value, encoding: .ascii) else { return }

        let complete = lock.withLock { () -> String? in
            guard pendingSend != nil else { return nil }
            responseBuffer.append(text)
            guard responseBuffer.contains(ELM_PROMPT) else { return nil }
            let full = responseBuffer
            responseBuffer = ""
            return full
        }
        guard let complete else { return }
        takePendingSend()?.resume(returning: complete)
    }

    public func peripheral(
        _ peripheral: CBPeripheral,
        didWriteValueFor characteristic: CBCharacteristic,
        error: Error?
    ) {
        guard let error else { return }
        takePendingSend()?.resume(throwing: error)
    }
}
