import simd

/// A door, window or opening from the scan, as four corners in world space (meters, y up).
struct OpeningShape {
    let name: String              // "window 1", "door 2", ...
    let kind: String              // door, window, opening
    let corners: [SIMD3<Float>]   // in order around the rectangle
}

/// Where an opening lands in a photo, for drawing a debug outline over the thumbnail.
struct PhotoOutline: Hashable {
    let name: String              // "window 1"
    let kind: String
    let points: [SIMD2<Double>]   // 0...1 from the photo's top-left corner
}

/// What one scan photo shows, worked out by projecting the RoomPlan geometry into the camera
/// that took it. Pure maths (no RoomPlan or ARKit), so it can be tested off the device.
/// Walls block the view (so an L-shaped room's corner hides what's behind it), but furniture,
/// curtains and clutter are ignored: these are upper bounds on what the photo shows.
struct PhotoGeometry {
    let floorPct: Int             // share of the frame that shows floor inside the room
    let ceilingPct: Int           // share of the frame that shows ceiling
    let viewDepth: Float?         // meters to the wall straight ahead
    let fullyVisible: [String]    // openings wholly in view, clear of the frame edges
    let cutOff: [String]          // openings partly in view: cut by an edge or hidden by a wall
    let outlines: [PhotoOutline]

    /// - Parameters:
    ///   - view, projection: the camera's world-to-camera and projection matrices for this photo.
    ///   - outline: the room's floor outline in world x/z, or nil to use the walls' bounding box.
    init(view: simd_float4x4, projection: simd_float4x4, openings: [OpeningShape],
         floorY: Float, ceilingY: Float, outline: [SIMD2<Float>]?,
         wallSegments: [(SIMD2<Float>, SIMD2<Float>)]) {
        let viewProjection = projection * view
        let inverseVP = viewProjection.inverse
        let cameraToWorld = view.inverse
        let camera = SIMD3(cameraToWorld.columns.3.x, cameraToWorld.columns.3.y, cameraToWorld.columns.3.z)
        let forward = -SIMD3(cameraToWorld.columns.2.x, cameraToWorld.columns.2.y, cameraToWorld.columns.2.z)

        /// Normalized device coordinates (x, y in -1...1 inside the frame), or nil if behind the camera.
        func project(_ p: SIMD3<Float>) -> SIMD2<Float>? {
            let clip = viewProjection * SIMD4(p, 1)
            guard clip.w > 0.05 else { return nil }
            return SIMD2(clip.x / clip.w, clip.y / clip.w)
        }
        let origin = SIMD2(camera.x, camera.z)
        /// True if a wall stands between the camera and the point, in the floor plan.
        func hiddenByWall(_ p: SIMD3<Float>, margin: Float) -> Bool {
            let target = SIMD2(p.x, p.z) - origin
            let distance = simd_length(target)
            guard distance > margin else { return false }
            let direction = target / distance
            return wallSegments.contains { segment in
                rayHit(origin, direction, segment).map { $0 < distance - margin } ?? false
            }
        }
        /// In view: inside the frame (shrunk by `inset` in device coordinates) and not behind a wall.
        func inView(_ p: SIMD3<Float>, inset: Float = 0) -> Bool {
            guard let n = project(p), abs(n.x) <= 1 - inset, abs(n.y) <= 1 - inset else { return false }
            return !hiddenByWall(p, margin: 0.2)   // the opening's own wall is ~0 m short of it
        }
        /// World-space direction of the ray through a point of the frame.
        func ray(_ x: Float, _ y: Float) -> SIMD3<Float> {
            let h = inverseVP * SIMD4(x, y, 0.5, 1)
            return simd_normalize(SIMD3(h.x, h.y, h.z) / h.w - camera)
        }

        // Floor and ceiling share: cast a grid of rays and see what they hit inside the room.
        var bounds: [SIMD2<Float>] = outline ?? []
        if bounds.count < 3 {
            let ends = wallSegments.flatMap { [$0.0, $0.1] }
            if let minX = ends.map(\.x).min(), let maxX = ends.map(\.x).max(),
               let minZ = ends.map(\.y).min(), let maxZ = ends.map(\.y).max() {
                bounds = [SIMD2(minX, minZ), SIMD2(maxX, minZ), SIMD2(maxX, maxZ), SIMD2(minX, maxZ)]
            }
        }
        let columns = 12, rows = 16
        var floorHits = 0, ceilingHits = 0
        for row in 0..<rows {
            for column in 0..<columns {
                let x = (Float(column) + 0.5) / Float(columns) * 2 - 1
                let y = (Float(row) + 0.5) / Float(rows) * 2 - 1
                let d = ray(x, y)
                guard abs(d.y) > 0.001 else { continue }
                let planeY = d.y < 0 ? floorY : ceilingY
                let t = (planeY - camera.y) / d.y
                guard t > 0, t < 20 else { continue }
                let hit = camera + d * t
                guard bounds.count >= 3, pointInPolygon(SIMD2(hit.x, hit.z), bounds),
                      !hiddenByWall(hit, margin: 0.05) else { continue }
                if d.y < 0 { floorHits += 1 } else { ceilingHits += 1 }
            }
        }
        let samples = Float(rows * columns)
        floorPct = Int((Float(floorHits) / samples * 100).rounded())
        ceilingPct = Int((Float(ceilingHits) / samples * 100).rounded())

        // Distance to the wall straight ahead, in the floor plan.
        let flat = SIMD2(forward.x, forward.z)
        if simd_length(flat) > 0.1 {
            let direction = simd_normalize(flat)
            viewDepth = wallSegments.compactMap { rayHit(origin, direction, $0) }.min()
        } else {
            viewDepth = nil
        }

        // Openings: wholly in frame, cut off by an edge, or out of the picture.
        var fully: [String] = [], cut: [String] = [], outlines: [PhotoOutline] = []
        for opening in openings where opening.corners.count == 4 {
            let c = opening.corners
            // "Whole" needs a margin: a corner right at the edge usually means the trim or curtain is cut.
            if c.allSatisfy({ inView($0, inset: 0.07) }) {
                fully.append(opening.name)
            } else {
                // Sample the rectangle to see whether any of it shows.
                var anyInside = false
                let steps = 6
                outer: for i in 0...steps {
                    for j in 0...steps {
                        let u = Float(i) / Float(steps), v = Float(j) / Float(steps)
                        let p = (c[0] * (1 - u) + c[1] * u) * (1 - v) + (c[3] * (1 - u) + c[2] * u) * v
                        if inView(p) { anyInside = true; break outer }
                    }
                }
                if anyInside { cut.append(opening.name) }
            }
            let projected = c.compactMap(project)
            if projected.count == 4, fully.last == opening.name || cut.last == opening.name {
                outlines.append(PhotoOutline(name: opening.name, kind: opening.kind,
                                             points: projected.map { SIMD2(Double($0.x + 1) / 2, Double(1 - $0.y) / 2) }))
            }
        }
        fullyVisible = fully
        cutOff = cut
        self.outlines = outlines
    }

