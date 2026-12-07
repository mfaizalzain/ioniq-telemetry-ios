import Combine
import CoreDomain
import Foundation

/// In-memory holder for the active trip plan, shared between the phone UI, the
/// drive service and CarPlay.
///
/// Deliberately not persisted: a plan is only meaningful for the drive it was made
/// for, and restoring yesterday's plan on launch would have the replan monitor
/// comparing today's drive against it.
public final class ActivePlanHolderImpl: ActivePlanHolder, @unchecked Sendable {

    private let _activePlan = CurrentValueSubject<TripPlan?, Never>(nil)
    private let _routePoints = CurrentValueSubject<[LatLon], Never>([])
    private let _replanAdvice = CurrentValueSubject<String?, Never>(nil)
    private let _pendingReroute = CurrentValueSubject<TripPlan?, Never>(nil)
    private var pendingReroutePoints: [LatLon] = []
    private let lock = NSLock()
    private let _isNavigating = CurrentValueSubject<Bool, Never>(false)
    private let _occupancyTrackingEnabled = CurrentValueSubject<Bool, Never>(false)

    public var activePlan: AnyPublisher<TripPlan?, Never> { _activePlan.eraseToAnyPublisher() }
    public var routePoints: AnyPublisher<[LatLon], Never> { _routePoints.eraseToAnyPublisher() }
    public var replanAdvice: AnyPublisher<String?, Never> { _replanAdvice.eraseToAnyPublisher() }
    public var pendingReroute: AnyPublisher<TripPlan?, Never> { _pendingReroute.eraseToAnyPublisher() }
    public var isNavigating: AnyPublisher<Bool, Never> { _isNavigating.eraseToAnyPublisher() }
    public var occupancyTrackingEnabled: AnyPublisher<Bool, Never> { _occupancyTrackingEnabled.eraseToAnyPublisher() }

    /// Current values for callers that need a snapshot rather than a subscription.
    public var currentPlan: TripPlan? { _activePlan.value }
    public var currentRoutePoints: [LatLon] { _routePoints.value }
    /// Synchronous access to the navigating flag for ConnectedCarService's
    /// telemetry loop, which runs on @MainActor and needs a snapshot.
    public var currentIsNavigating: Bool { _isNavigating.value }
    /// Synchronous access to the per-drive occupancy opt-in for CarPlay's
    /// occupancy poller, which runs on @MainActor and needs a snapshot.
    public var currentOccupancyTrackingEnabled: Bool { _occupancyTrackingEnabled.value }

    public init() {}

    public func setPlan(_ plan: TripPlan?) {
        lock.withLock {
            pendingReroutePoints = []
            _pendingReroute.value = nil
        }
        _activePlan.value = plan
        // Advice describes the old plan; carrying it over would be a lie about the
        // new one.
        _replanAdvice.value = nil
    }

    public func setRoute(_ points: [LatLon]) {
        _routePoints.value = points
    }

    public func clearPlan() {
        lock.withLock {
            pendingReroutePoints = []
            _pendingReroute.value = nil
        }
        _activePlan.value = nil
        _routePoints.value = []
        _replanAdvice.value = nil
        _isNavigating.value = false
    }

    public func setReplanAdvice(_ message: String?) {
        _replanAdvice.value = message
    }

    public func setIsNavigating(_ value: Bool) {
        _isNavigating.value = value
    }

    public func setOccupancyTrackingEnabled(_ value: Bool) {
        _occupancyTrackingEnabled.value = value
    }

    public func setPendingReroute(_ plan: TripPlan, points: [LatLon]) {
        lock.withLock {
            pendingReroutePoints = points
            _pendingReroute.value = plan
        }
    }

    public func commitPendingReroute() -> TripPlan? {
        let committed: (TripPlan, [LatLon])? = lock.withLock {
            guard let plan = _pendingReroute.value else { return nil }
            let points = pendingReroutePoints
            _pendingReroute.value = nil
            pendingReroutePoints = []
            return (plan, points)
        }
        guard let (plan, points) = committed else { return nil }
        _activePlan.value = plan
        _routePoints.value = points
        _replanAdvice.value = nil
        return plan
    }
}
