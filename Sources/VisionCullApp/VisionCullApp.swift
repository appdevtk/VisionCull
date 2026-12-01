import Foundation
import VisionCullCore

#if os(macOS)
import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

@main
@MainActor
struct VisionCullApp: App {
    var body: some Scene {
        WindowGroup("VisionCull") { WorkspaceView() }
            .defaultSize(width: 1240, height: 790)
    }
}

private enum ReviewFilter: String, CaseIterable {
    case all = "All photos"
    case pending = "Pending"
    case approved = "Approved"
    case similar = "Similar photos"
}

private extension PhotoListOrder {
    var label: LocalizedStringKey {
        switch self {
        case .imported: "Import Order"
        case .topPicks: "Top Picks"
        case .visionScore: "Vision Score"
        case .stars: "Stars"
        case .captureDate: "Capture Date"
        case .fileName: "File Name"
        }
    }
}

private struct MetadataDraft: Equatable {
    var metadata: PhotoMetadata
    var keywords: String
    var topics: String
    var moods: String
    var styles: String
    var latitude: String
    var longitude: String

    init(_ metadata: PhotoMetadata) {
        self.metadata = metadata
        keywords = metadata.subjects.joined(separator: ", ")
        topics = metadata.topics.joined(separator: ", ")
        moods = metadata.moods.joined(separator: ", ")
        styles = metadata.styles.joined(separator: ", ")
        latitude = metadata.latitude.map { String($0) } ?? ""
        longitude = metadata.longitude.map { String($0) } ?? ""
    }

    func value() throws -> PhotoMetadata {
        var result = metadata
        result.subjects = keywords.components(separatedBy: ",")
        result.topics = topics.components(separatedBy: ",")
        result.moods = moods.components(separatedBy: ",")
        result.styles = styles.components(separatedBy: ",")
        let lat = latitude.trimmingCharacters(in: .whitespacesAndNewlines)
        let lon = longitude.trimmingCharacters(in: .whitespacesAndNewlines)
        result.latitude = lat.isEmpty ? nil : Double(lat)
        result.longitude = lon.isEmpty ? nil : Double(lon)
        if (!lat.isEmpty && result.latitude == nil) || (!lon.isEmpty && result.longitude == nil) {
            throw WorkflowError.message("Enter decimal GPS coordinates, using a dot as the decimal separator.")
        }
        return try result.validated()
    }
}

@MainActor
private final class Workspace: ObservableObject {
    @Published var review: Review?
    @Published private(set) var immichConnection: ImmichConnection?
    @Published var selection: String?
    @Published var marked = Set<String>()
    @Published var topPicks: (ranks: [String: Int], filters: TopPicksPanel.Filters)?
    @Published var drafts: [String: MetadataDraft] = [:]
    @Published var matches: [String: [String]] = [:]
    @Published var activity: String?
    @Published private(set) var scanProgress: ScanProgress?
    @Published var status = ""
    @Published var alert: String?
    @Published var sourceName = ""
    @Published var duplicates = false
    @Published var subjectPalette = false
    @Published var allowICloud = false
    @Published var photosLimit = 50
    @Published var photosPage = 1

    private var analyzer: LocalVisionAnalyzer {
        LocalVisionAnalyzer(includeDuplicates: duplicates, includeSubjectPalette: subjectPalette)
    }

    func openFolder() {
        guard let url = chooseFolder("Scan Folder") else { return }
        let analyzer = analyzer
        load("Scanning \(url.lastPathComponent)…", source: url.lastPathComponent) { onProgress in
            try PhotoScanner(analyzer: analyzer).scan(folder: url, onProgress: onProgress)
        }
    }

    func openPhotos() {
        let scanner = PhotoScanner(analyzer: analyzer)
        let limit = photosLimit
        let offset = (photosPage - 1) * limit
        let download = allowICloud
        load("Reading Apple Photos…", source: "Apple Photos") { onProgress in
            try await ApplePhotos.scan(scanner: scanner, limit: limit, offset: offset, allowICloud: download, onProgress: onProgress)
        }
    }

    func openImmich(_ review: Review, album: ImmichAlbum, connection: ImmichConnection) {
        load("Opening Immich review…", source: album.albumName, connection: connection) { _ in review }
    }

