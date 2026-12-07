import Combine
import CoreDomain
import Testing
@testable import CorePersistence

struct ActivePlanHolderTests {

    @Test("isNavigating defaults to false")
    func defaultsToFalse() {
        let holder = ActivePlanHolderImpl()
        #expect(holder.currentIsNavigating == false)
    }

    @Test("setIsNavigating(true) sets flag")
    func setIsNavigatingTrue() {
        let holder = ActivePlanHolderImpl()
        holder.setIsNavigating(true)
        #expect(holder.currentIsNavigating == true)
    }

    @Test("setIsNavigating(false) clears flag after being set")
    func setIsNavigatingFalse() {
        let holder = ActivePlanHolderImpl()
        holder.setIsNavigating(true)
        holder.setIsNavigating(false)
        #expect(holder.currentIsNavigating == false)
    }

    @Test("clearPlan resets isNavigating to false")
    func clearPlanResets() {
        let holder = ActivePlanHolderImpl()
        holder.setIsNavigating(true)
        holder.clearPlan()
        #expect(holder.currentIsNavigating == false)
    }

    @Test("publisher emits correct values")
    func publisherEmitsValues() {
        let holder = ActivePlanHolderImpl()
        var values: [Bool] = []
        let cancellable = holder.isNavigating
            .sink { values.append($0) }

        holder.setIsNavigating(true)
        holder.setIsNavigating(false)
        holder.setIsNavigating(true)

        #expect(values == [false, true, false, true])
        _ = cancellable
    }

    @Test("setPlan clears pending reroute and commitPendingReroute is atomic")
    func pendingRerouteLifecycle() {
        let holder = ActivePlanHolderImpl()
        let origin = LatLon(lat: 3.0, lon: 101.0)
        let destination = LatLon(lat: 4.0, lon: 101.5)
        let planA = TripPlan(
            origin: origin,
            destination: destination,
            totalDistanceKm: 100,
            totalDriveMinutes: 60,
            arrivalSoc: 50
        )
        let planB = TripPlan(
            origin: origin,
            destination: destination,
            totalDistanceKm: 120,
            totalDriveMinutes: 75,
            totalChargeMinutes: 10,
            arrivalSoc: 40
        )
        let pts = [origin, destination]

        holder.setPendingReroute(planB, points: pts)
        holder.setPlan(planA)
        #expect(holder.commitPendingReroute() == nil)
        #expect(holder.currentRoutePoints.isEmpty)

        holder.setPendingReroute(planB, points: pts)
        let committed = holder.commitPendingReroute()
        #expect(committed == planB)
        #expect(holder.currentPlan == planB)
        #expect(holder.currentRoutePoints == pts)
        #expect(holder.commitPendingReroute() == nil)
    }
}
