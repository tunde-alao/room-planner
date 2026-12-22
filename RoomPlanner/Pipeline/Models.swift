import Foundation

/// fal endpoints and knobs. Change models or cost here.
enum AppConfig {
    /// Claude, called through fal's OpenRouter endpoint (supports images).
    static let llmEndpoint = "openrouter/router/vision"
    static let claudeModel = "anthropic/claude-sonnet-5"

    /// Nano Banana Pro image edit: about $0.15 per image.
    static let imageEndpoint = "fal-ai/nano-banana-pro/edit"
    static let imageResolution = "2K"

    /// Kling v3 Pro image-to-video: about $0.112 per second with audio off.
    static let videoEndpoint = "fal-ai/kling-video/v3/pro/image-to-video"
    static let tourSeconds = "10"  // "3"..."15"; about $1.12 per 10 s tour

    /// With a scan, a tour first restyles this many of the room's other photos (about $0.15 each), so
    /// Kling sees the whole room in the new style. Kling takes at most 4.
    static let maxTourViews = 4

    static let styleCount = 5
    /// How many styles get a tour video automatically. 0 = the user picks with "Make a tour video".
    static let autoTourCount = 0
    /// Photos kept from a scan's candidates and sent to Claude (the best one is redesigned).
    static let maxRoomPhotosForClaude = 6
    static let maxReferences = 4
}

/// What the user brings to the design step.
struct DesignInput {
    /// Local JPEG files of the room (scan photos or a picked photo).
    var roomPhotos: [URL]
    /// Measurements from the LiDAR scan. Nil in photo-only mode.
    var roomModel: RoomModel?
    /// JPEG data of optional inspiration images.
    var references: [Data]
    /// Optional free-text brief from the user, e.g. "turn it into a home office".
    var request: String = ""
    /// Which room photo to redesign (0-based). Set from the scan geometry, or tapped by the user.
    /// Nil lets Claude choose.
    var basePhotoIndex: Int?
    /// Debug: why the scanner skipped automatic photos.
    var scanDiagnostics: String?
}

/// Claude's plan for one styling of the room. Only image_prompt is required;
/// anything else Claude leaves out gets a sensible default instead of failing the run.
struct StylePlan: Decodable, Hashable {
    let name: String
    let tagline: String
    let uses_references: Bool?
    let image_prompt: String
    let video_prompt: String

    static let defaultVideoPrompt = "Smooth cinematic drone tour of the whole room: the camera starts on this view, glides back and turns slowly to reveal each wall in turn, then ends on a wide view across the room."

    init(name: String, tagline: String, uses_references: Bool?, image_prompt: String, video_prompt: String) {
        self.name = name
        self.tagline = tagline
        self.uses_references = uses_references
        self.image_prompt = image_prompt
        self.video_prompt = video_prompt
    }

    private enum CodingKeys: String, CodingKey { case name, tagline, uses_references, image_prompt, video_prompt }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        image_prompt = try c.decode(String.self, forKey: .image_prompt)
        name = (try? c.decode(String.self, forKey: .name)) ?? "New look"
        tagline = (try? c.decode(String.self, forKey: .tagline)) ?? ""
        uses_references = try? c.decode(Bool.self, forKey: .uses_references)
        let video = (try? c.decode(String.self, forKey: .video_prompt)) ?? ""
        video_prompt = video.isEmpty ? Self.defaultVideoPrompt : video
    }
}

struct DesignPlan: Decodable {
    let base_photo: Int?
    let styles: [StylePlan]
}

/// Claude's prompts for restyling the room's other photos to match the chosen restyle.
struct ViewPlan: Decodable {
    struct View: Decodable {
        let photo_number: Int
        let image_prompt: String
    }
    let views: [View]
}

/// Claude's camera route through the restyled views.
struct TourPlan: Decodable {
    let video_prompt: String
}

@Observable
final class StyleJob: Identifiable {
    enum Status: Equatable {
        case waiting
        case styling(String)
        case ready              // restyled image done, no video requested yet
        case preparingTour(String)  // restyling the room's other views, planning the route
        case filming(String)
        case done
        case failed(String)
    }

    let id = UUID()
    let plan: StylePlan
    /// Whether Nano Banana gets the inspiration images for this style. Decided in app code.
    let useReferences: Bool
    var status: Status = .waiting
    var imageURL: URL?
    var videoURL: URL?

    /// Finished tour preparation, kept so a retry doesn't pay for it again.
    var viewPrompts: [Int: String]?      // by photo number
    var restyledViews: [Int: String] = [:]   // photo number → image URL
    var tourPrompt: String?

    init(plan: StylePlan, useReferences: Bool = false) {
        self.plan = plan
        self.useReferences = useReferences
    }

    var isFinished: Bool {
        switch status {
        case .ready, .done, .failed: return true
        default: return false
        }
    }
}