    func openReview() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        if panel.runModal() == .OK, let url = panel.url {
            load("Opening review…", source: url.deletingPathExtension().lastPathComponent) { _ in try Review.read(url) }
        }
    }

    func saveReview() {
        guard let review, checkForDrafts() else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "VisionCull Review.json"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try review.write(url, replacingReview: FileManager.default.fileExists(atPath: url.path))
                status = "Saved review."
            } catch { alert = error.localizedDescription }
        }
    }

    func apply(_ metadata: PhotoMetadata, to id: String) throws {
        guard var review, let index = review.photos.firstIndex(where: { $0.id == id }) else {
            throw WorkflowError.message("This photo is no longer in the review.")
        }
        let verified = try metadata.validated()
        if review.photos[index].metadata != verified {
            review.photos[index].metadata = verified
            review.photos[index].approved = false
        }
        self.review = review
        status = "Saved edits for \(review.photos[index].displayName)."
        drafts.removeValue(forKey: id)
    }

    func mark(_ id: String, enabled: Bool) {
        if enabled { marked.insert(id) } else { marked.remove(id) }
    }

    func approve(_ ids: Set<String>, expected: [String: PhotoMetadata]) async throws -> [PhotoEntry] {
        guard let review, drafts.isEmpty else {
            throw WorkflowError.message("Save or discard unsaved metadata edits first.")
        }
        let updated = try await Task.detached(priority: .userInitiated) {
            try TagVocabulary().approve(review, ids: ids, expected: expected)
        }.value
        self.review = updated
        status = "Approved \(ids.count) photos and updated your tag vocabulary."
        marked.subtract(ids)
        return updated.photos.filter { ids.contains($0.id) }
    }

    func revoke(_ id: String) {
        activity = "Revoking approval…"
        Task {
            defer { activity = nil }
            do {
                try await Task.detached { try TagVocabulary().forget(id) }.value
                if let index = review?.photos.firstIndex(where: { $0.id == id }) {
                    review?.photos[index].approved = false
                }
                status = "Revoked approval and removed the example from your tag vocabulary."
            } catch { alert = error.localizedDescription }
        }
    }

    func applyBatchEdit(_ edit: BatchMetadataEdit, aliases: [TagAlias]) throws {
        guard let review else { return }
        guard drafts.isEmpty else { throw WorkflowError.message("Save or discard unsaved metadata edits first.") }
        self.review = try edit.applying(to: review, ids: marked, aliases: aliases)
        status = "Applied edits to \(marked.count) marked photos."
    }

    func setFavorite(_ id: String, members: [String]) {
        review?.setFavorite(id, in: members)
    }

    func applyCaptions(_ result: CaptionBatch) {
        guard let review else { return }
        self.review = result.applying(to: review)
        status = "Received \(result.captions.count) descriptions. Review changes before approval."
    }

    func export(alongside: Bool) {
        guard let review, checkForDrafts() else { return }
        let target: SidecarTarget
        if alongside {
            target = .alongside
        } else {
            guard let url = chooseFolder("Choose XMP Export Folder", create: true) else { return }
            target = .folder(url)
        }
        activity = "Exporting XMP…"
        Task {
            defer { activity = nil }
            do {
                let urls = try await Task.detached(priority: .userInitiated) { try XMP.export(review, to: target) }.value
                status = "Exported \(urls.count) XMP sidecars."
            } catch { alert = error.localizedDescription }
        }
    }

    private func chooseFolder(_ prompt: String, create: Bool = false) -> URL? {
        let panel = NSOpenPanel()
        panel.prompt = prompt
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = create
        return panel.runModal() == .OK ? panel.url : nil
    }

    func checkForDrafts() -> Bool {
        guard drafts.isEmpty else {
            alert = "Save or discard unsaved metadata edits first. A pencil marks photos with unsaved edits."
            return false
        }
        return true
    }

    private func load(
        _ label: String, source: String, connection: ImmichConnection? = nil,
        operation: @escaping @Sendable (ScanProgressHandler?) async throws -> Review
    ) {
        guard activity == nil, checkForDrafts() else { return }
        activity = label
        let (updates, continuation) = AsyncStream<ScanProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let loading = Task.detached(priority: .userInitiated) {
            defer { continuation.finish() }
            let review = try await operation { continuation.yield($0) }
            if review.photos.contains(where: { $0.analysis.featurePrint?.isEmpty == false }) {
                continuation.yield(ScanProgress(.groupingSimilarPhotos))
            }
            let groups = review.duplicateGroups()
            let links = Dictionary(uniqueKeysWithValues: groups.flatMap { group in
                group.map { ($0, group) }
            })
            return (review, links)
        }
        Task {
            defer {
                scanProgress = nil
                activity = nil
            }
            for await update in updates { scanProgress = update }
            do {
                let (result, matches) = try await loading.value
                review = result
                immichConnection = connection
                self.matches = matches
                sourceName = source
                marked.removeAll()
                topPicks = nil
                selection = result.photos.first?.id
                status = "\(result.photos.count) photos · \(result.analyzed) analyzed · \(result.reused) cached"
            } catch { alert = error.localizedDescription }
        }
    }
}

