import Foundation
import UIKit

/// Runs the whole pipeline:
/// 1. upload room photos + inspiration images to fal storage
/// 2. Claude (via fal) reads the room model + photos and writes one prompt per style
/// 3. Nano Banana restyles the room photo for each style (layout locked by a fixed preamble)
/// 4. Kling turns each styled image into a short tour video
@MainActor
@Observable
final class DesignStudio {
    enum Phase: Equatable {
        case idle
        case uploading
        case planning
        case generating
        case finished
        case failed(String)
    }

    var phase: Phase = .idle
    var jobs: [StyleJob] = []

    private var client: FalClient?
    private var baseImageURL: String?
    /// The redesigned photo's number in the room model (1-based), when there is a scan.
    private var basePhotoNumber: Int?
    /// Uploaded room photos, in room-model order. Tours use the other angles as references.
    private var roomPhotoURLs: [String] = []
    private var referenceURLs: [String] = []
    private var roomModel: RoomModel?
    private var ownerRequest = ""
    private var task: Task<Void, Never>?

    var isRunning: Bool {
        switch phase {
        case .uploading, .planning, .generating: return true
        default: return false
        }
    }

    func start(_ input: DesignInput) {
        guard !isRunning else { return }
        guard let client = FalClient.fromBundle() else {
            phase = .failed("No fal key found. Add FAL_KEY=… to the .env file in the project folder, then rebuild.")
            return
        }
        self.client = client
        roomModel = input.roomModel
        ownerRequest = input.request.trimmingCharacters(in: .whitespacesAndNewlines)
        jobs = []
        UIApplication.shared.isIdleTimerDisabled = true
        task = Task { await run(input, client: client) }
    }

    func cancel() {
        task?.cancel()
        task = nil
        UIApplication.shared.isIdleTimerDisabled = false
        phase = .idle
        jobs = []
    }

    /// Retries a failed style. A style whose image already exists goes straight to filming.
    func retry(_ job: StyleJob) {
        rerun(job, film: job.imageURL != nil || jobs.firstIndex { $0 === job }.map { $0 < AppConfig.autoTourCount } == true)
    }

    /// Films a tour for a style that only has its restyled image.
    func makeTour(_ job: StyleJob) {
        rerun(job, film: true)
    }

    private func rerun(_ job: StyleJob, film: Bool) {
        guard let client, let baseImageURL, job.isFinished else { return }
        phase = .generating
        UIApplication.shared.isIdleTimerDisabled = true
        Task {
            await produce(job, film: film, client: client, baseImageURL: baseImageURL)
            finishIfDone()
        }
    }

    #if DEBUG
    /// Shows saved results without calling fal. Launch with the "-demo" argument.
    func loadDemo() {
        // A photo-mode run on TestPhotos (also saved in SampleRun/).
        let base = "https://v3b.fal.media/files/b/"
        let looks: [(String, String, String, String?)] = [
            ("Modern Scandinavian Calm", "Airy, light-filled minimalism with natural warmth",
             base + "0ab6e951/_xPKKvUvqKUFzTKHVahC7_ZsJ8l7ix.jpg", base + "0ab6e963/l_aCcL_VsSBq5xybsnR3__output.mp4"),
            ("Mid-Century Warm Eclectic", "Walnut, mustard and rust with a sculptural glow",
             base + "0ab6e951/LmGW9rmS2_uPFk2K7ypbD_cs3FFqu8.jpg", nil),
            ("Urban Industrial Loft", "Charcoal walls, leather and Edison light",
             base + "0ab6e951/xfJ9k978keyAXa0KCF7Zj_cvKJpU6Z.jpg", nil),
        ]
        jobs = looks.map { name, tagline, image, video in
            let job = StyleJob(plan: StylePlan(name: name, tagline: tagline, uses_references: false,
                                               image_prompt: "", video_prompt: ""))
            job.imageURL = URL(string: image)
            job.videoURL = video.flatMap(URL.init(string:))
            job.status = video == nil ? .ready : .done
            return job
        }
        phase = .finished
    }
    #endif

    // MARK: - Pipeline

