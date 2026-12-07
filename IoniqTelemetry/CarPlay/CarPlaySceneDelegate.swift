@preconcurrency import CarPlay
import CoreDomain

/// CarPlay scene entry point.
///
/// Reads `AppServices.shared` rather than building its own stack: the phone app
/// and the car must share one adapter connection, and a second `ObdManager` would
/// fight the first for the same BLE peripheral.
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate {

    private var coordinator: CarPlayCoordinator?
    private var initTask: Task<Void, Never>?
    private var isDisconnected = false

    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene,
        didConnect interfaceController: CPInterfaceController
    ) {
        isDisconnected = false
        initTask?.cancel()
        coordinator?.stop()

        let services = AppServices.shared
        // Install the root template synchronously so CarPlay never times out
        // waiting on StoreKit or BLE auto-connect.
        let coordinator = CarPlayCoordinator(
            interfaceController: interfaceController,
            services: services
        )
        self.coordinator = coordinator
        coordinator.start()
        CarPlayConnectionMonitor.shared.setConnected(true)

        initTask = Task { [weak self] in
            await services.initialize()
            guard !Task.isCancelled, let self, !self.isDisconnected else { return }
            self.coordinator?.refreshAfterInitialize()
        }
    }

    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene,
        didDisconnectInterfaceController interfaceController: CPInterfaceController
    ) {
        isDisconnected = true
        initTask?.cancel()
        initTask = nil
        coordinator?.stop()
        coordinator = nil
        CarPlayConnectionMonitor.shared.setConnected(false)
    }
}