private enum ReviewPanel: String, Identifiable {
    case approval, searches, tags, editing, content, topPicks, captions, immich, immichSource
    var id: String { rawValue }
}

@MainActor
private struct WorkspaceView: View {
    @StateObject private var workspace = Workspace()
    @State private var filter: ReviewFilter = .all
    @State private var order: PhotoListOrder = .imported
    @State private var ascending = false
    @State private var showLargePreview = false
    @State private var previewSelection: String?
    @State private var query = ""
    @State private var photosOptions = false
    @State private var showIssues = false
    @State private var approvalIDs = Set<String>()
    @State private var confirmAlongside = false
    @State private var toolsPanel: ReviewPanel?
    @State private var preferences = ReviewPreferences()
    @State private var savedSearch: SavedSearch?

    private var photos: [PhotoEntry] { workspace.review?.photos ?? [] }
    private var visible: [PhotoEntry] {
        let first = savedSearch?.query.matching(photos, aliases: preferences.aliases) ?? photos
        return ReviewFilterQuery(text: query).matching(first, aliases: preferences.aliases).filter { photo in
            let matches: Bool
            switch filter {
            case .all: matches = true
            case .pending: matches = !photo.approved
            case .approved: matches = photo.approved
            case .similar: matches = workspace.matches[photo.id] != nil
            }
            return matches
        }
    }

