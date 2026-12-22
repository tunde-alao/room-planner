import SwiftUI
import PhotosUI

struct ReviewView: View {
    @Binding var input: DesignInput
    let onUpload: () -> Void
    let onBack: () -> Void

    @State private var pickedRefs: [PhotosPickerItem] = []

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    section("Your room") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(Array(input.roomPhotos.enumerated()), id: \.offset) { index, url in
                                    photoThumbnail(index: index, url: url)
                                }
                            }
                        }
                        if input.roomPhotos.count > 1, input.basePhotoIndex != nil {
                            Text("The photo marked Redesign gets restyled. Tap another to switch.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        #if DEBUG
                        if let diagnostics = input.scanDiagnostics {
                            Text("Debug · auto photos skipped: \(diagnostics)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.orange)
                        }
                        #endif
                        if let model = input.roomModel {
                            VStack(alignment: .leading, spacing: 4) {
                                Label(model.headline, systemImage: "ruler")
                                    .font(.subheadline.weight(.medium))
                                Text(model.counts)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            Label("Photo only: no measurements", systemImage: "info.circle")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }

                    section("What do you want? (optional)") {
                        TextField("e.g. Turn it into a home office, warm and calm", text: $input.request, axis: .vertical)
                            .lineLimit(2...5)
                            .padding(12)
                            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(["Home office", "Cosy bedroom", "Guest room", "Kids' playroom", "Reading nook"], id: \.self) { idea in
                                    Button(idea) { input.request = idea }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                }
                            }
                        }
                    }

                    section("Inspiration photos (optional)") {
                        Text("Add up to \(AppConfig.maxReferences) photos of rooms or styles you love.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 10) {
                                ForEach(Array(input.references.enumerated()), id: \.offset) { index, data in
                                    ZStack(alignment: .topTrailing) {
                                        if let image = UIImage(data: data) {
                                            Image(uiImage: image)
                                                .resizable()
                                                .scaledToFill()
                                                .frame(width: 90, height: 90)
                                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                        }
                                        Button {
                                            input.references.remove(at: index)
                                        } label: {
                                            Image(systemName: "xmark.circle.fill")
                                                .symbolRenderingMode(.palette)
                                                .foregroundStyle(.white, .black.opacity(0.6))
                                        }
                                        .padding(4)
                                    }
                                }
                                if input.references.count < AppConfig.maxReferences {
                                    PhotosPicker(selection: $pickedRefs,
                                                 maxSelectionCount: AppConfig.maxReferences - input.references.count,
                                                 matching: .images) {
                                        RoundedRectangle(cornerRadius: 10)
                                            .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [5]))
                                            .foregroundStyle(.secondary)
                                            .frame(width: 90, height: 90)
                                            .overlay(Image(systemName: "plus").font(.title2))
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(20)
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 6) {
                    Button(action: onUpload) {
                        Label("Upload & design", systemImage: "sparkles")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    Text("Makes \(AppConfig.styleCount) restyles of your room. Then pick one for a drone tour.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(20)
                .background(.bar)
            }
            .navigationTitle("Ready to design")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Start over", action: onBack)
                }
            }
            .onChange(of: pickedRefs) { _, items in
                guard !items.isEmpty else { return }
                pickedRefs = []
                Task {
                    for item in items {
                        if let data = try? await item.loadTransferable(type: Data.self),
                           input.references.count < AppConfig.maxReferences {
                            input.references.append(downscaledJPEG(data, maxSide: 1536))
                        }
                    }
                }
            }
        }
    }

    private func photoThumbnail(index: Int, url: URL) -> some View {
        let isBase = input.basePhotoIndex == index
        return VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .topLeading) {
                LocalImage(url: url)
                    .frame(width: 120, height: 160)
                #if DEBUG
                if let outlines = input.roomModel?.photoOutlines, outlines.indices.contains(index) {
                    OutlineOverlay(outlines: outlines[index])
                        .frame(width: 120, height: 160)
                }
                #endif
                if isBase {
                    Text("Redesign")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.tint, in: Capsule())
                        .foregroundStyle(.white)
                        .padding(6)
                }
            }
            .frame(width: 120, height: 160)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(isBase ? Color.accentColor : .clear, lineWidth: 3)
            }
            .onTapGesture {
                if input.roomModel != nil { input.basePhotoIndex = index }
            }
            #if DEBUG
            if let photo = input.roomModel?.photos.first(where: { $0.photo_number == index + 1 }),
               let floor = photo.floor_pct {
                Text("floor \(floor)% · ceil \(photo.ceiling_pct ?? 0)% · \(Int(photo.pitch_deg ?? 0))°\n"
                     + "whole \(photo.whole_in_view?.count ?? 0) · part \(photo.partly_in_view?.count ?? 0)"
                     + (photo.view_depth_m.map { String(format: " · %.1f m", $0) } ?? ""))
                    .font(.system(size: 9).monospaced())
                    .foregroundStyle(.secondary)
                    .frame(width: 120, alignment: .leading)
            }
            #endif
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            content()
        }
    }
}

/// Shows a local image file.
struct LocalImage: View {
    let url: URL

    var body: some View {
        if let image = UIImage(contentsOfFile: url.path) {
            Image(uiImage: image).resizable().scaledToFill()
        } else {
            Color.secondary.opacity(0.2)
        }
    }
}

/// Debug: draws where the scan says each window (blue), door (orange) and opening (green) sits in a photo.
struct OutlineOverlay: View {
    let outlines: [PhotoOutline]

    var body: some View {
        Canvas { context, size in
            for outline in outlines {
                var path = Path()
                for (i, p) in outline.points.enumerated() {
                    let point = CGPoint(x: p.x * size.width, y: p.y * size.height)
                    if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                path.closeSubpath()
                let color: Color = outline.kind == "window" ? .blue : outline.kind == "door" ? .orange : .green
                context.stroke(path, with: .color(color), lineWidth: 2)
            }
        }
        .allowsHitTesting(false)
    }
}
