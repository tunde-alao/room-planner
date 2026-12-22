import Foundation
import RoomPlan
import simd
import Vision

/// Compact, LLM-friendly version of the RoomPlan scan.
/// All positions are meters in a floor-plan frame whose origin is the
/// room's minimum x/z corner, so every coordinate is positive.
/// Headings are degrees, atan2(x, z), the same convention as the photo headings.
struct RoomModel: Codable {
    struct Wall: Codable {
        let index: Int
        let length_m: Double
        let height_m: Double
        let center_m: [Double]      // [x, z]
        let facing_deg: Double      // direction of the wall's normal
    }
    struct Opening: Codable {
        let name: String            // "window 1": how photos refer to it
        let type: String            // door, window, opening
        let width_m: Double
        let height_m: Double
        let sill_height_m: Double   // distance from floor to the bottom edge
        let on_wall: Int?           // nearest wall index
        let center_m: [Double]
    }
    struct Item: Codable {
        let type: String            // sofa, bed, table, storage, ...
        let size_m: [Double]        // [width, height, depth]
        let center_m: [Double]
        let facing_deg: Double
    }
    struct Photo: Codable {
        let photo_number: Int       // 1-based, matches the order photos are sent
        let camera_m: [Double]
        let heading_deg: Double
        // What the photo shows, from projecting the scan into its camera (nil if unknown):
        let pitch_deg: Double?      // camera tilt; negative looks down
        let floor_pct: Int?         // share of the frame showing floor
        let ceiling_pct: Int?       // share of the frame showing ceiling
        let view_depth_m: Double?   // distance to the wall straight ahead
        let whole_in_view: [String]?    // openings wholly in view (walls considered, furniture not)
        let partly_in_view: [String]?   // cut by the frame edge or partly behind a wall
    }

    let room_type: String?
    let footprint_m: [Double]       // [length, width] along the walls (bounding box in the room-aligned frame)
    let approx_floor_area_m2: Double  // from the wall outline (handles L-shaped rooms)
    let ceiling_height_m: Double
    let walls: [Wall]
    let openings: [Opening]
    let objects: [Item]
    let photos: [Photo]

    /// Not sent to Claude: per-photo opening outlines, for a debug overlay.
    var photoOutlines: [[PhotoOutline]] = []

    private enum CodingKeys: String, CodingKey {
        case room_type, footprint_m, approx_floor_area_m2, ceiling_height_m, walls, openings, objects, photos
    }

    // MARK: - Build from a scan