    var body: some View {
        let visible = visible
        let (listed, ranks) = arranged(visible)
        NavigationSplitView {
            VStack(spacing: 0) {
                listControls(pickCount: listed.prefix { ranks[$0.id] != nil }.count)
                if let savedSearch {
                    HStack {
                        Text(savedSearch.name).font(.callout).lineLimit(1)
                        Spacer()
                        Button("Clear Filter", systemImage: "xmark.circle") { self.savedSearch = nil }.labelStyle(.iconOnly)
                    }.padding(.horizontal, 12).padding(.bottom, 8)
                }
                ScrollViewReader { proxy in
                    List(listed, selection: $workspace.selection) { entry in
                        photoRow(entry, rank: ranks[entry.id]).tag(entry.id).id(entry.id)
                    }
                    .onChange(of: order) { _, _ in
                        if let id = listed.first?.id { proxy.scrollTo(id, anchor: .top) }
                    }
                    .onChange(of: ascending) { _, _ in
                        if let id = listed.first?.id { proxy.scrollTo(id, anchor: .top) }
                    }
                    .onChange(of: workspace.topPicks?.ranks) { _, _ in
                        if order == .topPicks, let id = listed.first?.id { proxy.scrollTo(id, anchor: .top) }
                    }
                }
                HStack {
                    Button("Mark Visible") { workspace.marked.formUnion(visible.map(\.id)) }
                        .disabled(visible.isEmpty)
                    Spacer()
                    Button("Clear Marks") { workspace.marked.removeAll() }
                        .disabled(workspace.marked.isEmpty)
                }
                .padding(10)
            }
            .navigationSplitViewColumnWidth(min: 260, ideal: 315)
            .searchable(text: $query, placement: .sidebar, prompt: "Find photos, topics or moods")
        } detail: {
            VStack(spacing: 0) {
                if let entry = photos.first(where: { $0.id == workspace.selection }) {
                    PhotoInspector(entry: entry, workspace: workspace, aliases: preferences.aliases) {
                        previewSelection = entry.id
                        showLargePreview = true
                    }.id(entry.id)
                } else {
                    ContentUnavailableView {
                        Label("Choose photos to review", systemImage: "photo.on.rectangle.angled")
                    } description: {
                        Text("Open a folder, a photo library, an Immich album, or a saved review.")
                    } actions: {
                        Button("Open Folder…", action: workspace.openFolder).buttonStyle(.borderedProminent)
                        Button("Open Immich Album…", action: openImmich)
                    }
                }
                if workspace.review != nil || workspace.activity != nil {
                    Divider()
                    HStack {
                        if let progress = workspace.scanProgress {
                            ScanProgressView(progress: progress).frame(maxWidth: 420)
                        } else if let activity = workspace.activity {
                            ProgressView().controlSize(.small)
                            Text(activity)
                        } else {
                            Text(workspace.status)
                        }
                        Spacer()
                        if let issues = workspace.review?.issues, !issues.isEmpty {
                            Button("\(issues.count) issues") { showIssues = true }
                        }
                    }
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
            }
            .navigationTitle(workspace.sourceName.isEmpty ? "VisionCull" : workspace.sourceName)
        }
        .toolbar {
            ToolbarItemGroup {
                Menu("Open", systemImage: "folder") {
                    Button("Folder…", action: workspace.openFolder).keyboardShortcut("o")
                    Button("Apple Photos…") { photosOptions = true }
                    Button("Immich Album…", action: openImmich)
                    Button("Saved Review…", action: workspace.openReview)
                    Divider()
                    Toggle("Find Similar Photos", isOn: $workspace.duplicates)
                    Toggle("Analyze Foreground Palette", isOn: $workspace.subjectPalette)
                }
                Button {
                    if workspace.checkForDrafts() {
                        approvalIDs = workspace.marked
                        toolsPanel = .approval
                    }
                } label: {
                    Label("Review \(workspace.marked.count) Marked…", systemImage: "checkmark.circle")
                }
                .disabled(workspace.marked.isEmpty)
                Menu("Tools", systemImage: "slider.horizontal.3") {
                    Button("Top Picks…", action: openTopPicks)
                        .disabled(visible.isEmpty)
                    Button("Saved Searches…") { toolsPanel = .searches }
                    Button("Tag Synonyms…") { toolsPanel = .tags }
                    Button("Find by Content…") { toolsPanel = .content }.disabled(photos.isEmpty)
                    Divider()
                    Button("Edit Marked Photos…") { toolsPanel = .editing }.disabled(workspace.marked.isEmpty || !workspace.drafts.isEmpty)
                    Button("Describe Marked with Claude…") { toolsPanel = .captions }.disabled(workspace.marked.isEmpty || !workspace.drafts.isEmpty)
                    Button("Preview Marked in Immich…") { toolsPanel = .immich }.disabled(workspace.marked.isEmpty || !workspace.drafts.isEmpty)
                }
                Menu("Export", systemImage: "square.and.arrow.up") {
                    Button("Save Review…", action: workspace.saveReview)
                        .disabled(workspace.review == nil)
                    Divider()
                    Button("XMP to Folder…") { workspace.export(alongside: false) }
                        .disabled(!photos.contains(where: \.approved))
                    Button("XMP Next to Originals…") { confirmAlongside = true }
                        .disabled(!photos.contains(where: \.approved) || photos.contains { $0.approved && ($0.fromApplePhotos || $0.immichSource != nil) })
                }
            }
        }
        .disabled(workspace.activity != nil)
        .onAppear {
            do { preferences = try ReviewLibrary().read() }
            catch { workspace.alert = error.localizedDescription }
        }
        .sheet(item: $toolsPanel) { panel in
            switch panel {
            case .approval:
                if let review = workspace.review {
                    ApprovalPanel(review: review, photos: photos.filter { approvalIDs.contains($0.id) },
                                  aliases: preferences.aliases, connection: workspace.immichConnection, approve: workspace.approve)
                }
            case .searches: SavedSearchPanel(preferences: $preferences) { savedSearch = $0 }
            case .tags: TagAliasPanel(preferences: $preferences, photos: photos)
            case .editing:
                BatchEditPanel(count: workspace.marked.count) { edit in
                    try workspace.applyBatchEdit(edit, aliases: preferences.aliases)
                }
            case .content: ContentSearchPanel(photos: photos) { workspace.marked.formUnion($0) }
            case .topPicks:
                if let review = workspace.review {
                    TopPicksPanel(
                        review: review, candidates: visible, aliases: preferences.aliases,
                        filters: workspace.topPicks?.filters ?? TopPicksPanel.Filters(deduplicate: workspace.duplicates),
                        mark: { workspace.marked.formUnion($0) }, useInList: useTopPicks
                    )
                }
            case .captions:
                CaptionPanel(photos: photos.filter { workspace.marked.contains($0.id) }, apply: workspace.applyCaptions)
            case .immich:
                ImmichBatchPanel(photos: photos.filter { workspace.marked.contains($0.id) }, aliases: preferences.aliases, connection: workspace.immichConnection)
            case .immichSource:
                ImmichSourcePanel(aliases: preferences.aliases, findSimilar: workspace.duplicates, subjectPalette: workspace.subjectPalette,
                                  connection: workspace.immichConnection, open: workspace.openImmich)
            }
        }
        .sheet(isPresented: $photosOptions) { photosSheet }
        .sheet(isPresented: $showLargePreview, onDismiss: {
            if let previewSelection { workspace.selection = previewSelection }
        }) {
            let previewPhotos = listed.contains { $0.id == previewSelection } ? listed : photos.filter { $0.id == previewSelection }
            LargePhotoPreview(photos: previewPhotos, selection: $previewSelection, ranks: ranks)
        }
        .sheet(isPresented: $showIssues) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Scan Issues").font(.headline)
                let issues = workspace.review?.issues ?? []
                List(issues.indices, id: \.self) { i in
                    VStack(alignment: .leading) {
                        Text(issues[i].path).fontWeight(.medium).textSelection(.enabled)
                        Text(issues[i].message).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                Button("Done") { showIssues = false }.keyboardShortcut(.defaultAction)
            }
            .padding().frame(width: 620, height: 400)
        }
        .confirmationDialog("Write XMP sidecars next to the originals?", isPresented: $confirmAlongside, titleVisibility: .visible) {
            Button("Write Sidecars") { workspace.export(alongside: true) }
        }
        .alert("VisionCull", isPresented: Binding(get: { workspace.alert != nil }, set: { if !$0 { workspace.alert = nil } })) {
            Button("OK", role: .cancel) { workspace.alert = nil }
        } message: {
            Text(workspace.alert ?? "")
        }
    }

    private func arranged(_ photos: [PhotoEntry]) -> ([PhotoEntry], [String: Int]) {
        guard order == .topPicks else { return (order.sorted(photos, ascending: ascending), [:]) }
        if let ranks = workspace.topPicks?.ranks {
            return (order.sorted(photos, ascending: false, pickRanks: ranks), ranks)
        }
        let sorted = PhotoListOrder.visionScore.sorted(photos, ascending: false)
        let picks = sorted.prefix(PhotoSelectionOptions().limit).prefix { $0.analysis.aestheticScore?.isFinite == true }
        let ranks = Dictionary(uniqueKeysWithValues: picks.enumerated().map { ($0.element.id, $0.offset + 1) })
        return (sorted, ranks)
    }

    private func listControls(pickCount: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leading, horizontalSpacing: 8, verticalSpacing: 7) {
                GridRow {
                    Text("Show")
                    Picker("Show", selection: $filter) {
                        ForEach(ReviewFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().frame(maxWidth: .infinity)
                }
                GridRow {
                    Text("Sort by")
                    HStack(spacing: 6) {
                        Picker("Sort by", selection: Binding(get: { order }, set: { next in
                            order = next
                            ascending = next.defaultAscending
                        })) {
                            ForEach(PhotoListOrder.allCases, id: \.self) { Text($0.label).tag($0) }
                        }.labelsHidden().frame(maxWidth: .infinity)
                        if order.allowsDirection {
                            Button(ascending ? "Ascending" : "Descending", systemImage: ascending ? "arrow.up" : "arrow.down") {
                                ascending.toggle()
                            }.labelStyle(.iconOnly).help("Reverse sort order")
                        }
                    }
                }
            }.font(.callout)
            if order == .topPicks {
                HStack {
                    Text(pickCount == 0 ? "No Top Picks here" : "\(pickCount) picks first")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Settings…", systemImage: "slider.horizontal.3", action: openTopPicks)
                        .controlSize(.small).disabled(visible.isEmpty).help("Top Picks settings")
                }
            }
        }.padding(12)
    }

    private func photoRow(_ entry: PhotoEntry, rank: Int?) -> some View {
        HStack(spacing: 10) {
            Toggle("Mark \(entry.displayName) for approval", isOn: Binding(
                get: { workspace.marked.contains(entry.id) },
                set: { workspace.mark(entry.id, enabled: $0) }
            )).toggleStyle(.checkbox).labelsHidden()
            Thumbnail(url: entry.file, pixels: 120)
                .frame(width: 52, height: 42)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 4))
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.displayName).lineLimit(1)
                rowDetail(entry).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if let rank {
                Text("#\(rank)").font(.caption.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
                    .accessibilityLabel("Top Pick \(rank)")
            }
            if workspace.drafts[entry.id] != nil {
                Image(systemName: "pencil.circle.fill").foregroundStyle(.orange).accessibilityLabel("Unsaved edits")
            } else if entry.approved {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Approved")
            }
        }
    }

    @ViewBuilder private func rowDetail(_ entry: PhotoEntry) -> some View {
        switch order {
        case .topPicks, .visionScore:
            if let score = entry.analysis.aestheticScore, score.isFinite {
                Text("Vision score \(score, format: .number.precision(.fractionLength(2)))")
            } else { Text("No Vision score") }
        case .stars:
            if let rating = entry.metadata.rating { Label("\(rating) / 5", systemImage: "star.fill") }
            else { Text("Unrated") }
        case .captureDate:
            Text(entry.metadata.capturedAt.isEmpty ? "No capture date" : entry.metadata.capturedAt.replacingOccurrences(of: "T", with: " "))
        case .imported, .fileName:
            Text(entry.metadata.category.isEmpty ? entry.relativePath : entry.metadata.category)
        }
    }

    private func openTopPicks() {
        if workspace.checkForDrafts() { toolsPanel = .topPicks }
    }

    private func useTopPicks(_ selection: PhotoSelection, filters: TopPicksPanel.Filters) {
        workspace.topPicks = (ranks: selection.ranks, filters: filters)
        order = .topPicks
        workspace.selection = selection.photos.first?.id
    }

    private func openImmich() {
        if workspace.checkForDrafts() { toolsPanel = .immichSource }
    }

    private var photosSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Read Apple Photos").font(.title2)
            Stepper("\(workspace.photosLimit) photos per page", value: $workspace.photosLimit, in: 10...500, step: 10)
            Stepper("Page \(workspace.photosPage), most recent first", value: $workspace.photosPage, in: 1...1000)
            Toggle("Download iCloud-only originals", isOn: $workspace.allowICloud)
            Text("VisionCull reads still-image originals into its local cache. XMP exports go to a folder you choose.")
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { photosOptions = false }.keyboardShortcut(.cancelAction)
                Button("Scan Library") {
                    photosOptions = false
                    workspace.openPhotos()
                }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 440)
    }
}

