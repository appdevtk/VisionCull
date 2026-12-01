#if os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VisionCullCore

@MainActor
struct TopPicksPanel: View {
    @Environment(\.dismiss) private var dismiss
    let review: Review
    let candidates: [PhotoEntry]
    let aliases: [TagAlias]
    let mark: (Set<String>) -> Void
    let useInList: (PhotoSelection, Filters) -> Void

    @State private var filters: Filters
    @State private var selection: PhotoSelection?
    @State private var selectedID: String?
    @State private var showLargePreview = false
    @State private var rankPrefix = true
    @State private var busy = false
    @State private var status = ""
    @State private var issue = ""

    init(
        review: Review, candidates: [PhotoEntry], aliases: [TagAlias], filters: Filters,
        mark: @escaping (Set<String>) -> Void, useInList: @escaping (PhotoSelection, Filters) -> Void
    ) {
        self.review = review
        self.candidates = candidates
        self.aliases = aliases
        self.mark = mark
        self.useInList = useInList
        _filters = State(initialValue: filters)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Top Picks").font(.title2.bold())
            HStack(alignment: .top, spacing: 18) {
                settings
                Divider()
                results.frame(maxWidth: .infinity, maxHeight: .infinity)
            }.frame(maxHeight: .infinity)
            Divider()

            if !status.isEmpty { Text(status).foregroundStyle(.secondary) }
            if !issue.isEmpty { Text(issue).foregroundStyle(.red).textSelection(.enabled) }
            HStack {
                if busy { ProgressView().controlSize(.small) }
                if let selection, !selection.photos.isEmpty {
                    Menu("Export") {
                        Button("HTML Contact Sheet…") { export(selection, type: .html) }
                        Button("JSON Report…") { export(selection, type: .json) }
                        if selection.photos.allSatisfy({ $0.immichSource == nil }) {
                            Divider()
                            Toggle("Prefix with Rank", isOn: $rankPrefix)
                            Button("Copy Originals…") { copy(selection) }
                        }
                    }.disabled(busy)
                }
                Spacer()
                Button("Done") { dismiss() }.disabled(busy).keyboardShortcut(.cancelAction)
                Button("Mark Picks") {
                    guard let selection else { return }
                    mark(Set(selection.photos.map(\.id)))
                    dismiss()
                }.disabled(busy || selection?.photos.isEmpty != false)
                Button("Show in Photo List") {
                    guard let selection else { return }
                    useInList(selection, filters)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy || selection?.photos.isEmpty != false)
            }
        }
        .padding(20).frame(minWidth: 860, idealWidth: 1080, minHeight: 630, idealHeight: 750)
        .interactiveDismissDisabled(busy)
        .onAppear { if selection == nil && !busy { rank() } }
        .onChange(of: filters) { _, _ in
            selection = nil
            selectedID = nil
            status = ""
            issue = ""
        }
        .sheet(isPresented: $showLargePreview) {
            if let selection {
                LargePhotoPreview(photos: selection.photos, selection: $selectedID, ranks: selection.ranks)
            }
        }
    }

    private var settings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                field("Number of picks", text: $filters.count, prompt: "40", explanation: "Maximum size of the shortlist.")
                field("Minimum Vision score", text: $filters.score, prompt: "Any score", explanation: "Vision scores range from −1 to +1. Leave blank to accept any score.")
                field("Match tags", text: $filters.tags, prompt: "Beach, Sunset", explanation: "Include photos matching any of these comma-separated tags. Leave blank to include all tags.")
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("One photo per similar group", isOn: $filters.deduplicate)
                    Text("Keeps the highest-scoring photo from each group of similar shots.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if filters.deduplicate {
                    field("Similarity threshold", text: $filters.similarity, prompt: "0.92", explanation: "Use 0 to 1. Higher values group only closer matches.")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Skip utility images", isOn: $filters.excludeUtility)
                    Text("Skips photos Vision flags as utility, such as screenshots and documents.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button("Update Picks", action: rank)
            }
            .padding(.trailing, 8)
        }
        .frame(width: 250)
        .disabled(busy)
        .onSubmit { if !busy { rank() } }
    }

    private func field(_ title: LocalizedStringKey, text: Binding<String>, prompt: LocalizedStringKey, explanation: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout.weight(.semibold))
            TextField(title, text: text, prompt: Text(prompt))
                .textFieldStyle(.roundedBorder)
                .accessibilityHint(Text(explanation))
            Text(explanation).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var results: some View {
        if let selection, !selection.photos.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("\(selection.photos.count) picks from \(candidates.count) visible photos").foregroundStyle(.secondary)
                    Spacer()
                    Button("Enlarge…", systemImage: "arrow.up.left.and.arrow.down.right") { showLargePreview = true }
                        .disabled(busy)
                }.font(.callout)
                PhotoGallery(photos: selection.photos, selection: $selectedID, ranks: selection.ranks)
            }
        } else if busy {
            ProgressView("Ranking photos…")
        } else if selection != nil {
            ContentUnavailableView("No scored photos match", systemImage: "photo", description: Text("Adjust the filters or scan photos with Apple Vision."))
        } else {
            ContentUnavailableView("Update Picks", systemImage: "photo.stack", description: Text("Run the ranking to see photos with the current settings."))
        }
    }

    private func rank() {
        issue = ""
        status = ""
        selection = nil
        do {
            let options = try filters.options()
            let candidates = candidates
            let aliases = aliases
            busy = true
            Task {
                defer { busy = false }
                do {
                    let result = try await Task.detached(priority: .userInitiated) {
                        try PhotoSelection.rank(candidates, options: options, aliases: aliases)
                    }.value
                    selectedID = result.photos.first?.id
                    selection = result
                } catch { issue = error.localizedDescription }
            }
        } catch { issue = error.localizedDescription }
    }

    private func export(_ selection: PhotoSelection, type: UTType) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = type == .html ? "VisionCull Top Picks.html" : "VisionCull Top Picks.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let review = review
        performExport {
            if type == .html { try selection.writeContactSheet(to: url) }
            else { try selection.writeReport(for: review, to: url) }
            return "Exported \(url.lastPathComponent)."
        }
    }

    private func copy(_ selection: PhotoSelection) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let prefix = rankPrefix
        performExport {
            let files = try selection.copyOriginals(to: folder, rankPrefix: prefix)
            return "Copied \(files.count) originals."
        }
    }

    private func performExport(_ operation: @escaping @Sendable () throws -> String) {
        busy = true
        issue = ""
        status = ""
        Task {
            defer { busy = false }
            do { status = try await Task.detached(priority: .userInitiated, operation: operation).value }
            catch { issue = error.localizedDescription }
        }
    }

    struct Filters: Equatable {
        var count = "40"
        var score = ""
        var tags = ""
        var deduplicate: Bool
        var similarity = "0.92"
        var excludeUtility = false

        func options() throws -> PhotoSelectionOptions {
            guard let count = Int(count.trimmingCharacters(in: .whitespaces)), count > 0 else {
                throw WorkflowError.message("Enter a positive number of picks.")
            }
            var options = PhotoSelectionOptions()
            options.limit = count
            options.tags = tagList(tags)
            options.excludeUtility = excludeUtility
            let minimum = score.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
            if !minimum.isEmpty {
                guard let value = Float(minimum) else { throw WorkflowError.message("Enter a minimum score between −1 and +1.") }
                options.minimumScore = value
            }
            if deduplicate {
                guard let value = Double(similarity.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")) else {
                    throw WorkflowError.message("Enter a similarity between 0 and 1.")
                }
                options.duplicateSimilarity = value
            }
            return options
        }
    }
}

