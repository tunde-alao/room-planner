import SwiftUI
import PhotosUI
import RoomPlan

struct HomeView: View {
    let onReady: (DesignInput) -> Void

    @State private var scanning = false
    @State private var pickedPhoto: PhotosPickerItem?
    @State private var errorMessage: String?

    private let lidarAvailable = RoomCaptureSession.isSupported

    var body: some View {
        VStack(spacing: 24) {
            Spacer()
            Image(systemName: "cube.transparent")
                .font(.system(size: 64, weight: .light))
                .foregroundStyle(.tint)
            VStack(spacing: 8) {
                Text("Room Planner")
                    .font(.largeTitle.bold())
                Text("Scan your room and get video tours of it redesigned in new styles, with the same measurements.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            Spacer()

            if lidarAvailable {
                Button {
                    scanning = true
                } label: {
                    Label("Scan my room", systemImage: "viewfinder")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            } else {
                Text("This device has no LiDAR scanner, so it can't measure the room. You can still use a photo.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            PhotosPicker(selection: $pickedPhoto, matching: .images) {
                Label("Use a room photo instead", systemImage: "photo")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
        .padding(24)
        .fullScreenCover(isPresented: $scanning) {
            RoomScanView { result in
                scanning = false
                switch result {
                case .success(let scan):
                    // Keep the best few of the scan's candidate photos; the first is the one to redesign.
                    let photos = RoomModel.selectPhotos(room: scan.room, from: scan.photos,
                                                        keep: AppConfig.maxRoomPhotosForClaude,
                                                        skipSummary: scan.skipSummary)
                    onReady(DesignInput(roomPhotos: photos.map(\.fileURL),
                                        roomModel: RoomModel(room: scan.room, photos: photos),
                                        references: [],
                                        basePhotoIndex: 0,
                                        scanDiagnostics: scan.skipSummary))
                case .failure(let error):
                    errorMessage = error.localizedDescription
                case nil:
                    break
                }
            }
            .ignoresSafeArea()
        }
        .onChange(of: pickedPhoto) { _, item in
            guard let item else { return }
            pickedPhoto = nil
            Task { await usePhoto(item) }
        }
        .alert("Something went wrong", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func usePhoto(_ item: PhotosPickerItem) async {
        do {
            guard let data = try await item.loadTransferable(type: Data.self) else { return }
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("photo-\(UUID().uuidString).jpg")
            try downscaledJPEG(data, maxSide: 2048).write(to: url)
            onReady(DesignInput(roomPhotos: [url], roomModel: nil, references: []))
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