@MainActor
private struct PhotoInspector: View {
    let entry: PhotoEntry
    @ObservedObject var workspace: Workspace
    let aliases: [TagAlias]
    let enlarge: () -> Void
    @State private var showImmich = false
    @State private var showComparison = false
    private var comparePhotos: [PhotoEntry] {
        guard let review = workspace.review else { return [] }
        guard let group = workspace.matches[entry.id] else { return review.photos }
        return group.compactMap { id in review.photos.first { $0.id == id } }
    }

    private var draft: Binding<MetadataDraft> {
        Binding(
            get: { workspace.drafts[entry.id] ?? MetadataDraft(entry.metadata) },
            set: { newValue in
                workspace.drafts[entry.id] = newValue == MetadataDraft(entry.metadata) ? nil : newValue
            }
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(entry.displayName).font(.title2.bold()).textSelection(.enabled)
                    Text(entry.relativePath).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    if entry.immichSource != nil {
                        Label("Immich preview", systemImage: "photo")
                            .font(.caption).foregroundStyle(.secondary)
                            .help("Aesthetics and comparison are estimated from the preview.")
                    }
                }
                Button(action: enlarge) {
                    Thumbnail(url: entry.file, pixels: 1600)
                        .frame(maxWidth: .infinity).frame(height: 400)
                        .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain).accessibilityLabel("Enlarge Photo").help("Enlarge this photo")
                HStack {
                    Button("Enlarge…", systemImage: "arrow.up.left.and.arrow.down.right", action: enlarge)
                    if comparePhotos.count >= 2 {
                        Button("Compare Photos…", systemImage: "rectangle.split.2x1") { showComparison = true }
                    }
                }
                if let group = workspace.matches[entry.id] {
                    Text("Similar Photos").font(.headline)
                    ScrollView(.horizontal) {
                        HStack(spacing: 12) {
                            ForEach(group.compactMap { id in workspace.review?.photos.first { $0.id == id } }) { match in
                                Button { workspace.selection = match.id } label: {
                                    VStack {
                                        Thumbnail(url: match.file, pixels: 270).frame(width: 112, height: 76)
                                        Text(match.displayName).font(.caption).lineLimit(1)
                                    }.frame(width: 112)
                                }
                                .buttonStyle(.plain)
                                .disabled(match.id == entry.id)
                            }
                        }
                    }
                }
                AestheticSummary(analysis: entry.analysis)
                Text("Metadata").font(.headline)
                metadataFields
                HStack {
                    Button("Use Original Metadata") { draft.wrappedValue = MetadataDraft(entry.existing) }
                    Button("Save Edits", action: save).buttonStyle(.borderedProminent).disabled(!dirty)
                    if dirty {
                        Button("Discard Edits") { workspace.drafts.removeValue(forKey: entry.id) }
                    }
                    Spacer()
                    if entry.approved {
                        Button("Revoke Approval") { workspace.revoke(entry.id) }
                    }
                    Button("Send to Immich…") { showImmich = true }
                        .disabled(!entry.approved || dirty)
                }
                if dirty {
                    Text("Save edits before approval. Saving a change clears prior approval.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: 840).padding(24)
            .frame(maxWidth: .infinity)
        }
        .sheet(isPresented: $showImmich) {
            if entry.immichSource != nil {
                ImmichBatchPanel(photos: [entry], aliases: aliases, connection: workspace.immichConnection)
            } else {
                ImmichSheet(photo: entry)
            }
        }
        .sheet(isPresented: $showComparison) {
            let group = workspace.matches[entry.id]
            SeriesComparison(
                photos: comparePhotos, starting: entry.id,
                favorite: workspace.review?.suggestedFavorite(in: group ?? [entry.id, comparePhotos.first { $0.id != entry.id }?.id ?? entry.id]),
                grouped: group != nil, selectFavorite: workspace.setFavorite
            )
        }
    }

    private var metadataFields: some View {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 10) {
            GridRow {
                Text("Motifs")
                TextField("Comma-separated keywords", text: draft.keywords).labelsHidden()
            }
            GridRow {
                Text("Topics")
                TextField("e.g. Street photography, Travel", text: draft.topics).labelsHidden()
            }
            GridRow {
                Text("Moods")
                TextField("e.g. Calm, Dramatic", text: draft.moods).labelsHidden()
            }
            GridRow {
                Text("Styles")
                TextField("e.g. Warm tones, High contrast", text: draft.styles).labelsHidden()
            }
            GridRow {
                Text("Star rating")
                Picker("Star rating", selection: draft.metadata.rating) {
                    Text("Unrated").tag(nil as Int?)
                    ForEach(1...5, id: \.self) { stars in
                        Text("\(stars) / 5").tag(stars as Int?)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            GridRow {
                Text("Category")
                TextField("Category", text: draft.metadata.category).labelsHidden()
            }
            GridRow {
                Text("Description")
                TextField("Short description", text: draft.metadata.description, axis: .vertical)
                    .labelsHidden().lineLimit(2...4)
            }
            GridRow {
                Text("Capture date")
                TextField("YYYY-MM-DD or YYYY-MM-DDThh:mm:ss±hh:mm", text: draft.metadata.capturedAt).labelsHidden()
            }
            GridRow {
                Text("GPS")
                HStack {
                    TextField("Latitude", text: draft.latitude)
                    TextField("Longitude", text: draft.longitude)
                }
            }
        }
    }

    private var dirty: Bool { workspace.drafts[entry.id] != nil }

    private func save() {
        do {
            try workspace.apply(draft.wrappedValue.value(), to: entry.id)
        } catch { workspace.alert = error.localizedDescription }
    }
}

private struct AestheticSummary: View {
    let analysis: ImageAnalysis

    var body: some View {
        if analysis.aestheticScore != nil || analysis.appearance != nil {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Aesthetics").font(.headline)
                    Spacer()
                    if let score = analysis.aestheticScore {
                        Text("Vision score \(score, format: .number.precision(.fractionLength(2)))")
                            .help("Apple Vision’s score from −1 to +1. Set your own stars below.")
                    }
                }
                if analysis.isUtility == true {
                    Label("Utility image according to Vision", systemImage: "doc.viewfinder")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let appearance = analysis.appearance {
                    Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 6) {
                        GridRow {
                            metric("Brightness", appearance.brightness)
                            metric("Contrast", appearance.contrast)
                            metric("Saturation", appearance.saturation)
                        }
                        GridRow {
                            metric("Deep shadows", appearance.shadowFraction)
                            metric("Near-white highlights", appearance.highlightFraction)
                            Text("Palette: \(paletteTone(appearance.warmth))")
                        }
                    }
                    .font(.callout)
                    .help("Estimated from a small preview. Contrast measures the central luma range.")
                    if !appearance.palette.isEmpty {
                        palette(appearance.palette)
                    }
                }
                if let subject = analysis.subjectPalette {
                    Text("Foreground \(subject.coverage, format: .percent.precision(.fractionLength(0)))").font(.callout)
                    palette(subject.colors)
                }
                if let labels = analysis.classifications, !labels.isEmpty {
                    DisclosureGroup("Recognized labels") {
                        ForEach(labels.indices, id: \.self) { index in
                            let label = labels[index]
                            LabeledContent(label.name, value: label.confidence.formatted(.percent.precision(.fractionLength(0))))
                                .font(.callout)
                        }
                    }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func palette(_ colors: [String]) -> some View {
        HStack(spacing: 10) {
            ForEach(colors, id: \.self) { hex in
                HStack(spacing: 4) {
                    Circle().fill(swatch(hex)).overlay { Circle().strokeBorder(Color.secondary.opacity(0.5), lineWidth: 1) }
                        .frame(width: 12, height: 12).accessibilityHidden(true)
                    Text(hex).font(.caption.monospaced())
                }
            }
        }
    }

    private func metric(_ title: String, _ value: Double) -> some View {
        Text("\(title): \(value, format: .percent.precision(.fractionLength(0)))")
    }

    private func paletteTone(_ warmth: Double) -> String {
        if warmth >= 0.10 { return "Warm" }
        if warmth <= -0.10 { return "Cool" }
        return "Neutral"
    }

    private func swatch(_ hex: String) -> Color {
        let rgb = UInt32(hex.dropFirst(), radix: 16) ?? 0
        return Color(red: Double((rgb >> 16) & 255) / 255, green: Double((rgb >> 8) & 255) / 255, blue: Double(rgb & 255) / 255)
    }
}

struct Thumbnail: View {
    let url: URL
    let pixels: Int
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            } else {
                Image(systemName: "photo").foregroundStyle(.secondary)
            }
        }
        .accessibilityHidden(true)
        .task(id: url) {
            image = nil
            let result = await Task.detached(priority: .utility) {
                let options = [kCGImageSourceShouldCache: false] as CFDictionary
                guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else { return nil as CGImage? }
                let resize = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: pixels,
                ] as CFDictionary
                return CGImageSourceCreateThumbnailAtIndex(source, 0, resize)
            }.value
            if !Task.isCancelled { image = result }
        }
    }
}

@MainActor
private struct ImmichSheet: View {
    enum Action: String, CaseIterable {
        case update = "Update Existing"
        case upload = "Upload New"
    }

