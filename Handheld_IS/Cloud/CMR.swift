import Foundation
import CoreLocation

/// A granule (one flight-line scene) found in NASA's Common Metadata Repository.
nonisolated struct Granule: Codable, Sendable, Hashable {
    let id: String                  // e.g. "AV520250602t190332_005"
    let sensor: String              // "AVIRIS-3" / "AVIRIS-5"
    let start: Date
    let dataURL: URL                // protected *_RFL_ORT.nc
    let browseURL: URL?             // public *_RFL_ORT_BROWSE.jpg, same grid as the data
    let footprint: [[Double]]       // [lat, lon] polygon

    var label: String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm'Z'"
        f.timeZone = TimeZone(identifier: "UTC")
        return "\(sensor) · \(f.string(from: start)) · \(id.suffix(3))"
    }

    func contains(lat: Double, lon: Double) -> Bool {
        var inside = false
        var j = footprint.count - 1
        for i in footprint.indices {
            let (yi, xi, yj, xj) = (footprint[i][0], footprint[i][1], footprint[j][0], footprint[j][1])
            if (yi > lat) != (yj > lat), lon < (xj - xi) * (lat - yi) / (yj - yi) + xi { inside.toggle() }
            j = i
        }
        return inside
    }

    var centroid: (lat: Double, lon: Double) {
        let n = Double(max(footprint.count, 1))
        return (footprint.map { $0[0] }.reduce(0, +) / n, footprint.map { $0[1] }.reduce(0, +) / n)
    }
}

nonisolated enum CMR {
    static let collections = ["AV3_L2A_RFL_2357": "AVIRIS-3", "AV5_L2A_RFL_2484": "AVIRIS-5"]

    /// Scenes whose footprint intersects a box of `radiusM` around a point (no login needed), newest first.
    static func search(lat: Double, lon: Double, radiusM: Double = 0) async throws -> [Granule] {
        var c = URLComponents(string: "https://cmr.earthdata.nasa.gov/search/granules.umm_json")!
        var q = collections.keys.sorted().map { URLQueryItem(name: "short_name", value: $0) }
        if radiusM > 0 {
            let dLat = radiusM / 111_000, dLon = radiusM / (111_000 * max(cos(lat * .pi / 180), 0.01))
            q.append(URLQueryItem(name: "bounding_box", value: "\(lon - dLon),\(lat - dLat),\(lon + dLon),\(lat + dLat)"))
        } else {
            q.append(URLQueryItem(name: "point", value: "\(lon),\(lat)"))
        }
        q += [URLQueryItem(name: "page_size", value: "100"), URLQueryItem(name: "sort_key", value: "-start_date")]
        c.queryItems = q
        let (d, r) = try await Earthdata.shared.session.data(from: c.url!)
        let code = (r as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { throw CloudError.http(code, "CMR search") }
        let resp = try JSONDecoder().decode(Response.self, from: d)
        return resp.items.compactMap(Self.granule)
    }

    private static func granule(_ it: Response.Item) -> Granule? {
        let u = it.umm
        guard let sensor = collections[u.CollectionReference?.ShortName ?? ""] ?? sensorFromName(u.GranuleUR),
              let data = u.RelatedUrls.first(where: { $0.URL.hasPrefix("https://") && $0.URL.hasSuffix("_RFL_ORT.nc") })
                .flatMap({ URL(string: $0.URL) }),
              let begin = u.TemporalExtent?.RangeDateTime?.BeginningDateTime,
              let start = ISO8601DateFormatter().date(from: begin) else { return nil }
        let browse = u.RelatedUrls.first { $0.URL.hasPrefix("https://") && $0.URL.hasSuffix("_RFL_ORT_BROWSE.jpg") }
            .flatMap { URL(string: $0.URL) }
        let pts = u.SpatialExtent?.HorizontalSpatialDomain?.Geometry?.GPolygons?.first?.Boundary.Points ?? []
        let id = u.GranuleUR.replacingOccurrences(of: "_L2A_RFL_1", with: "")
        return Granule(id: id, sensor: sensor, start: start, dataURL: data, browseURL: browse,
                       footprint: pts.map { [$0.Latitude, $0.Longitude] })
    }

    private static func sensorFromName(_ n: String) -> String? {
        n.hasPrefix("AV3") ? "AVIRIS-3" : n.hasPrefix("AV5") ? "AVIRIS-5" : nil
    }

    private struct Response: Decodable {
        struct Item: Decodable { let umm: UMM }
        struct UMM: Decodable {
            struct Ref: Decodable { let ShortName: String? }
            struct Link: Decodable { let URL: String }
            struct Temporal: Decodable { struct R: Decodable { let BeginningDateTime: String? }; let RangeDateTime: R? }
            struct Spatial: Decodable {
                struct H: Decodable {
                    struct G: Decodable {
                        struct P: Decodable {
                            struct B: Decodable { struct Pt: Decodable { let Longitude: Double; let Latitude: Double }; let Points: [Pt] }
                            let Boundary: B
                        }
                        let GPolygons: [P]?
                    }
                    let Geometry: G?
                }
                let HorizontalSpatialDomain: H?
            }
            let GranuleUR: String
            let CollectionReference: Ref?
            let RelatedUrls: [Link]
            let TemporalExtent: Temporal?
            let SpatialExtent: Spatial?
        }
        let items: [Item]
    }
}
