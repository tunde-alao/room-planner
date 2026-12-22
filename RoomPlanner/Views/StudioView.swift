import SwiftUI
import AVKit
import Photos

struct StudioView: View {
    let studio: DesignStudio
    let onStartOver: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    ForEach(studio.jobs) { job in
                        StyleCard(job: job,
                                  onRetry: { studio.retry(job) },
                                  onMakeTour: { studio.makeTour(job) })
                    }
                }
                .padding(20)
            }
            .navigationTitle("Your designs")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(studio.isRunning ? "Cancel" : "Start over", action: onStartOver)
                }
            }
        }
    }

    @ViewBuilder
    private var header: some View {
        switch studio.phase {
        case .idle, .uploading:
            progressRow("Uploading your room…")
        case .planning:
            progressRow("Claude is studying your room and planning \(AppConfig.styleCount) styles…")
        case .generating:
            progressRow(studio.jobs.contains { if case .preparingTour = $0.status { return true }; return false }
                        ? "Restyling the rest of your room for the tour. Keep the app open."
                        : studio.jobs.contains { if case .filming = $0.status { return true }; return false }
                        ? "Filming your drone tour. This takes a few minutes; keep the app open."
                        : "Restyling your room in \(AppConfig.styleCount) styles. Keep the app open.")
        case .finished:
            VStack(alignment: .leading, spacing: 4) {
                Label("Your designs are ready", systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.green)
                Text("Pick a favourite and tap “Make a drone tour” to fly through it.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 8) {
                Label("Couldn't finish", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func progressRow(_ text: String) -> some View {
        HStack(spacing: 12) {
            ProgressView()
            Text(text).font(.subheadline).foregroundStyle(.secondary)
        }
    }
}

private struct StyleCard: View {
    let job: StyleJob
    let onRetry: () -> Void
    let onMakeTour: () -> Void

    @State private var player: AVPlayer?
    @State private var saveState: String?
    @State private var styledImage: UIImage?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(job.plan.name).font(.title3.bold())
                Text(job.plan.tagline).font(.subheadline).foregroundStyle(.secondary)
            }

            // Fixed-shape frame that matches the restyled image (video is filmed from it).
            Color.secondary.opacity(0.15)
                .aspectRatio(mediaAspect, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .overlay { media }
                .clipShape(RoundedRectangle(cornerRadius: 16))

            statusRow
        }
        .onChange(of: job.videoURL, initial: true) { _, url in
            guard let url, player == nil else { return }
            let p = AVPlayer(url: url)
            p.isMuted = true
            p.actionAtItemEnd = .none
            // Loop the tour.
            NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                                   object: p.currentItem, queue: .main) { _ in
                p.seek(to: .zero)
                p.play()
            }
            player = p
            p.play()
        }
        .task(id: job.imageURL) {
            guard let url = job.imageURL, styledImage == nil,
                  let (data, _) = try? await URLSession.shared.data(from: url) else { return }
            styledImage = UIImage(data: data)
        }
    }

    private var mediaAspect: CGFloat {
        guard let size = styledImage?.size, size.height > 0 else { return 3 / 4 }
        return size.width / size.height
    }

    @ViewBuilder
    private var media: some View {
        if let player {
            VideoPlayer(player: player)
        } else if let styledImage {
            Image(uiImage: styledImage).resizable().scaledToFill()
        } else {
            Image(systemName: "paintbrush").font(.largeTitle).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var statusRow: some View {
        switch job.status {
        case .waiting:
            status("Waiting…", spinning: true)
        case .styling(let s):
            status("Restyling the room · \(s)", spinning: true)
        case .ready:
            Button(action: onMakeTour) {
                Label("Make a drone tour (\(AppConfig.tourSeconds) s)", systemImage: "video")
            }
            .buttonStyle(.bordered)
        case .preparingTour(let s):
            status("Restyling the rest of the room · \(s)", spinning: true)
        case .filming(let s):
            status("Filming the drone tour · \(s)", spinning: true)
        case .done:
            HStack {
                Button {
                    Task { await saveVideo() }
                } label: {
                    Label(saveState ?? "Save to Photos", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
                .disabled(saveState != nil)
                if let url = job.videoURL {
                    ShareLink(item: url) { Label("Share", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.bordered)
                }
            }
        case .failed(let message):
            VStack(alignment: .leading, spacing: 8) {
                Text(message).font(.footnote).foregroundStyle(.red)
                Button("Try again", action: onRetry).buttonStyle(.bordered)
            }
        }
    }

    private func status(_ text: String, spinning: Bool) -> some View {
        HStack(spacing: 8) {
            if spinning { ProgressView().controlSize(.small) }
            Text(text).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func saveVideo() async {
        guard let remote = job.videoURL else { return }
        saveState = "Saving…"
        do {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                saveState = nil
                return
            }
            let (temp, _) = try await URLSession.shared.download(from: remote)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).mp4")
            try FileManager.default.moveItem(at: temp, to: file)
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: file)
            }
            saveState = "Saved"
        } catch {
            saveState = nil
        }
    }
}
