import Foundation

/// Minimal geohash encoder for the charger cache index (precision 6 ≈ 1.2 km cells).
public enum Geohash {
    private static let base32 = Array("0123456789bcdefghjkmnpqrstuvwxyz")

    /// Encode a latitude/longitude pair to a geohash string of the given precision.
    public static func encode(lat: Double, lon: Double, precision: Int = 6) -> String {
        var latLo = -90.0, latHi = 90.0
        var lonLo = -180.0, lonHi = 180.0
        var result = ""
        var isEven = true
        var bit = 0
        var ch = 0

        while result.count < precision {
            if isEven {
                let mid = (lonLo + lonHi) / 2
                if lon >= mid { ch = (ch << 1) | 1; lonLo = mid }
                else { ch = ch << 1; lonHi = mid }
            } else {
                let mid = (latLo + latHi) / 2
                if lat >= mid { ch = (ch << 1) | 1; latLo = mid }
                else { ch = ch << 1; latHi = mid }
            }
            isEven.toggle()
            bit += 1
            if bit == 5 {
                result.append(base32[ch])
                bit = 0
                ch = 0
            }
        }
        return result
    }

    /// Geohash prefixes covering a bounding box, for prefix-indexed cache queries.
    public static func coveringPrefixes(
        minLat: Double, minLon: Double, maxLat: Double, maxLon: Double, precision: Int = 4
    ) -> Set<String> {
        guard precision > 0, minLat <= maxLat, minLon <= maxLon else { return [] }
        let latBits = (5 * precision) / 2
        let lonBits = (5 * precision + 1) / 2
        let halfLatCell = (180.0 / pow(2.0, Double(latBits))) / 2.0
        let halfLonCell = (360.0 / pow(2.0, Double(lonBits))) / 2.0
        let latStep = min(max(maxLat - minLat, 0.01) / 8.0, halfLatCell)
        let lonStep = min(max(maxLon - minLon, 0.01) / 8.0, halfLonCell)

        func samples(from lo: Double, to hi: Double, step: Double) -> [Double] {
            guard hi > lo else { return [lo] }
            var values: [Double] = []
            var v = lo
            while v < hi {
                values.append(v)
                v += step
            }
            values.append(hi)
            return values
        }

        let lats = samples(from: minLat, to: maxLat, step: latStep)
        let lons = samples(from: minLon, to: maxLon, step: lonStep)

        var out = Set<String>()
        for lat in lats {
            for lon in lons {
                out.insert(encode(lat: lat, lon: lon, precision: precision))
            }
        }
        return out
    }
}