    private func run(_ input: DesignInput, client: FalClient) async {
        do {
            // 1. Upload
            phase = .uploading
            let roomPhotos = Array(spread(input.roomPhotos, max: AppConfig.maxRoomPhotosForClaude))
            let roomData = try roomPhotos.map { try Data(contentsOf: $0) }
            async let roomUploads = uploadAll(roomData, prefix: "room", client: client)
            async let refUploads = uploadAll(Array(input.references.prefix(AppConfig.maxReferences)), prefix: "ref", client: client)
            let roomURLs = try await roomUploads
            referenceURLs = try await refUploads

            // 2. Plan with Claude
            phase = .planning
            // The base photo comes from the scan geometry (or the user's tap) when there is one.
            let chosenBase = input.basePhotoIndex
                .flatMap { input.roomPhotos.indices.contains($0) ? roomPhotos.firstIndex(of: input.roomPhotos[$0]) : nil }
            let plan = try await planStyles(roomURLs: roomURLs, photoCount: roomPhotos.count,
                                            basePhoto: chosenBase, client: client)
            let baseIndex = min(max(chosenBase ?? ((plan.base_photo ?? 1) - 1), 0), roomURLs.count - 1)
            let baseImageURL = roomURLs[baseIndex]
            self.baseImageURL = baseImageURL
            basePhotoNumber = roomModel == nil ? nil : baseIndex + 1
            roomPhotoURLs = roomURLs

            // 3 + 4. Restyle every style in parallel; film the first `autoTourCount`.
            // Failures stay per style.
            // Inspiration images always shape style 1; other styles use them if Claude asked to.
            let hasRefs = !referenceURLs.isEmpty
            jobs = plan.styles.prefix(AppConfig.styleCount).enumerated().map { index, style in
                StyleJob(plan: style, useReferences: hasRefs && (index == 0 || style.uses_references == true))
            }
            phase = .generating
            await withTaskGroup(of: Void.self) { group in
                for (index, job) in jobs.enumerated() {
                    let film = index < AppConfig.autoTourCount
                    group.addTask { await self.produce(job, film: film, client: client, baseImageURL: baseImageURL) }
                }
            }
            finishIfDone()
        } catch is CancellationError {
            // cancelled by the user
        } catch {
            UIApplication.shared.isIdleTimerDisabled = false
            phase = .failed(error.localizedDescription)
        }
    }

    private func finishIfDone() {
        guard jobs.allSatisfy(\.isFinished) else { return }
        UIApplication.shared.isIdleTimerDisabled = false
        phase = .finished
    }

    private func uploadAll(_ images: [Data], prefix: String, client: FalClient) async throws -> [String] {
        try await withThrowingTaskGroup(of: (Int, String).self) { group in
            for (i, data) in images.enumerated() {
                group.addTask {
                    let jpeg = downscaledJPEG(data, maxSide: 1536)
                    return (i, try await client.upload(jpeg, fileName: "\(prefix)-\(i + 1).jpg"))
                }
            }
            var urls = [String](repeating: "", count: images.count)
            for try await (i, url) in group { urls[i] = url }
            return urls
        }
    }

    // MARK: Claude

    /// What the base photo shows according to the scan, in words for Claude.
    private func baseVisibility(photoIndex: Int) -> String {
        guard let photo = roomModel?.photos.first(where: { $0.photo_number == photoIndex + 1 }),
              let floor = photo.floor_pct else { return "" }
        func list(_ names: [String]?) -> String {
            guard let names, !names.isEmpty else { return "none" }
            return names.joined(separator: ", ")
        }
        var text = "The 3D scan's geometry says this photo has: wholly in view: \(list(photo.whole_in_view)); "
            + "partly in view (cut by the frame edge or behind a wall): \(list(photo.partly_in_view)); "
            + "floor area: up to \(floor)% of the frame"
        if let ceiling = photo.ceiling_pct { text += "; ceiling: up to \(ceiling)%" }
        text += ". These are upper bounds from the room's shape only: furniture, curtains and clutter can "
            + "hide things, so trust the photo itself for what actually shows."
        if floor < 5 {
            text += " The camera can't see the floor, so don't mention flooring, rugs or floor-standing furniture."
        }
        if let cut = photo.partly_in_view, !cut.isEmpty {
            text += " Don't describe or restyle \(cut.joined(separator: ", ")) beyond the part already in view."
        }
        return text
    }