    /// Higher is a better photo to redesign: level, shows floor, windows whole or absent.
    func score(pitchDeg: Float) -> Float {
        func weight(_ name: String, window: Float, door: Float, opening: Float) -> Float {
            name.hasPrefix("window") ? window : name.hasPrefix("door") ? door : opening
        }
        var s: Float = floorPct < 5 ? -4 : min(Float(floorPct), 35) / 10
        if ceilingPct > 30 { s -= Float(ceilingPct - 30) / 10 }
        s -= abs(pitchDeg + 7) / 8                       // a slight downward tilt is ideal
        s += fullyVisible.map { weight($0, window: 2, door: 1, opening: 0.5) }.reduce(0, +)
        s -= cutOff.map { weight($0, window: 2.5, door: 1, opening: 0.5) }.reduce(0, +)
        if let viewDepth, viewDepth < 1.5 { s -= 3 }     // up against a wall
        return s
    }
}

/// Distance along a 2D ray to a segment, or nil if it misses.
private func rayHit(_ origin: SIMD2<Float>, _ direction: SIMD2<Float>,
                    _ segment: (SIMD2<Float>, SIMD2<Float>)) -> Float? {
    let (a, b) = segment
    let edge = b - a
    let denominator = direction.x * edge.y - direction.y * edge.x
    guard abs(denominator) > 1e-6 else { return nil }
    let toA = a - origin
    let t = (toA.x * edge.y - toA.y * edge.x) / denominator
    let u = (toA.x * direction.y - toA.y * direction.x) / denominator
    return t > 0 && u >= 0 && u <= 1 ? t : nil
}

func pointInPolygon(_ p: SIMD2<Float>, _ polygon: [SIMD2<Float>]) -> Bool {
    var inside = false
    var j = polygon.count - 1
    for i in polygon.indices {
        let a = polygon[i], b = polygon[j]
        if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x {
            inside.toggle()
        }
        j = i
    }
    return inside
}

/// Chains wall segments end to end into the floor outline. Tiny leftover stubs are skipped;
/// returns nil if the walls don't form a closed loop.
func roomOutline(_ segments: [(SIMD2<Float>, SIMD2<Float>)]) -> [SIMD2<Float>]? {
    guard segments.count >= 3 else { return nil }
    let gap: Float = 0.35
    var remaining = Array(segments.dropFirst())
    var polygon = [segments[0].0, segments[0].1]
    while !remaining.isEmpty {
        let end = polygon[polygon.count - 1]
        var bestIndex = 0, bestFlip = false, bestDistance = Float.greatestFiniteMagnitude
        for (i, s) in remaining.enumerated() {
            let d0 = simd_distance(end, s.0), d1 = simd_distance(end, s.1)
            if min(d0, d1) < bestDistance { bestIndex = i; bestFlip = d1 < d0; bestDistance = min(d0, d1) }
        }
        if bestDistance >= gap { break }
        let s = remaining.remove(at: bestIndex)
        polygon.append(bestFlip ? s.0 : s.1)
    }
    let length: ((SIMD2<Float>, SIMD2<Float>)) -> Float = { simd_distance($0.0, $0.1) }
    let leftover = remaining.map(length).reduce(0, +)
    let perimeter = segments.map(length).reduce(0, +)
    guard leftover < perimeter * 0.1,
          simd_distance(polygon[0], polygon[polygon.count - 1]) < gap else { return nil }
    polygon.removeLast()
    return polygon
}

/// Shoelace area of a polygon.
func polygonArea(_ polygon: [SIMD2<Float>]) -> Float {
    var twiceArea: Float = 0
    for i in polygon.indices {
        let a = polygon[i], b = polygon[(i + 1) % polygon.count]
        twiceArea += a.x * b.y - b.x * a.y
    }
    return abs(twiceArea) / 2
}