    init(room: CapturedRoom, photos scanPhotos: [ScanPhoto]) {
        // Work in a room-aligned frame: x runs along the longest wall. RoomPlan's world axes are
        // arbitrary, so a bounding box in them overstates rotated rooms (a 38° turn nearly doubled the area).
        var floorY = Float.greatestFiniteMagnitude
        var rawSegments: [(SIMD2<Float>, SIMD2<Float>)] = []
        var longestAxis = SIMD2<Float>(1, 0), longest: Float = 0
        for wall in room.walls {
            let t = wall.transform
            let c = SIMD2(t.columns.3.x, t.columns.3.z)
            let axis = simd_normalize(SIMD2(t.columns.0.x, t.columns.0.z))
            let half = wall.dimensions.x / 2
            rawSegments.append((c - axis * half, c + axis * half))
            if wall.dimensions.x > longest { longest = wall.dimensions.x; longestAxis = axis }
            floorY = min(floorY, t.columns.3.y - wall.dimensions.y / 2)
        }
        if floorY == .greatestFiniteMagnitude { floorY = 0 }

        let theta = atan2(longestAxis.y, longestAxis.x)
        let cosT = cos(theta), sinT = sin(theta)
        func rotate(_ p: SIMD2<Float>) -> SIMD2<Float> {    // world x/z -> room-aligned
            SIMD2(p.x * cosT + p.y * sinT, -p.x * sinT + p.y * cosT)
        }
        let segments = rawSegments.map { (rotate($0.0), rotate($0.1)) }
        var corners = segments.flatMap { [$0.0, $0.1] }
        if corners.isEmpty {   // no walls detected; fall back to objects
            corners = room.objects.map { rotate(SIMD2($0.transform.columns.3.x, $0.transform.columns.3.z)) }
        }
        let minX = corners.map(\.x).min() ?? 0, maxX = corners.map(\.x).max() ?? 0
        let minZ = corners.map(\.y).min() ?? 0, maxZ = corners.map(\.y).max() ?? 0

        func local(_ p: SIMD2<Float>) -> [Double] { let q = rotate(p); return [r(q.x - minX), r(q.y - minZ)] }
        func local(_ t: simd_float4x4) -> [Double] { local(SIMD2(t.columns.3.x, t.columns.3.z)) }
        func heading(_ direction: SIMD2<Float>) -> Double {   // direction in world x/z
            let d = rotate(direction)
            return Double((atan2(d.x, d.y) * 180 / .pi).rounded())
        }
        func facing(_ t: simd_float4x4) -> Double { heading(SIMD2(t.columns.2.x, t.columns.2.z)) }
        func nearestWall(_ t: simd_float4x4) -> Int? {
            let p = rotate(SIMD2(t.columns.3.x, t.columns.3.z))
            return segments.enumerated()
                .min { distance(p, $0.element) < distance(p, $1.element) }
                .map { $0.offset + 1 }
        }

        walls = room.walls.enumerated().map { i, w in
            Wall(index: i + 1, length_m: r(w.dimensions.x), height_m: r(w.dimensions.y),
                 center_m: local(w.transform), facing_deg: facing(w.transform))
        }

        let openingGroups: [(String, [CapturedRoom.Surface])] = [
            ("door", room.doors), ("window", room.windows), ("opening", room.openings),
        ]
        openings = openingGroups.flatMap { type, surfaces in
            surfaces.enumerated().map { i, s in
                Opening(name: "\(type) \(i + 1)", type: type, width_m: r(s.dimensions.x), height_m: r(s.dimensions.y),
                        sill_height_m: r(max(0, s.transform.columns.3.y - s.dimensions.y / 2 - floorY)),
                        on_wall: nearestWall(s.transform), center_m: local(s.transform))
            }
        }

        objects = room.objects.map { o in
            Item(type: categoryName(o.category),
                 size_m: [r(o.dimensions.x), r(o.dimensions.y), r(o.dimensions.z)],
                 center_m: local(o.transform), facing_deg: facing(o.transform))
        }

        // What each photo shows, by projecting the scan into the camera that took it.
        let scene = ScanScene(room)
        let worldOutline = scene.outline
        let geometry = scanPhotos.map { scene.geometry(for: $0) }
        photos = scanPhotos.enumerated().map { i, p in
            let h = p.headingDeg * .pi / 180
            let g = geometry[i]
            return Photo(photo_number: i + 1, camera_m: local(p.position), heading_deg: heading(SIMD2(sin(h), cos(h))),
                         pitch_deg: Double(p.pitchDeg.rounded()),
                         floor_pct: g?.floorPct, ceiling_pct: g?.ceilingPct,
                         view_depth_m: g?.viewDepth.map(r),
                         whole_in_view: g?.fullyVisible, partly_in_view: g?.cutOff)
        }
        photoOutlines = geometry.map { $0?.outlines ?? [] }

        room_type = room.sections.first.map { categoryName($0.label) }
        footprint_m = [r(maxX - minX), r(maxZ - minZ)]
        approx_floor_area_m2 = r(worldOutline.map(polygonArea) ?? (maxX - minX) * (maxZ - minZ))
        ceiling_height_m = r(room.walls.map(\.dimensions.y).max() ?? 0)
    }

    // MARK: - Choosing photos

