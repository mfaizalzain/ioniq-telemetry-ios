import Foundation
import SwiftData
import CoreDomain

/// Repository for saved places — simple CRUD with SwiftData.
public final class SavedPlaceRepository: @unchecked Sendable {
    private let modelContext: ModelContext

    public init(modelContext: ModelContext) {
        self.modelContext = modelContext
    }

    public func all() throws -> [SavedPlaceEntity] {
        let descriptor = FetchDescriptor<SavedPlaceEntity>(sortBy: [SortDescriptor(\.createdAt, order: .reverse)])
        return try modelContext.fetch(descriptor)
    }

    /// Saves a favorite place location. Deduplicates by id, coordinates (within 0.0001 deg ~ 11m),
    /// or exact name match, updating the existing row in place rather than inserting duplicates.
    @discardableResult
    public func savePlace(
        name: String,
        lat: Double,
        lon: Double,
        category: String = "CUSTOM",
        id: String? = nil
    ) throws -> String {
        let trimmedName = name.trimmingCharacters(in: .whitespaces)
        let existing = try all()
        let match = (id.flatMap { targetId in existing.first { $0.id == targetId } })
            ?? existing.first {
                (abs($0.lat - lat) < 0.0001 && abs($0.lon - lon) < 0.0001) ||
                $0.name.caseInsensitiveCompare(trimmedName) == .orderedSame
            }

        if let match {
            match.name = trimmedName
            match.category = category
            match.lat = lat
            match.lon = lon
            try modelContext.save()
            return match.id
        }

        let targetId = id ?? UUID().uuidString
        let entity = SavedPlaceEntity(
            id: targetId,
            name: trimmedName,
            category: category,
            lat: lat,
            lon: lon,
            createdAt: Date()
        )
        modelContext.insert(entity)
        try modelContext.save()
        return targetId
    }

    /// Renames an existing place in place, keeping its id and coordinates.
    public func rename(id: String, to newName: String) throws {
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        let descriptor = FetchDescriptor<SavedPlaceEntity>(predicate: #Predicate { $0.id == id })
        if let entity = try modelContext.fetch(descriptor).first {
            entity.name = trimmed
            try modelContext.save()
        }
    }

    public func deletePlace(id: String) throws {
        let descriptor = FetchDescriptor<SavedPlaceEntity>(predicate: #Predicate { $0.id == id })
        if let entity = try modelContext.fetch(descriptor).first {
            modelContext.delete(entity)
            try modelContext.save()
        }
    }

    public func deleteByCoordinates(lat: Double, lon: Double) throws {
        let all = try self.all()
        if let match = all.first(where: { abs($0.lat - lat) < 0.0001 && abs($0.lon - lon) < 0.0001 }) {
            modelContext.delete(match)
            try modelContext.save()
        }
    }

    public func toggleFavorite(
        name: String,
        location: LatLon,
        category: String = "CUSTOM"
    ) throws {
        let existing = try all()
        if let match = existing.first(where: { abs($0.lat - location.lat) < 0.0001 && abs($0.lon - location.lon) < 0.0001 }) {
            modelContext.delete(match)
            try modelContext.save()
        } else {
            try savePlace(name: name, lat: location.lat, lon: location.lon, category: category)
        }
    }
}
