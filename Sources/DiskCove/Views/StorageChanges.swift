import SwiftUI
import QuickLook
import CoveCore

struct StorageChanges: View {
    let workspace: Workspace
    let inventory: SpaceInventory
    let enter: (URL, Bool) -> Void
    private var comparison: StorageComparison { StorageComparison(inventory: inventory) }
    @State private var preview: URL?
    @State private var review: StorageComparison.Review?
    @State private var error: String?
    @State private var selectedDate: Date?
    @State private var nested: String?
    @State private var saving = false
    @State private var includeFolders = false
    @State private var forgetting = false
    @State private var revision = 0
    @State private var showingLeads = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let event = inventory.incident {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(bytes(event.loss)) drop · \(event.start.date.formatted(date: .abbreviated, time: .standard)) – \(event.low.date.formatted(date: .abbreviated, time: .standard))")
                            .fontWeight(.semibold)
                        Text("File dates are clues. Current sizes do not measure growth.").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Recent changes (\(inventory.recentCount.formatted()))") { showingLeads = true }
                        .sheet(isPresented: $showingLeads) { recentFiles(event) }
                }.font(.callout)
            }
            if let review {
                history(review)
                if let note = review.incidentNote {
                    Text(note).font(.callout).foregroundStyle(.secondary)
                }
                if let message = review.message {
                    ContentUnavailableView("Compare folder sizes", systemImage: "chart.bar.xaxis",
                                           description: Text(message))
                } else {
                    changes(review)
                }
                Text("Only matching locations and coverage can be compared. Moves and changes in eligibility can affect sizes.")
                    .foregroundStyle(.secondary).font(.callout).fixedSize(horizontal: false, vertical: true)
            } else if let error {
                ContentUnavailableView {
                    Label("Baseline unavailable", systemImage: "exclamationmark.triangle")
                } description: { Text(error) } actions: { Button("Try Again") { revision += 1 } }
            } else {
                ProgressView("Checking folder sizes…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .quickLookPreview($preview)
        .task(id: revision) {
            error = nil
            do {
                let result = try await comparison.review(comparingTo: selectedDate)
                try Task.checkCancellation()
                if !result.hasNested { nested = nil }
                review = result
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .sheet(isPresented: $saving) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Save a size baseline?").font(.title2.bold())
                Text("Saves the location name, scan date, top-level names and sizes on this Mac. No file contents are copied.")
                Toggle("Include nested folder names and sizes", isOn: $includeFolders)
                Text("Records up to 4,096 of the largest folders through eight levels, including hidden folders. Names can reveal private information.")
                    .font(.callout).foregroundStyle(.secondary)
                Text(comparison.wholeVolume
                    ? "Keeps the latest eight scans you save for this drive."
                    : "Keeps up to eight scans per folder and 32 across folders. Older records expire.")
                HStack {
                    Spacer()
                    Button("Cancel") { saving = false }.keyboardShortcut(.cancelAction)
                    Button("Save Baseline") {
                        saving = false
                        if let review { update(review, forget: false) }
                    }.keyboardShortcut(.defaultAction)
                }
            }.fixedSize(horizontal: false, vertical: true).padding(24).frame(width: 455)
        }
        .alert("Forget size history?", isPresented: $forgetting) {
            Button("Cancel", role: .cancel) {}
            if let review {
                if review.dates.count > 1 && review.savedDate != nil {
                    Button("Forget Selected Date", role: .destructive) { update(review, forget: true, onlySelected: true) }
                }
                Button(review.damaged ? "Forget Unreadable History" : "Forget This Location", role: .destructive) {
                    update(review, forget: true)
                }
            }
        } message: {
            Text(review?.damaged == true && !comparison.wholeVolume
                ? "The history file cannot be read. This clears size baselines for all folders. Drive baselines and your scanned files stay in place."
                : "This removes saved size records. Your scanned files stay in place.")
        }
    }

    private func recentFiles(_ event: StorageTimeline.Event) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Files changed during the drop").font(.title2.bold())
                Spacer()
                Button("Done") { showingLeads = false }.keyboardShortcut(.defaultAction)
            }
            Text("\(event.start.date.formatted(date: .abbreviated, time: .standard)) – \(event.low.date.formatted(date: .abbreviated, time: .standard))")
            Text("Showing \(inventory.recent.count) of \(inventory.recentCount.formatted()) matches by current disk usage. A date can reflect a copy or edit. Files removed or changed again may be missing. No sizes here count toward explaining the drop.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if inventory.recent.isEmpty {
                ContentUnavailableView("No matching files", systemImage: "calendar",
                                       description: Text("Check scan coverage or investigate a different folder."))
            } else {
                List(inventory.recent) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(shortPath(item.id)).lineLimit(1).truncationMode(.middle).help(item.id.path)
                            Text("\(item.created ? "Created" : "Modified") \(item.date.formatted(date: .abbreviated, time: .standard))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(bytes(item.allocated)).monospacedDigit()
                        RevealButton(url: item.id)
                    }.padding(.vertical, 4)
                }
            }
        }.padding(22).frame(width: 640, height: 460)
    }

    private func history(_ review: StorageComparison.Review) -> some View {
        HStack(spacing: 10) {
            if let date = review.savedDate {
                Picker("Compare with", selection: Binding(get: { date }, set: {
                    selectedDate = $0
                    self.review = nil
                    revision += 1
                })) {
                    ForEach(review.dates, id: \.self) { day in
                        Text(day.formatted(date: .abbreviated, time: .standard)).tag(day)
                    }
                }.fixedSize().disabled(review.dates.count == 1)
            } else {
                Text(review.damaged ? "Unreadable history" : review.hasBaseline ? "No matching baseline" : "No saved baseline")
                    .font(.headline)
            }
            Spacer()
            if review.hasBaseline { Button("Forget…") { forgetting = true }.tint(.ocean) }
            Button(inventory.incident == nil ? "Save Baseline…" : "Save Baseline for Next Time…") {
                includeFolders = false
                saving = true
            }.buttonStyle(.borderedProminent)
                .disabled(!review.canSave || review.dates.contains(inventory.date))
        }
    }

    @ViewBuilder private func changes(_ review: StorageComparison.Review) -> some View {
        HStack {
            Text("Net change  \(delta(review.netChange))").font(.title3.bold())
            Spacer()
            if review.hasNested {
                Picker("Breakdown", selection: Binding(get: { nested != nil }, set: { nested = $0 ? "" : nil })) {
                    Text("Top level").tag(false)
                    Text("Nested folders").tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            }
        }
        if let nested {
            if !nested.isEmpty {
                Button { self.nested = "" } label: {
                    Label("All nested changes · \(nested)", systemImage: "chevron.left")
                        .lineLimit(1).truncationMode(.middle)
                }.buttonStyle(.link).tint(.ocean)
            }
            Text(review.nestedLimited
                ? "Largest folders through eight levels. Missing entries in a capped list are unknown. Nested sizes overlap and count only once in the net change."
                : "Folders through eight levels. Parent sizes include their children. Net change counts each file once.")
                .font(.callout).foregroundStyle(.secondary)
        } else if !review.hasNested {
            Text("Top-level baseline. Include nested folder names when saving a new scan to compare deeper changes.")
                .font(.callout).foregroundStyle(.secondary)
        }
        let rows = nested.map { prefix in
            prefix.isEmpty ? review.nestedChanges : review.nestedChanges.filter { $0.id.hasPrefix(prefix + "/") }
        } ?? review.changes
        if rows.isEmpty {
            ContentUnavailableView("No size changes here", systemImage: "equal.circle",
                description: Text(nested == nil && !review.nestedChanges.isEmpty
                    ? "Some nested folders changed. Choose Nested folders to see them."
                    : "Rescan this location later to compare against the saved baseline."))
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { change in
                        row(change, canDrill: review.changedParents.contains(change.id))
                        Divider()
                    }
                }.padding(.horizontal, 16)
            }.panel().id(nested)
        }
    }

    private func update(_ previous: StorageComparison.Review, forget: Bool, onlySelected: Bool = false) {
        review = nil
        selectedDate = nil
        Task {
            do {
                if forget { try await comparison.forget(previous, onlySelected: onlySelected) }
                else { try await comparison.save(previous, includingNested: includeFolders) }
                revision += 1
            } catch { self.error = error.localizedDescription }
        }
    }

    private func delta(_ size: Int64) -> String {
        (size > 0 ? "+" : size < 0 ? "−" : "") + bytes(abs(size))
    }

    private func row(_ change: StorageComparison.Change, canDrill: Bool) -> some View {
        HStack(spacing: 12) {
            if let item = change.current, !item.folder {
                ExplorerPick(workspace: workspace, inventory: inventory, entry: item)
            }
            Image(systemName: change.delta > 0 ? "arrow.up.right" : "arrow.down.right")
                .foregroundStyle(change.delta > 0 ? Color.ocean : .teal).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                if let item = change.current, item.folder {
                    Button { enter(item.id, false) } label: {
                        Label(change.id, systemImage: "folder")
                    }.buttonStyle(.link).tint(.ocean).help("Explore this folder")
                } else { Text(change.id) }
                let after = change.current.map { bytes($0.allocated) } ?? "No longer in scan"
                Text("\(bytes(change.before)) → \(after)").font(.callout).foregroundStyle(.secondary)
            }.lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(delta(change.delta)).fontWeight(.semibold).monospacedDigit()
            if canDrill {
                Button { nested = change.id } label: { Image(systemName: "list.bullet.indent") }
                    .accessibilityLabel("Changes inside \(change.id)").help("Show nested changes")
            }
            if let item = change.current {
                if item.folder {
                    FolderReview(inventory: inventory, url: item.id) { enter(item.id, true) }
                } else if item.canPreview {
                    Button {
                        preview = item.previewURL()
                        if preview == nil { workspace.error = "This file changed or is unavailable. Rescan before previewing." }
                    } label: { Image(systemName: "eye") }
                        .buttonStyle(.borderless).accessibilityLabel("Preview \(change.id)")
                }
                RevealButton(url: item.id)
            }
        }.frame(height: 56)
    }
}

private struct FolderReview: View {
    let inventory: SpaceInventory
    let url: URL
    let review: () -> Void
    @State private var allowed = false

    var body: some View {
        Color.clear.frame(width: allowed ? 106 : 0, height: 30)
            .overlay {
                if allowed {
                    Button("Review Files", action: review).tint(.ocean)
                        .help("Rescan this folder and review eligible documents and media")
                }
            }
            .task(id: url) { allowed = await inventory.canReviewFolder(url) }
    }
}