    /// Picks the photos to use from the scan's many candidates: the best photo to redesign first, then
    /// up to `keep - 1` more facing other ways, for context. Scored from the room geometry (level, shows
    /// floor, windows whole or out of shot, not up against a wall); photos with a person are marked down.
    static func selectPhotos(room: CapturedRoom, from candidates: [ScanPhoto], keep: Int,
                             skipSummary: String = "") -> [ScanPhoto] {
        guard !candidates.isEmpty else { return [] }
        let scene = ScanScene(room)
        struct Scored { let photo: ScanPhoto; let geometry: PhotoGeometry?; var score: Float; var person = false }
        var scored = candidates.map { p -> Scored in
            let g = scene.geometry(for: p)
            let blur = max(0, p.motion - 1) * 1.5          // fast camera moves blur the photo
            return Scored(photo: p, geometry: g, score: (g?.score(pitchDeg: p.pitchDeg) ?? -10) - blur)
        }
        scored.sort { $0.score > $1.score }
        // People in the shot ruin a redesign; check the leading candidates.
        for i in scored.indices.prefix(15) where containsPerson(scored[i].photo.fileURL) {
            scored[i].score -= 5
            scored[i].person = true
        }
        scored.sort { $0.score > $1.score }

        // Best first, then others facing new directions. Later passes relax the rules so the
        // set fills up to `keep` whenever there are enough candidates.
        var chosen = [scored[0].photo]
        for (minTurn, minScore): (Float, Float) in [(35, -2), (15, -2), (0, -.infinity)] where chosen.count < keep {
            for candidate in scored.dropFirst() where chosen.count < keep && candidate.score > minScore {
                let p = candidate.photo
                guard !chosen.contains(p),
                      chosen.allSatisfy({ headingDifference($0.headingDeg, p.headingDeg) >= minTurn }) else { continue }
                chosen.append(p)
            }
        }
        writeCandidateReport(scored.map { s in
            CandidateReport(file: s.photo.fileURL.lastPathComponent, chosen_rank: chosen.firstIndex(of: s.photo).map { $0 + 1 },
                            score: Double(s.score), pitch_deg: Double(s.photo.pitchDeg), heading_deg: Double(s.photo.headingDeg),
                            motion: Double(s.photo.motion), person: s.person,
                            floor_pct: s.geometry?.floorPct, ceiling_pct: s.geometry?.ceilingPct,
                            view_depth_m: s.geometry?.viewDepth.map(Double.init),
                            whole_in_view: s.geometry?.fullyVisible, partly_in_view: s.geometry?.cutOff,
                            view: s.photo.view.map(columns), projection: s.photo.projection.map(columns))
        }, skipSummary: skipSummary, folder: candidates[0].fileURL.deletingLastPathComponent())
        return chosen
    }

    /// Debug record of every candidate photo, saved next to the photos as candidates.json.
    private struct CandidateReport: Encodable {
        let file: String
        let chosen_rank: Int?
        let score: Double
        let pitch_deg, heading_deg, motion: Double
        let person: Bool
        let floor_pct, ceiling_pct: Int?
        let view_depth_m: Double?
        let whole_in_view, partly_in_view: [String]?
        let view, projection: [[Float]]?
    }

    private static func writeCandidateReport(_ candidates: [CandidateReport], skipSummary: String, folder: URL) {
        struct Report: Encodable { let skipped: String; let candidates: [CandidateReport] }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? encoder.encode(Report(skipped: skipSummary, candidates: candidates))
            .write(to: folder.appendingPathComponent("candidates.json"))
    }

    private static func columns(_ m: simd_float4x4) -> [[Float]] {
        [m.columns.0, m.columns.1, m.columns.2, m.columns.3].map { [$0.x, $0.y, $0.z, $0.w] }
    }

    private static func containsPerson(_ url: URL) -> Bool {
        let request = VNDetectHumanRectanglesRequest()
        request.upperBodyOnly = false
        try? VNImageRequestHandler(url: url).perform([request])
        return (request.results ?? []).contains { $0.confidence > 0.5 }
    }

    // MARK: - Output

