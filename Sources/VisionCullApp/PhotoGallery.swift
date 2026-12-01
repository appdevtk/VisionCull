#if os(macOS)
import SwiftUI
import VisionCullCore

@MainActor
struct PhotoGallery: View {
    let photos: [PhotoEntry]
    @Binding var selection: String?
    var ranks: [String: Int] = [:]
    var allowsZoom = false

    @FocusState private var focused: Bool
    @State private var zoom = 1.0

    var body: some View {
        let index = photos.firstIndex { $0.id == selection } ?? 0
        if photos.indices.contains(index) {
            let photo = photos[index]
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(photo.displayName).font(.headline).lineLimit(1).help(photo.relativePath)
                        HStack(spacing: 8) {
                            if let rank = ranks[photo.id] { Text("Top Pick #\(rank)") }
                            if let score = photo.analysis.aestheticScore, score.isFinite {
                                Text("Vision score \(score, format: .number.precision(.fractionLength(2)))")
                            }
                            if photo.immichSource != nil { Text("Immich preview") }
                        }.font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Previous Photo", systemImage: "chevron.left") { step(from: index, by: -1) }
                        .labelStyle(.iconOnly).disabled(index == 0).help("Previous photo (←)")
                    Text("\(index + 1) / \(photos.count)").font(.callout).monospacedDigit()
                    Button("Next Photo", systemImage: "chevron.right") { step(from: index, by: 1) }
                        .labelStyle(.iconOnly).disabled(index == photos.count - 1).help("Next photo (→)")
                }

                GeometryReader { geometry in
                    let size = geometry.size
                    ScrollView([.horizontal, .vertical]) {
                        Thumbnail(url: photo.file, pixels: allowsZoom ? 3600 : 2400)
                            .frame(width: size.width * zoom, height: size.height * zoom)
                    }
                    .defaultScrollAnchor(.center)
                    .scrollDisabled(zoom == 1)
                    .background(.black.opacity(0.88), in: RoundedRectangle(cornerRadius: 9))
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    .id(photo.id)
                }
                .frame(minHeight: 240, maxHeight: .infinity)
                .accessibilityLabel(photo.displayName)

                if allowsZoom {
                    HStack {
                        Button("Fit") { zoom = 1 }
                        Slider(value: $zoom, in: 1...3) { Text("Zoom") }.frame(width: 170)
                        Text(zoom, format: .percent.precision(.fractionLength(0))).monospacedDigit()
                        Spacer()
                    }.font(.callout)
                }
                if photos.count > 1 { thumbnails(selected: photo.id) }
            }
            .focusable()
            .focusEffectDisabled()
            .focused($focused)
            .onAppear { focused = true }
            .onKeyPress(.leftArrow) {
                step(from: index, by: -1)
                return .handled
            }
            .onKeyPress(.rightArrow) {
                step(from: index, by: 1)
                return .handled
            }
            .onChange(of: selection) { _, _ in zoom = 1 }
        }
    }

    private func thumbnails(selected: String) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 8) {
                    ForEach(photos) { photo in
                        Button {
                            selection = photo.id
                            focused = true
                        } label: {
                            Thumbnail(url: photo.file, pixels: 180).frame(width: 76, height: 54)
                                .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 5))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 5)
                                        .strokeBorder(Color.accentColor, lineWidth: selected == photo.id ? 2 : 0)
                                }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(photo.displayName)
                        .accessibilityAddTraits(selected == photo.id ? .isSelected : [])
                        .help(photo.displayName)
                        .id(photo.id)
                    }
                }.padding(.bottom, 5)
            }
            .frame(height: 68)
            .onAppear { proxy.scrollTo(selected, anchor: .center) }
            .onChange(of: selected) { _, id in proxy.scrollTo(id, anchor: .center) }
        }
    }

    private func step(from index: Int, by offset: Int) {
        let next = index + offset
        if photos.indices.contains(next) { selection = photos[next].id }
        focused = true
    }
}

@MainActor
struct LargePhotoPreview: View {
    @Environment(\.dismiss) private var dismiss
    let photos: [PhotoEntry]
    @Binding var selection: String?
    var ranks: [String: Int] = [:]

    var body: some View {
        VStack(spacing: 12) {
            PhotoGallery(photos: photos, selection: $selection, ranks: ranks, allowsZoom: true)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(minWidth: 740, idealWidth: 1120, minHeight: 520, idealHeight: 760)
    }
}
#endif