    let photo: PhotoEntry
    @Environment(\.dismiss) private var dismiss
    @State private var action: Action = .update
    @State private var server = ""
    @State private var key = ""
    @State private var asset = ""
    @State private var album = ""
    @State private var confirmed = false
    @State private var busy = false
    @State private var completed = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Send to Immich").font(.title2)
            Text(photo.displayName).font(.headline)
            Picker("Action", selection: $action) {
                ForEach(Action.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            TextField("Immich HTTPS URL", text: $server)
            SecureField("Immich API key", text: $key)
            if action == .update { TextField("Verified asset UUID", text: $asset) }
            TextField(action == .upload ? "Target album UUID" : "Album UUID (optional)", text: $album)
            Text(action == .upload
                ? "Only this image is uploaded. If Immich has matching bytes, review the returned asset ID before updating."
                : "The asset ID must match the local image checksum. If you're unsure, verify the original in Immich first.")
                .foregroundStyle(.secondary)
            if let message { Text(message).textSelection(.enabled) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Spacer()
                Button(completed ? "Done" : "Close") { dismiss() }.keyboardShortcut(.cancelAction)
                    .disabled(busy)
                if !completed {
                    Button("Review Action…") { confirmed = true }
                        .disabled(busy || server.isEmpty || key.isEmpty || (action == .upload ? album.isEmpty : asset.isEmpty))
                }
            }
        }
        .padding(24).frame(width: 490)
        .interactiveDismissDisabled(busy)
        .confirmationDialog(
            action == .upload ? "Upload this original to Immich?" : "Update this Immich asset?",
            isPresented: $confirmed, titleVisibility: .visible
        ) {
            Button(action == .upload ? "Upload Image" : "Update Asset", action: run)
        } message: {
            Text(action == .upload ? "This sends \(photo.displayName) to album \(album)." : "Asset ID: \(asset)")
        }
    }