    var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    /// One-line human summary, e.g. "4.20 × 3.60 m (13′9″ × 11′10″), ceiling 2.45 m (8′0″)".
    var headline: String {
        let w = footprint_m[0], d = footprint_m[1]
        return String(format: "%.2f × %.2f m", w, d) + " (\(feet(w)) × \(feet(d))), "
            + String(format: "%.1f m² (%.0f sq ft)", approx_floor_area_m2, approx_floor_area_m2 * 10.7639) + ", ceiling "
            + String(format: "%.2f m", ceiling_height_m) + " (\(feet(ceiling_height_m)))"
    }

    var counts: String {
        let doors = openings.filter { $0.type == "door" }.count
        let windows = openings.filter { $0.type == "window" }.count
        return "\(walls.count) walls · \(doors) doors · \(windows) windows · \(objects.count) objects"
    }
}

// MARK: - Helpers

/// The scan's walls, openings, floor and ceiling in world space, for projecting into photos.
private struct ScanScene {
    let floorY: Float
    let ceilingY: Float
    let walls: [(SIMD2<Float>, SIMD2<Float>)]
    let outline: [SIMD2<Float>]?
    let openings: [OpeningShape]

    init(_ room: CapturedRoom) {
        var floor = Float.greatestFiniteMagnitude
        walls = room.walls.map { wall in
            let t = wall.transform
            let c = SIMD2(t.columns.3.x, t.columns.3.z)
            let axis = simd_normalize(SIMD2(t.columns.0.x, t.columns.0.z))
            floor = min(floor, t.columns.3.y - wall.dimensions.y / 2)
            return (c - axis * wall.dimensions.x / 2, c + axis * wall.dimensions.x / 2)
        }
        floorY = floor == .greatestFiniteMagnitude ? 0 : floor
        ceilingY = floorY + (room.walls.map(\.dimensions.y).max() ?? 2.5)
        outline = roomOutline(walls)
        let groups: [(String, [CapturedRoom.Surface])] = [
            ("door", room.doors), ("window", room.windows), ("opening", room.openings),
        ]
        openings = groups.flatMap { type, surfaces in
            surfaces.enumerated().map { i, s in
                let w = s.dimensions.x / 2, h = s.dimensions.y / 2
                let corners = [SIMD2(-w, -h), SIMD2(w, -h), SIMD2(w, h), SIMD2(-w, h)].map { c in
                    let p = s.transform * SIMD4(c.x, c.y, 0, 1)
                    return SIMD3(p.x, p.y, p.z)
                }
                return OpeningShape(name: "\(type) \(i + 1)", kind: type, corners: corners)
            }
        }
    }

    func geometry(for photo: ScanPhoto) -> PhotoGeometry? {
        guard let view = photo.view, let projection = photo.projection else { return nil }
        return PhotoGeometry(view: view, projection: projection, openings: openings,
                             floorY: floorY, ceilingY: ceilingY, outline: outline, wallSegments: walls)
    }
}

private func headingDifference(_ a: Float, _ b: Float) -> Float {
    let d = abs(a - b).truncatingRemainder(dividingBy: 360)
    return min(d, 360 - d)
}

private func r(_ v: Float) -> Double { (Double(v) * 100).rounded() / 100 }

func feet(_ meters: Double) -> String {
    let totalInches = Int((meters / 0.0254).rounded())
    return "\(totalInches / 12)′\(totalInches % 12)″"
}

/// "sofa", "door(isOpen: true)" -> "door", etc.
private func categoryName<T>(_ value: T) -> String {
    let s = String(describing: value)
    return s.split(separator: "(").first.map(String.init) ?? s
}

private func distance(_ p: SIMD2<Float>, _ seg: (SIMD2<Float>, SIMD2<Float>)) -> Float {
    let (a, b) = seg
    let ab = b - a
    let len2 = simd_length_squared(ab)
    guard len2 > 0 else { return simd_distance(p, a) }
    let t = simd_clamp(simd_dot(p - a, ab) / len2, 0, 1)
    return simd_distance(p, a + ab * t)
}
