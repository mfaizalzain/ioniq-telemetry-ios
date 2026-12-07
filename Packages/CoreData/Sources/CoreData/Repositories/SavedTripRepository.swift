import Foundation
import SwiftData

/// A place chosen for a saved trip — name plus coordinates.
public struct SavedPlaceDef: Codable, Sendable, Equatable {
    public let name: String
    public let lat: Double
    public let lon: Double

    public init(name: String, lat: Double, lon: Double) {
        self.name = name
        self.lat = lat
        self.lon = lon
    }
}

/// The reusable definition of a trip: endpoints, stopovers, and target arrival buffer.
public struct SavedTripDef: Codable, Sendable, Equatable {
    public let origin: SavedPlaceDef
    public let destination: SavedPlaceDef
    public let waypoints: [SavedPlaceDef]
    public let arrivalSocTarget: Float

    public init(
        origin: SavedPlaceDef,
        destination: SavedPlaceDef,
        waypoints: [SavedPlaceDef] = [],
        arrivalSocTarget: Float = 20
    ) {
        self.origin = origin
        self.destination = destination
        self.waypoints = waypoints
        self.arrivalSocTarget = arrivalSocTarget
    }
}

/// A named, persisted SavedTripDef.
public struct SavedTrip: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let def: SavedTripDef
    public let createdAt: Date

    public init(id: String, name: String, def: SavedTripDef, createdAt: Date) {
        self.id = id
        self.name = name
        self.def = def
        self.createdAt = createdAt
    }
}

/// Repository for saved trips — simple CRUD with SwiftData.
public final class SavedTripRepository: @unchecked Sendable {
    private let modelContext: ModelContext
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    public func all() throws -> [SavedTrip] {
        let descriptor = FetchDescriptor<SavedTripEntity>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        let entities = try modelContext.fetch(descriptor)
        return entities.compactMap { entity in
            guard let data = entity.planJson.data(using: .utf8),
                  let def = try? decoder.decode(SavedTripDef.self, from: data)
            else { return nil }
            return SavedTrip(id: entity.id, name: entity.name, def: def, createdAt: entity.createdAt)
        }
    }

    /// Saves a favorite trip route plan. Deduplicates by id, exact name match, or
    /// matching origin, destination, and waypoint coordinates, updating in place.
    @discardableResult
    public func save(name: String, def: SavedTripDef, id: String? = nil) throws -> String {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let descriptor = FetchDescriptor<SavedTripEntity>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        let existingEntities = try modelContext.fetch(descriptor)

        let matchEntity: SavedTripEntity? = {
            if let id, let byId = existingEntities.first(where: { $0.id == id }) {
                return byId
            }
            return existingEntities.first { entity in
                if entity.name.caseInsensitiveCompare(trimmedName) == .orderedSame {
                    return true
                }
                guard let data = entity.planJson.data(using: .utf8),
                      let existingDef = try? decoder.decode(SavedTripDef.self, from: data)
                else { return false }
                return Self.sameRoute(existingDef, def)
            }
        }()

        let jsonData = try encoder.encode(def)
        let jsonString = String(data: jsonData, encoding: .utf8) ?? "{}"

        if let matchEntity {
            matchEntity.name = trimmedName
            matchEntity.planJson = jsonString
            try modelContext.save()
            return matchEntity.id
        }

        let targetId = id ?? UUID().uuidString
        let entity = SavedTripEntity(
            id: targetId,
            name: trimmedName,
            planJson: jsonString,
            createdAt: Date()
        )
        modelContext.insert(entity)
        try modelContext.save()
        return targetId
    }

    private static func samePlace(_ a: SavedPlaceDef, _ b: SavedPlaceDef) -> Bool {
        abs(a.lat - b.lat) < 0.0001 && abs(a.lon - b.lon) < 0.0001
    }

    private static func sameRoute(_ a: SavedTripDef, _ b: SavedTripDef) -> Bool {
        guard samePlace(a.origin, b.origin),
              samePlace(a.destination, b.destination),
              a.waypoints.count == b.waypoints.count
        else { return false }
        return zip(a.waypoints, b.waypoints).allSatisfy { samePlace($0, $1) }
    }

    /// Renames every endpoint or waypoint sitting at `lat`/`lon` across all saved trips,
    /// so renaming a saved place stays visible in the trips that use it. The trips' own
    /// names are user-chosen and are left alone. Returns the number of trips changed.
    @discardableResult
    public func renamePlace(lat: Double, lon: Double, to newName: String) throws -> Int {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return 0 }

        func renamed(_ place: SavedPlaceDef) -> SavedPlaceDef {
            guard abs(place.lat - lat) < 0.0001, abs(place.lon - lon) < 0.0001 else { return place }
            return SavedPlaceDef(name: trimmed, lat: place.lat, lon: place.lon)
        }

        var updated = 0
        for entity in try modelContext.fetch(FetchDescriptor<SavedTripEntity>()) {
            guard let data = entity.planJson.data(using: .utf8),
                  let def = try? decoder.decode(SavedTripDef.self, from: data)
            else { continue }

            let newDef = SavedTripDef(
                origin: renamed(def.origin),
                destination: renamed(def.destination),
                waypoints: def.waypoints.map { renamed($0) },
                arrivalSocTarget: def.arrivalSocTarget
            )
            guard newDef != def else { continue }

            let jsonData = try encoder.encode(newDef)
            entity.planJson = String(data: jsonData, encoding: .utf8) ?? entity.planJson
            updated += 1
        }

        if updated > 0 { try modelContext.save() }
        return updated
    }

    public func delete(id: String) throws {
        let descriptor = FetchDescriptor<SavedTripEntity>(predicate: #Predicate { $0.id == id })
        if let entity = try modelContext.fetch(descriptor).first {
            modelContext.delete(entity)
            try modelContext.save()
        }
    }
}