    private func run() {
        let albumText = album.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: server.trimmingCharacters(in: .whitespacesAndNewlines)),
              albumText.isEmpty || UUID(uuidString: albumText) != nil else {
            message = "Check the server URL and album UUID."
            return
        }
        let selectedAlbum = UUID(uuidString: albumText)
        let selectedAsset = UUID(uuidString: asset.trimmingCharacters(in: .whitespacesAndNewlines))
        let action = action
        do {
            let client = try ImmichClient(server: url, apiKey: key, aliases: ReviewLibrary().read().aliases)
            busy = true
            message = nil
            Task {
                defer { busy = false }
                do {
                    switch action {
                    case .update:
                        guard let selectedAsset else { throw WorkflowError.message("Enter the exact asset UUID.") }
                        try await client.update(photo, assetID: selectedAsset, addToAlbum: selectedAlbum)
                        message = "Updated asset \(selectedAsset)."
                    case .upload:
                        guard let selectedAlbum else { throw WorkflowError.message("Enter a target album UUID.") }
                        let new = try await client.upload(photo, album: selectedAlbum)
                        message = "Uploaded asset \(new) and added it to the target album."
                    }
                    completed = true
                    key = ""
                } catch { message = error.localizedDescription }
            }
        } catch { message = error.localizedDescription }
    }
}
#else
@main
struct VisionCullApp {
    static func main() {
        FileHandle.standardError.write(Data("The native VisionCull app requires macOS 15 or later.\n".utf8))
    }
}
#endif
