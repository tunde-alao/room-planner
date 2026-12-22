import SwiftUI
import RoomPlan
import ARKit
import CoreImage

/// Photo grabbed from the live camera feed while scanning, with the camera pose
/// at that moment (RoomPlan world space: meters, y up, floor plan in x/z).
struct ScanPhoto: Identifiable, Hashable {
    let id = UUID()
    let fileURL: URL
    /// Camera position in world space (x, z), meters.
    let position: SIMD2<Float>
    /// Direction the camera looks in the floor plane, degrees (atan2(x, z)).
    let headingDeg: Float
    /// Camera tilt: negative looks down, positive looks up.
    var pitchDeg: Float = 0
    /// How fast the camera moved when this was taken: 1 ≈ a steady walk-and-turn pace. Higher means blurrier.
    var motion: Float = 0
    /// World-to-camera and projection matrices for the upright (portrait) photo, saved at capture
    /// time. Projecting a world point with `projection * view` gives its place in this photo.
    var view: simd_float4x4?
    var projection: simd_float4x4?

    static func == (a: ScanPhoto, b: ScanPhoto) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct ScanResult {
    let room: CapturedRoom
    let roomJSONURL: URL
    let usdzURL: URL
    let photos: [ScanPhoto]
    /// Debug: how many candidate photos were kept and why frames were skipped.
    let skipSummary: String
}

/// Full-screen RoomPlan capture. Calls `onFinish` exactly once.
struct RoomScanView: UIViewControllerRepresentable {
    let onFinish: (Result<ScanResult, Error>?) -> Void   // nil = cancelled

    func makeUIViewController(context: Context) -> RoomScanViewController {
        RoomScanViewController(onFinish: onFinish)
    }

    func updateUIViewController(_ vc: RoomScanViewController, context: Context) {}
}

enum ScanError: LocalizedError {
    case noPhotos
    var errorDescription: String? {
        switch self {
        case .noPhotos: return "No room photos were captured. Scan again and slowly pan across each wall."
        }
    }
}

final class RoomScanViewController: UIViewController, RoomCaptureViewDelegate {
    private var onFinish: ((Result<ScanResult, Error>?) -> Void)?
    private var captureView: RoomCaptureView!
    private var processedRoom: CapturedRoom?
    private var frameTimer: Timer?

    private let ciContext = CIContext()
    private let outputDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("scan-\(UUID().uuidString)", isDirectory: true)

    /// Candidate photos. Many are kept while scanning; after the scan, the room geometry picks
    /// the best few (see `RoomModel.selectPhotos`).
    private var photos: [ScanPhoto] = []
    private var lastPose: simd_float4x4?
    static let maxCandidates = 40
    private let minTurnBetween: Float = 20    // degrees, or...
    private let minMoveBetween: Float = 0.75  // ...meters from every candidate facing a similar way

    private let doneButton = UIButton(type: .system)
    private let cancelButton = UIButton(type: .system)
    private let hintLabel = UILabel()
    private let debugLabel = UILabel()

    /// How many timer ticks skipped an automatic photo, by the first rule that failed.
    private var skipCounts: [String: Int] = [:]
    private var skipSummary: String {
        let order = ["tracking", "moving", "tilted", "same view", "limit"]
        let parts = order.compactMap { key in skipCounts[key].map { "\(key) \($0)" } }
        return "\(photos.count) candidates; skipped " + (parts.isEmpty ? "none" : parts.joined(separator: " · "))
    }