    private func planStyles(roomURLs: [String], photoCount: Int, basePhoto: Int?,
                            client: FalClient) async throws -> DesignPlan {
        let refCount = referenceURLs.count
        var prompt = """
        You are planning \(AppConfig.styleCount) interior redesigns of one real room.

        IMAGES: images 1–\(photoCount) are photos of the room taken during the scan\
        \(refCount > 0 ? "; images \(photoCount + 1)–\(photoCount + refCount) are the owner's inspiration references" : "").

        """
        if !ownerRequest.isEmpty {
            prompt += """
            OWNER'S REQUEST (most important; every style must fulfil it, e.g. if they ask for an office, every \
            style is an office): "\(ownerRequest)". If it asks to change walls, windows or doors, ignore that \
            part: the architecture is fixed.

            """
        }
        if let roomModel {
            prompt += """
            ROOM MODEL (from an Apple RoomPlan LiDAR scan; meters; positions are [x, z] in a floor-plan \
            frame; headings are degrees using atan2(x, z); each photo lists its camera position and heading, \
            so you can tell which walls, windows and doors it shows):
            \(roomModel.json)

            Room size: \(roomModel.headline).

            """
        } else {
            prompt += "No LiDAR measurements are available; infer the layout from the photos only.\n\n"
        }
        let pickStep: String
        if let basePhoto {
            pickStep = "1. The photo to redesign is already chosen: photo \(basePhoto + 1) (the base photo). "
                + baseVisibility(photoIndex: basePhoto)
                + " Image prompts describe only what this photo shows."
        } else {
            pickStep = """
            1. Pick the single best room photo to redesign (base_photo, 1-based): prefer a wide, level shot \
            that shows the most of the room and some floor, with windows either fully in frame or fully out of \
            frame (not cut off at the edge). Never pick a close-up of a bare wall or a shot tilted up at the \
            ceiling.
            """
        }
        prompt += """
        TASK
        \(pickStep)
        2. Create \(AppConfig.styleCount) clearly different, tasteful styles that suit this room's size, \
        light and openings.\(refCount > 0 ? " Style 1 must closely follow the inspiration references (uses_references: true); the others may borrow from them or not." : "")
        3. For each style write:
           - image_prompt: 80–150 words for an image-editing model that will repaint the base photo. \
        Describe only changes to things VISIBLE in the base photo: swap the furniture, materials, colors, \
        wall finish, lighting and decor that are in frame, with realistic sizes for the measured room. \
        Never ask for anything that would sit outside the frame: if no floor is visible, don't mention \
        flooring, rugs or floor-standing pieces; if a window is cut off at the edge, don't describe it. \
        Asking for off-frame things forces the model to zoom out and invent architecture. Mention the fixed architecture by \
        position (e.g. "the window on the left wall stays") so it is not moved. Never ask to move, add or \
        remove walls, windows or doors. Window treatments must cover the same area as in the photo: keep \
        curtains or blinds in the same place and swap only their fabric or color; never remove or open a \
        curtain, because the model would have to invent the window behind it. Don't give numeric sizes \
        for windows or doors.
           - video_prompt: 50–90 words for an image-to-video model making a \(AppConfig.tourSeconds)-second drone \
        tour that starts on the redesigned base photo and travels around the WHOLE room, not just one corner. \
        Start on the base photo's view (name the restyled pieces), then glide and turn to reveal the other \
        walls in the order the camera would meet them, using the other photos and their headings to say \
        which way to turn and what is there (windows, curtains, doors, shelves, plants), and end on a wide \
        view across the room. One continuous move, no cuts, no people, walls and windows stay rigid.
           - name (2–3 words) and tagline (under 12 words).

        Reply with ONLY this JSON, no prose, no code fences:
        {"base_photo": 1, "styles": [{"name": "", "tagline": "", "uses_references": false, "image_prompt": "", "video_prompt": ""}]}
        """

        let input: [String: Any] = [
            "model": AppConfig.claudeModel,
            "system_prompt": "You are an expert interior designer and prompt engineer. You always answer with valid JSON only.",
            "prompt": prompt,
            "image_urls": roomURLs + referenceURLs,
            "max_tokens": 4000,
            "temperature": 0.8,
        ]

        var lastError: Error = FalError.badResponse("Claude returned no plan")
        for _ in 0..<2 {
            let result = try await client.run(AppConfig.llmEndpoint, input: input, pollEvery: 1.5)
            let text = result["output"] as? String ?? ""
            do {
                let plan = try parsePlan(text)
                guard !plan.styles.isEmpty else { throw FalError.badResponse("Claude returned no styles") }
                return plan
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func parsePlan(_ text: String) throws -> DesignPlan {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}") else {
            throw FalError.badResponse("Claude's reply had no JSON: \(text.prefix(200))")
        }
        return try JSONDecoder().decode(DesignPlan.self, from: Data(text[start...end].utf8))
    }

    // MARK: Nano Banana + Kling

    private func produce(_ job: StyleJob, film: Bool, client: FalClient, baseImageURL: String) async {
        do {
            if job.imageURL == nil {
                job.status = .styling("Starting")
                let refs = job.useReferences ? referenceURLs : []
                let image = try await client.run(AppConfig.imageEndpoint, input: [
                    "prompt": imagePrompt(for: job.plan, referenceCount: refs.count),
                    "image_urls": [baseImageURL] + refs,
                    "num_images": 1,
                    "aspect_ratio": "auto",       // keep the photo's own framing (portrait 3:4 from scans)
                    "resolution": AppConfig.imageResolution,
                    "output_format": "jpeg",
                ], pollEvery: 2) { state in
                    Task { @MainActor in job.status = .styling(label(state)) }
                }
                guard let url = ((image["images"] as? [[String: Any]])?.first?["url"] as? String)
                    .flatMap(URL.init(string:)) else {
                    throw FalError.badResponse("Nano Banana returned no image")
                }
                job.imageURL = url
            }
            guard film else {
                job.status = .ready
                return
            }

            job.status = .filming("Starting")
            var videoInput: [String: Any] = [
                "start_image_url": job.imageURL!.absoluteString,
                "duration": AppConfig.tourSeconds,
                "generate_audio": false,
                "negative_prompt": "static camera, zoom only, cuts, warping, morphing, melting furniture, bending walls, blur, flicker, people, text, watermark",
            ]
            var prompt = job.plan.video_prompt
            if let room = tourElement() {
                // The scan's other photos show Kling the rest of the room, so the tour can turn and
                // reveal the real windows and walls instead of inventing them.
                videoInput["elements"] = [room]
                prompt += " The rest of the room is shown in @Element1: photos of this same room from other angles, "
                    + "taken before the redesign. Keep its walls, windows, curtains and doors exactly as there, "
                    + "and carry the first frame's new style onto them."
            }
            prompt += " One continuous, smooth, stabilized drone move with no cuts. Walls, windows, doors and furniture stay rigid and keep their shape."
            videoInput["prompt"] = prompt
            let video = try await client.run(AppConfig.videoEndpoint, input: videoInput, pollEvery: 5) { state in
                Task { @MainActor in job.status = .filming(label(state)) }
            }
            guard let url = ((video["video"] as? [String: Any])?["url"] as? String).flatMap(URL.init(string:)) else {
                throw FalError.badResponse("Kling returned no video")
            }
            job.videoURL = url
            job.status = .done
        } catch is CancellationError {
            job.status = .failed("Cancelled")
        } catch {
            job.status = .failed(error.localizedDescription)
        }
    }

    /// The layout-locking rules live here in app code, not in Claude's output.
    /// Kling "element" made of the scan's other photos: the main one shows the most (a whole window if
    /// possible, else the most different direction), up to 3 more add other angles. Nil without a scan.
    private func tourElement() -> [String: Any]? {
        guard let roomModel, let base = basePhotoNumber, roomPhotoURLs.count > 1,
              let basePhoto = roomModel.photos.first(where: { $0.photo_number == base }) else { return nil }
        func turn(_ a: Double, _ b: Double) -> Double {
            let d = abs(a - b).truncatingRemainder(dividingBy: 360)
            return min(d, 360 - d)
        }
        let others = roomModel.photos
            .filter { $0.photo_number != base && roomPhotoURLs.indices.contains($0.photo_number - 1) }
            .sorted { a, b in
                let aWhole = !(a.whole_in_view ?? []).isEmpty, bWhole = !(b.whole_in_view ?? []).isEmpty
                if aWhole != bWhole { return aWhole }
                return turn(a.heading_deg, basePhoto.heading_deg) > turn(b.heading_deg, basePhoto.heading_deg)
            }
            .map { roomPhotoURLs[$0.photo_number - 1] }
        guard let frontal = others.first else { return nil }
        let references = Array(others.dropFirst().prefix(3))
        return ["frontal_image_url": frontal,
                "reference_image_urls": references.isEmpty ? [roomPhotoURLs[base - 1]] : references]
    }

    /// LiDAR measurements of what the base photo shows, for scale. Only things in view: whole windows and
    /// doors get sizes and their place in the frame; cut-off ones are told to stay cut off. Written by the
    /// app, not Claude, so the numbers are exactly the scan's.
    private func measurementsOfBasePhoto() -> String? {
        guard let roomModel, let number = basePhotoNumber,
              let photo = roomModel.photos.first(where: { $0.photo_number == number }) else { return nil }
        let outlines = roomModel.photoOutlines.indices.contains(number - 1) ? roomModel.photoOutlines[number - 1] : []
        func m(_ v: Double) -> String { String(format: "%.2f m", v) }

        var facts = ["ceiling height \(m(roomModel.ceiling_height_m))"]
        if let depth = photo.view_depth_m, depth > 0.5 {
            facts.append("the wall facing the camera is about \(String(format: "%.1f", depth)) m away")
        }
        for name in photo.whole_in_view ?? [] {
            guard let opening = roomModel.openings.first(where: { $0.name == name }) else { continue }
            var place = ""
            if let outline = outlines.first(where: { $0.name == name }), !outline.points.isEmpty {
                let u = outline.points.map(\.x).reduce(0, +) / Double(outline.points.count)
                place = u < 0.36 ? " on the left of the frame" : u > 0.64 ? " on the right of the frame" : " in the centre of the frame"
            }
            var fact = "the \(opening.type)\(place) is \(m(opening.width_m)) wide and \(m(opening.height_m)) tall"
            if opening.type == "window" { fact += ", its bottom edge \(m(opening.sill_height_m)) above the floor" }
            facts.append(fact)
        }
        var text = "Measurements of the room in image 1, from a LiDAR scan: " + facts.joined(separator: "; ") + ". "
            + "Image 1 already matches these: use them for scale only and do not resize anything to fit them. "
            + "Size all new furniture realistically against them."
        let cut = Set((photo.partly_in_view ?? []).compactMap { name in
            roomModel.openings.first(where: { $0.name == name })?.type
        })
        if !cut.isEmpty {
            text += " The " + cut.sorted().joined(separator: " and ")
                + " cut off at the edge of image 1 stays cut off exactly the same way."
        }
        return text
    }

    private func imagePrompt(for plan: StylePlan, referenceCount: Int) -> String {
        var lines = ["Image 1 is a real photograph of a room. Redesign the interior of image 1."]
        if referenceCount > 0 {
            lines.append("Images 2–\(referenceCount + 1) are style references: borrow their palette, materials and mood, not their architecture.")
        }
        var keep = "Keep the exact same camera position, angle, lens, zoom and framing as image 1: the output must show exactly the same field of view, not wider and not tighter. Keep every wall, the ceiling, the floor outline, and every window, door and opening exactly where they are, with the same size and proportions"
        keep += ". Do not add, remove, move or resize any wall, window, door or opening. Window frames, glass panes and the visible glass area stay identical to image 1. Curtains and blinds stay in the same position covering the same area; only their fabric and color may change. Never reveal or invent window area hidden behind a curtain. Furniture must be realistically sized for this room."
        lines.append(keep)
        if let measurements = measurementsOfBasePhoto() {
            lines.append(measurements)
        }
        if !ownerRequest.isEmpty {
            lines.append("The owner's brief for this room: \"\(ownerRequest)\".")
        }
        lines.append("Style: \(plan.name). \(plan.image_prompt)")
        lines.append("Photorealistic interior photograph, natural light, sharp detail.")
        return lines.joined(separator: "\n\n")
    }
}

// MARK: - Helpers

private func label(_ falStatus: String) -> String {
    switch falStatus {
    case "IN_QUEUE": return "Queued"
    case "IN_PROGRESS": return "Working"
    case "COMPLETED": return "Finishing"
    default: return falStatus.capitalized
    }
}

/// Picks up to `max` items spread evenly across the list (photos come in scan order).
private func spread<T>(_ items: [T], max: Int) -> [T] {
    guard items.count > max, max > 0 else { return items }
    return (0..<max).map { items[$0 * (items.count - 1) / Swift.max(max - 1, 1)] }
}

func downscaledJPEG(_ data: Data, maxSide: CGFloat, quality: CGFloat = 0.85) -> Data {
    guard let image = UIImage(data: data) else { return data }
    let size = image.size
    let scale = min(1, maxSide / max(size.width, size.height))
    let target = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
    let format = UIGraphicsImageRendererFormat.default()
    format.scale = 1
    let resized = UIGraphicsImageRenderer(size: target, format: format).image { _ in
        image.draw(in: CGRect(origin: .zero, size: target))
    }
    return resized.jpegData(compressionQuality: quality) ?? data
}