@MainActor
struct CaptionPanel: View {
    @Environment(\.dismiss) private var dismiss
    let photos: [PhotoEntry]
    let apply: (CaptionBatch) -> Void

    @State private var apiKey = ""
    @State private var model = ClaudeCaptioner.defaultModel
    @State private var confirm = false
    @State private var operation: Task<CaptionBatch, Error>?
    @State private var issue = ""
    @State private var result: CaptionBatch?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Describe Marked Photos with Claude").font(.title2.bold())
            Text("This sends resized previews of \(photos.count) marked photos to Anthropic. API charges may apply.")
            Grid(alignment: .leading) {
                GridRow {
                    Text("API Key")
                    SecureField("Anthropic API key", text: $apiKey)
                }
                GridRow {
                    Text("Model")
                    TextField("Claude model ID", text: $model)
                }
            }.disabled(operation != nil || result != nil)
            if !issue.isEmpty { Text(issue).foregroundStyle(.red).textSelection(.enabled) }
            if let result {
                Text("Received \(result.captions.count) of \(photos.count) descriptions.")
                if !result.issues.isEmpty {
                    ScrollView {
                        VStack(alignment: .leading) {
                            ForEach(result.issues.indices, id: \.self) { index in
                                let issue = result.issues[index]
                                Text("\(issue.path): \(issue.message)")
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 160).font(.callout)
                }
            }
            HStack {
                if let operation {
                    ProgressView().controlSize(.small)
                    Button("Cancel Requests") { operation.cancel() }
                }
                Spacer()
                Button("Done") { dismiss() }.disabled(operation != nil)
                if let result {
                    Button("Use Descriptions") { apply(result); dismiss() }
                        .disabled(result.captions.isEmpty).keyboardShortcut(.defaultAction)
                } else {
                    Button("Generate…") { confirm = true }
                        .disabled(apiKey.isEmpty || model.isEmpty || operation != nil).keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(24).frame(width: 550)
        .interactiveDismissDisabled(operation != nil)
        .confirmationDialog("Send \(photos.count) previews to Anthropic?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Send Previews", action: generate)
        }
    }

    private func generate() {
        issue = ""
        do {
            let captioner = try ClaudeCaptioner(apiKey: apiKey, model: model)
            let photos = photos
            let task = Task.detached(priority: .userInitiated) { try await captioner.describe(photos) }
            operation = task
            Task {
                defer { operation = nil }
                do { result = try await task.value }
                catch is CancellationError { issue = "Generation cancelled." }
                catch { issue = error.localizedDescription }
            }
        } catch { issue = error.localizedDescription }
    }
}
#endif
