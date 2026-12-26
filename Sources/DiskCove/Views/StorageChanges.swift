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
    @State private var confirm = false
    @State private var forgetting = false
    @State private var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let review {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(review.savedName.map { "Baseline · \($0)" } ?? (review.hasBaseline ? "Invalid baseline" : "No saved baseline"))
                            .font(.headline).lineLimit(1).truncationMode(.middle)
                        if let saved = review.savedDate {
                            Text(saved.formatted(date: .abbreviated, time: .standard)).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    if review.hasBaseline {
                        Button("Forget…") { forgetting = true; confirm = true }
                    }
                    Button(review.hasBaseline ? "Replace Baseline…" : "Save Baseline") {
                        if review.hasBaseline { forgetting = false; confirm = true }
                        else { update(review, forget: false) }
                    }.buttonStyle(.borderedProminent).disabled(!review.canSave)
                }
                if let message = review.message {
                    ContentUnavailableView("Compare folder sizes", systemImage: "chart.bar.xaxis",
                                           description: Text(message))
                } else {
                    HStack {
                        Text("Net change  \(delta(review.netChange))").font(.title2.bold())
                        Spacer()
                        Text("Scan · \(inventory.date.formatted(date: .abbreviated, time: .standard))").foregroundStyle(.secondary)
                    }
                    if review.changes.isEmpty {
                        ContentUnavailableView("No size changes", systemImage: "equal.circle",
                            description: Text("Rescan this folder later to compare against the saved baseline."))
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(review.changes) { change in
                                    row(change)
                                    Divider()
                                }
                            }.padding(.horizontal, 16)
                        }.panel()
                    }
                }
                Text(comparison.wholeVolume
                    ? "Each identified drive gets a local baseline with its name, scan time, top-level names and measured sizes. Only matching scan coverage can be compared."
                    : "One folder baseline is saved locally with its name, scan time, top-level names and allocated sizes. A decrease can mean items moved or stopped qualifying.")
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
            do { review = try await comparison.review() }
            catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
        .alert(forgetting ? "Forget the saved baseline?" : "Replace the saved baseline?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button(forgetting ? "Forget Baseline" : "Replace Baseline", role: .destructive) {
                if let review { update(review, forget: forgetting) }
            }
        } message: {
            Text("This removes the previous size record. Your scanned files stay in place.")
        }
    }

    private func update(_ previous: StorageComparison.Review, forget: Bool) {
        review = nil
        Task {
            do {
                if forget { try await comparison.forget(previous) }
                else { try await comparison.save(previous) }
                revision += 1
            } catch { self.error = error.localizedDescription }
        }
    }

    private func delta(_ size: Int64) -> String {
        (size > 0 ? "+" : size < 0 ? "−" : "") + bytes(abs(size))
    }

    private func row(_ change: StorageComparison.Change) -> some View {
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
                    }.buttonStyle(.link).help("Explore this folder")
                } else { Text(change.id) }
                let after = change.current.map { bytes($0.allocated) } ?? "No longer in scan"
                Text("\(bytes(change.before)) → \(after)").font(.callout).foregroundStyle(.secondary)
            }.lineLimit(1).truncationMode(.middle)
            Spacer()
            Text(delta(change.delta)).fontWeight(.semibold).monospacedDigit()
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
                    Button("Review Files", action: review)
                        .help("Rescan this folder and review its largest files")
                }
            }
            .task(id: url) { allowed = await inventory.canReviewFolder(url) }
    }
}
