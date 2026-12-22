import Foundation
import UIKit

/// Runs the whole pipeline:
/// 1. upload room photos + inspiration images to fal storage
/// 2. Claude (via fal) reads the room model + photos and writes one prompt per style
/// 3. Nano Banana restyles the room photo for each style (layout locked by a fixed preamble)
/// 4. for a tour: Nano Banana restyles the room's other photos to match (scans only), Claude plans the
///    route, and Kling films it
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
    /// Uploaded room photos, in room-model order. Tours restyle the other angles.
    private var roomPhotoURLs: [String] = []
    private var referenceURLs: [String] = []
    private var roomModel: RoomModel?
    private var ownerRequest = ""
    private var task: Task<Void, Never>?
    private var rerunTasks: [Task<Void, Never>] = []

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
        rerunTasks.forEach { $0.cancel() }
        rerunTasks = []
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
        rerunTasks.append(Task {
            await produce(job, film: film, client: client, baseImageURL: baseImageURL)
            finishIfDone()
        })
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
        guard !Task.isCancelled, jobs.allSatisfy(\.isFinished) else { return }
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

        return try await askClaude(prompt, images: roomURLs + referenceURLs, client: client) { (plan: DesignPlan) in
            !plan.styles.isEmpty
        }
    }

    /// Asks Claude for JSON and decodes it. Tries twice if the reply is unusable.
    private func askClaude<Reply: Decodable>(_ prompt: String, images: [String], client: FalClient,
                                             isValid: (Reply) -> Bool) async throws -> Reply {
        let input: [String: Any] = [
            "model": AppConfig.claudeModel,
            "system_prompt": "You are an expert interior designer and prompt engineer. You always answer with valid JSON only.",
            "prompt": prompt,
            "image_urls": images,
            "max_tokens": 4000,
            "temperature": 0.8,
        ]
        var lastError: Error = FalError.badResponse("Claude's plan was incomplete")
        for _ in 0..<2 {
            let result = try await client.run(AppConfig.llmEndpoint, input: input, pollEvery: 1.5)
            let text = result["output"] as? String ?? ""
            do {
                let reply: Reply = try decodeJSON(in: text)
                if isValid(reply) { return reply }
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func decodeJSON<Reply: Decodable>(in text: String) throws -> Reply {
        guard let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}") else {
            throw FalError.badResponse("Claude's reply had no JSON: \(text.prefix(200))")
        }
        return try JSONDecoder().decode(Reply.self, from: Data(text[start...end].utf8))
    }

    // MARK: Nano Banana + Kling

    private func produce(_ job: StyleJob, film: Bool, client: FalClient, baseImageURL: String) async {
        do {
            if job.imageURL == nil {
                job.status = .styling("Starting")
                let refs = job.useReferences ? referenceURLs : []
                let url = try await editImage(prompt: imagePrompt(for: job.plan, referenceCount: refs.count),
                                              images: [baseImageURL] + refs, client: client) { state in
                    Task { @MainActor in job.status = .styling(label(state)) }
                }
                job.imageURL = URL(string: url)
            }
            guard film else {
                job.status = .ready
                return
            }

            let views = tourViews()
            if !views.isEmpty { try await prepareTour(job, views: views, client: client) }
            try Task.checkCancellation()   // don't start the paid video after a cancel

            job.status = .filming("Starting")
            var videoInput: [String: Any] = [
                "start_image_url": job.imageURL!.absoluteString,
                "duration": AppConfig.tourSeconds,
                "generate_audio": false,
                "negative_prompt": "static camera, zoom only, cuts, warping, morphing, melting furniture, bending walls, blur, flicker, people, text, watermark",
            ]
            // Kling rejects prompts over 2,500 characters.
            var prompt = String((job.tourPrompt ?? job.plan.video_prompt).prefix(1800))
            let restyled = views.compactMap { job.restyledViews[$0.photo_number] }
            if let main = restyled.first {
                // The restyled views show Kling the rest of the room, so the tour can turn and reveal it
                // instead of inventing it. An element needs at least one reference besides its main image.
                let others = Array(restyled.dropFirst().prefix(3))
                videoInput["elements"] = [[
                    "frontal_image_url": main,
                    "reference_image_urls": others.isEmpty ? [job.imageURL!.absoluteString] : others,
                ] as [String: Any]]
                prompt += " @Element1 shows the other parts of this same redesigned room from other angles: match them exactly."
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

    private func editImage(prompt: String, images: [String], client: FalClient,
                           onStatus: (@Sendable (String) -> Void)? = nil) async throws -> String {
        let result = try await client.run(AppConfig.imageEndpoint, input: [
            "prompt": prompt,
            "image_urls": images,
            "num_images": 1,
            "aspect_ratio": "auto",       // keep the photo's own framing (portrait 3:4 from scans)
            "resolution": AppConfig.imageResolution,
            "output_format": "jpeg",
        ], pollEvery: 2, onStatus: onStatus)
        guard let url = (result["images"] as? [[String: Any]])?.first?["url"] as? String, URL(string: url) != nil else {
            throw FalError.badResponse("Nano Banana returned no image")
        }
        return url
    }

    // MARK: Tour preparation (scans only)

    /// The scan's other photos to restyle for a tour, most useful first: a whole window if possible, then
    /// the most different direction. Empty without a scan.
    private func tourViews() -> [RoomModel.Photo] {
        guard let roomModel, let base = basePhotoNumber else { return [] }
        return Array(roomModel.photos
            .filter { $0.photo_number != base && roomPhotoURLs.indices.contains($0.photo_number - 1) }
            .sorted { a, b in
                let aWhole = !(a.whole_in_view ?? []).isEmpty, bWhole = !(b.whole_in_view ?? []).isEmpty
                if aWhole != bWhole { return aWhole }
                return abs(turnFromBase(a)) > abs(turnFromBase(b))
            }
            .prefix(AppConfig.maxTourViews))
    }

    /// Degrees the camera turns from the redesigned photo to this one: positive is left, -180...180.
    private func turnFromBase(_ photo: RoomModel.Photo) -> Double {
        guard let base = roomModel?.photos.first(where: { $0.photo_number == basePhotoNumber }) else { return 0 }
        // Headings are atan2(x, z) with y up, so they grow to the left.
        return (photo.heading_deg - base.heading_deg).remainder(dividingBy: 360)
    }

    private func turnText(_ photo: RoomModel.Photo) -> String {
        let turn = Int(turnFromBase(photo).rounded())
        return turn == 0 ? "same direction as the start" : "\(abs(turn))° to the \(turn > 0 ? "left" : "right") of the start"
    }

    /// Restyles the room's other views to match the chosen restyle, then has Claude plan the route through
    /// them. Every finished step is kept on the job, so a retry only pays for what's missing.
    private func prepareTour(_ job: StyleJob, views: [RoomModel.Photo], client: FalClient) async throws {
        guard let styled = job.imageURL?.absoluteString else { return }

        if job.viewPrompts == nil {
            job.status = .preparingTour("Planning")
            job.viewPrompts = try await planViews(job, styled: styled, views: views, client: client)
        }

        let missing = views.filter { job.restyledViews[$0.photo_number] == nil }
        if !missing.isEmpty {
            job.status = .preparingTour("\(views.count - missing.count) of \(views.count) views")
            var failure: Error?
            // Collect every result before failing: one bad view shouldn't throw away the others.
            await withTaskGroup(of: (Int, Result<String, Error>).self) { group in
                for view in missing {
                    let number = view.photo_number
                    let prompt = viewPrompt(for: job, view: view)
                    let images = [roomPhotoURLs[number - 1], styled]
                    group.addTask {
                        do { return (number, .success(try await self.editImage(prompt: prompt, images: images, client: client))) }
                        catch { return (number, .failure(error)) }
                    }
                }
                for await (number, result) in group {
                    switch result {
                    case .success(let url):
                        job.restyledViews[number] = url
                        job.status = .preparingTour("\(job.restyledViews.count) of \(views.count) views")
                    case .failure(let error):
                        failure = error
                    }
                }
            }
            if let failure { throw failure }
        }

        if job.tourPrompt == nil {
            job.status = .preparingTour("Planning the route")
            job.tourPrompt = try await planRoute(job, styled: styled, views: views, client: client)
        }
    }

    private func planViews(_ job: StyleJob, styled: String, views: [RoomModel.Photo],
                           client: FalClient) async throws -> [Int: String] {
        let list = views.enumerated().map { i, view in
            "- image \(i + 2) is photo_number \(view.photo_number), \(turnText(view))"
        }.joined(separator: "\n")
        var prompt = """
        Image 1 is a room that has just been redesigned in the style "\(job.plan.name)" (\(job.plan.tagline)). \
        The other images are photos of the SAME room from other angles, before the redesign:
        \(list)

        Write an image_prompt for each of those photos, for an image-editing model that will repaint it so the \
        whole room looks like one finished design with image 1. The model sees that photo and image 1.

        Rules for each image_prompt (60–120 words):
        - Make a clear, visible redesign of that view, not a recolor: carry over image 1's materials, colors \
        and lighting, restyle or replace what is there, and dress bare walls with a few well-chosen pieces.
        - Anything that is also in image 1 must look the same as it does there.
        - Plan the views together: if two photos show the same corner, give both the same furniture and decor.
        - Describe only what is inside that photo's frame. If no floor shows, don't mention rugs or \
        floor-standing pieces. Asking for things outside the frame makes the model zoom out.
        - Never move, add or remove walls, windows or doors, and never block a door. Curtains and blinds stay \
        in place; only their fabric or color may change. Give no sizes for windows or doors.
        - Keep it tidy and realistic for a real room of this size.


        """
        if let roomModel { prompt += "Room size: \(roomModel.headline).\n\n" }
        if !ownerRequest.isEmpty { prompt += "The owner's brief for this room: \"\(ownerRequest)\".\n\n" }
        prompt += """
        Reply with ONLY this JSON, no prose, no code fences:
        {"views": [{"photo_number": 1, "image_prompt": ""}]}
        """
        let numbers = Set(views.map(\.photo_number))
        let plan: ViewPlan = try await askClaude(prompt, images: [styled] + views.map { roomPhotoURLs[$0.photo_number - 1] },
                                                 client: client) { (plan: ViewPlan) in
            numbers.isSubset(of: plan.views.map(\.photo_number))
        }
        return Dictionary(plan.views.map { ($0.photo_number, $0.image_prompt) }, uniquingKeysWith: { first, _ in first })
    }

    private func planRoute(_ job: StyleJob, styled: String, views: [RoomModel.Photo],
                           client: FalClient) async throws -> String {
        let shown = views.filter { job.restyledViews[$0.photo_number] != nil }
        let list = shown.enumerated().map { i, view in "- image \(i + 2): \(turnText(view))" }.joined(separator: "\n")
        let prompt = """
        These images show one redesigned room. A \(AppConfig.tourSeconds)-second drone tour starts exactly on image 1. \
        The others are the rest of the room, with how far the camera turns to face them:
        \(list)

        Write video_prompt (60–110 words) for an image-to-video model: start on image 1, glide back a little, \
        then turn steadily in ONE direction, revealing the views in the order the camera meets them. Pick the \
        direction that shows more of the room. Leave out a view on the other side rather than turning back \
        or jumping to it. Say left or right, name the furniture, windows and decor you actually see in each \
        view, and finish on the last view reached. One continuous move, no cuts, no people.

        Reply with ONLY this JSON, no prose, no code fences:
        {"video_prompt": ""}
        """
        let plan: TourPlan = try await askClaude(prompt, images: [styled] + shown.compactMap { job.restyledViews[$0.photo_number] },
                                                 client: client) { (plan: TourPlan) in
            !plan.video_prompt.isEmpty
        }
        return plan.video_prompt
    }

    // MARK: Prompts

    /// LiDAR measurements of what a photo shows, for scale. Only things in view: whole windows and
    /// doors get sizes and their place in the frame; cut-off ones are told to stay cut off. Written by the
    /// app, not Claude, so the numbers are exactly the scan's.
    private func measurements(ofPhoto number: Int?) -> String? {
        guard let roomModel, let number,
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

    /// The layout-locking rules live here in app code, not in Claude's output.
    private static let layoutLock = "Keep the exact same camera position, angle, lens, zoom and framing as image 1: the output must show exactly the same field of view, not wider and not tighter. Keep every wall, the ceiling, the floor outline, and every window, door and opening exactly where they are, with the same size and proportions. Do not add, remove, move or resize any wall, window, door or opening. Window frames, glass panes and the visible glass area stay identical to image 1. Curtains and blinds stay in the same position covering the same area; only their fabric and color may change. Never reveal or invent window area hidden behind a curtain. Furniture must be realistically sized for this room."

    /// Prompt for another view of the room: image 1 is that photo, image 2 the restyle the user picked.
    private func viewPrompt(for job: StyleJob, view: RoomModel.Photo) -> String {
        var lines = [
            "Image 1 is a real photograph of a room. Redesign the interior of image 1.",
            "Image 2 is the SAME room, already redesigned, photographed from another angle. Match its materials, colors, lighting and mood. Anything that appears in both images must look identical to image 2. Do not copy image 2's camera view or architecture.",
            Self.layoutLock,
        ]
        if let measurements = measurements(ofPhoto: view.photo_number) { lines.append(measurements) }
        lines.append("Style: \(job.plan.name). \(job.viewPrompts?[view.photo_number] ?? "Restyle this view to match image 2.")")
        lines.append("Photorealistic interior photograph, natural light, sharp detail, straight vertical lines, tidy, no loose cables, no people, no text.")
        return lines.joined(separator: "\n\n")
    }

    private func imagePrompt(for plan: StylePlan, referenceCount: Int) -> String {
        var lines = ["Image 1 is a real photograph of a room. Redesign the interior of image 1."]
        if referenceCount > 0 {
            lines.append("Images 2–\(referenceCount + 1) are style references: borrow their palette, materials and mood, not their architecture.")
        }
        lines.append(Self.layoutLock)
        if let measurements = measurements(ofPhoto: basePhotoNumber) {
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