    init(onFinish: @escaping (Result<ScanResult, Error>?) -> Void) {
        self.onFinish = onFinish
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        captureView = RoomCaptureView(frame: view.bounds)
        captureView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        captureView.delegate = self
        view.addSubview(captureView)

        style(doneButton, title: "Done", filled: true)
        doneButton.addTarget(self, action: #selector(doneTapped), for: .touchUpInside)
        style(cancelButton, title: "Cancel", filled: false)
        cancelButton.addTarget(self, action: #selector(cancelTapped), for: .touchUpInside)

        hintLabel.textColor = .white
        hintLabel.font = .preferredFont(forTextStyle: .footnote)
        hintLabel.textAlignment = .center
        hintLabel.numberOfLines = 0

        debugLabel.textColor = .yellow
        debugLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        debugLabel.textAlignment = .center
        debugLabel.numberOfLines = 0
        #if !DEBUG
        debugLabel.isHidden = true
        #endif

        for v in [doneButton, cancelButton, hintLabel, debugLabel] as [UIView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(v)
        }
        let guide = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            cancelButton.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
            cancelButton.topAnchor.constraint(equalTo: guide.topAnchor, constant: 8),
            doneButton.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -16),
            doneButton.topAnchor.constraint(equalTo: guide.topAnchor, constant: 8),
            hintLabel.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 24),
            hintLabel.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -24),
            hintLabel.bottomAnchor.constraint(equalTo: guide.bottomAnchor, constant: -12),
            debugLabel.topAnchor.constraint(equalTo: doneButton.bottomAnchor, constant: 8),
            debugLabel.leadingAnchor.constraint(equalTo: guide.leadingAnchor, constant: 16),
            debugLabel.trailingAnchor.constraint(equalTo: guide.trailingAnchor, constant: -16),
        ])
        hintLabel.text = "Walk slowly around the room and point at every wall. Pause for a moment in each corner, holding the phone level."
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard frameTimer == nil, processedRoom == nil else { return }
        captureView.captureSession.run(configuration: RoomCaptureSession.Configuration())
        frameTimer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in
            self?.grabFrameIfUseful()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        frameTimer?.invalidate()
        frameTimer = nil
    }

    // MARK: - Buttons

    @objc private func doneTapped() {
        if processedRoom == nil {
            // First tap: stop scanning. Apple processes the scan and shows its 3D preview.
            if photos.isEmpty { grabFrameIfUseful(force: true) }
            frameTimer?.invalidate()
            frameTimer = nil
            captureView.captureSession.stop()
            doneButton.isEnabled = false
            doneButton.setTitle("Processing…", for: .normal)
            hintLabel.text = "Building your 3D room…"
        } else {
            exportAndFinish()
        }
    }

    @objc private func cancelTapped() {
        frameTimer?.invalidate()
        captureView.captureSession.stop()
        finish(nil)
    }

    // MARK: - RoomCaptureViewDelegate

    func captureView(shouldPresent roomDataForProcessing: CapturedRoomData, error: Error?) -> Bool {
        true
    }

    func captureView(didPresent processedResult: CapturedRoom, error: Error?) {
        if let error {
            finish(.failure(error))
            return
        }
        processedRoom = processedResult
        doneButton.isEnabled = true
        doneButton.setTitle("Use this scan", for: .normal)
        hintLabel.text = "Tap “Use this scan” to continue."
        debugLabel.text = "Auto photos skipped: \(skipSummary)"
    }

    // MARK: - Photo capture from the live AR feed

    /// Polls the session's current ARFrame and keeps it as a candidate photo when the camera is steady
    /// and facing somewhere new. Deliberately loose: the room geometry picks the best ones after the
    /// scan. Never takes over the ARSession delegate (RoomPlan owns it) and never retains the ARFrame.
    @discardableResult
    private func grabFrameIfUseful(force: Bool = false) -> Bool {
        guard let frame = captureView.captureSession.arSession.currentFrame else { return false }
        func skip(_ reason: String) -> Bool {
            skipCounts[reason, default: 0] += 1
            debugLabel.text = skipSummary
            return false
        }
        guard photos.count < Self.maxCandidates else { return skip("limit") }
        guard case .normal = frame.camera.trackingState else { return skip("tracking") }

        let pose = frame.camera.transform
        let previousPose = lastPose
        lastPose = pose

        let fwd = forward(of: pose)
        let heading = atan2(fwd.x, fwd.z) * 180 / .pi
        let position = SIMD2(pose.columns.3.x, pose.columns.3.z)
        // Motion since the last tick (0.4 s ago): 1 ≈ 0.15 m or 15°. Only very fast moves are skipped
        // here; the rest are kept and blurrier ones score lower when photos are picked.
        var motion: Float = 0
        if let last = previousPose {
            let moved = simd_distance(pose.columns.3, last.columns.3)
            let turn = angleBetween(forward(of: pose), forward(of: last))
            motion = max(moved / 0.15, turn / 15)
        }
        if !force {
            guard previousPose != nil else { return skip("moving") }
            if motion > 3 { return skip("moving") }
            guard abs(fwd.y) < 0.57 else { return skip("tilted") }   // 35° up or down: floor or ceiling only
            // Something new: a different direction, or the same direction from somewhere else.
            let isNew = photos.allSatisfy { p in
                headingDiff(p.headingDeg, heading) >= minTurnBetween || simd_distance(p.position, position) >= minMoveBetween
            }
            guard isNew else { return skip("same view") }
        }

        // capturedImage is landscape (sensor native); .right makes it upright for portrait.
        let image = CIImage(cvPixelBuffer: frame.capturedImage).oriented(.right)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = ciContext.jpegRepresentation(
                of: image, colorSpace: colorSpace,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.85])
        else { return false }

        let url = outputDir.appendingPathComponent("photo-\(photos.count + 1).jpg")
        do {
            try jpeg.write(to: url)
        } catch {
            return false
        }
        // Matrices for the upright photo. The JPEG is the sensor image turned 90° clockwise, which is
        // what ARKit's .portrait orientation describes; the viewport has the photo's own size and aspect.
        let sensor = frame.camera.imageResolution
        let portraitSize = CGSize(width: sensor.height, height: sensor.width)
        photos.append(ScanPhoto(fileURL: url,
                                position: position,
                                headingDeg: heading,
                                pitchDeg: asin(simd_clamp(fwd.y, -1, 1)) * 180 / .pi,
                                motion: motion,
                                view: frame.camera.viewMatrix(for: .portrait),
                                projection: frame.camera.projectionMatrix(for: .portrait, viewportSize: portraitSize,
                                                                          zNear: 0.05, zFar: 50)))
        debugLabel.text = skipSummary
        return true
    }

    // MARK: - Export

    private func exportAndFinish() {
        guard let room = processedRoom else { return }
        guard !photos.isEmpty else {
            finish(.failure(ScanError.noPhotos))
            return
        }
        do {
            let jsonURL = outputDir.appendingPathComponent("room.json")
            let usdzURL = outputDir.appendingPathComponent("room.usdz")
            try JSONEncoder().encode(room).write(to: jsonURL)
            try room.export(to: usdzURL, exportOptions: .parametric)
            finish(.success(ScanResult(room: room, roomJSONURL: jsonURL, usdzURL: usdzURL, photos: photos,
                                       skipSummary: skipSummary)))
        } catch {
            finish(.failure(error))
        }
    }

    private func finish(_ result: Result<ScanResult, Error>?) {
        frameTimer?.invalidate()
        frameTimer = nil
        let callback = onFinish
        onFinish = nil
        callback?(result)
    }

    // MARK: - Helpers

    private func style(_ button: UIButton, title: String, filled: Bool) {
        var config: UIButton.Configuration = filled ? .filled() : .gray()
        config.title = title
        config.cornerStyle = .capsule
        button.configuration = config
    }
}

private func forward(of t: simd_float4x4) -> SIMD3<Float> {
    // The camera looks down its local -Z axis.
    -SIMD3(t.columns.2.x, t.columns.2.y, t.columns.2.z)
}

private func angleBetween(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
    let d = simd_clamp(simd_dot(simd_normalize(a), simd_normalize(b)), -1, 1)
    return acos(d) * 180 / .pi
}

private func headingDiff(_ a: Float, _ b: Float) -> Float {
    let d = abs(a - b).truncatingRemainder(dividingBy: 360)
    return min(d, 360 - d)
}
