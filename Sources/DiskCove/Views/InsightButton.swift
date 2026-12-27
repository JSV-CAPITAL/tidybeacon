import SwiftUI
import CoveCore

struct InsightButton: View {
    let url: URL
    let explain: () -> ItemInsight
    @State private var open = false
    @State private var creator: String?

    var body: some View {
        Button { creator = nil; open = true } label: {
            Image(systemName: "lightbulb").frame(width: 20, height: 22)
        }
        .buttonStyle(.borderless)
        .help("Explain This Item")
        .accessibilityLabel("Explain This Item · \(url.lastPathComponent)")
        .popover(isPresented: $open) { details(explain()) }
    }

    private func details(_ insight: ItemInsight) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Smart Insights", systemImage: "lightbulb").font(.headline)
                Spacer()
                Text(insight.advice.rawValue).fontWeight(.medium).foregroundStyle(Color.ocean)
            }
            Text(verbatim: shortPath(url)).font(.callout).textSelection(.enabled)
                .lineLimit(3).truncationMode(.middle).help(url.path)
            Divider()
            Text(verbatim: insight.source).fontWeight(.medium).lineLimit(2).truncationMode(.middle)
            if let id = insight.bundleHint, let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                Text("This folder name matches \(app.lastPathComponent)’s bundle ID. The creator is unverified.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let creator {
                Text("Creator app in Spotlight · \(creator) (unverified)").font(.callout).foregroundStyle(.secondary)
            }
            Text(verbatim: insight.detail)
            Text("Rule confidence · \(insight.confidence.rawValue)")
                .font(.callout.weight(.medium))
            Text("Confidence describes the match to a cleanup rule. Check whether you still need the item.")
                .font(.callout).foregroundStyle(.secondary)
            Label(insight.recovery.rawValue, systemImage: insight.recovery == .protected ? "lock" : "trash")
                .font(.callout).foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true).padding(18).frame(width: 370)
        .task {
            let name = await insight.creatorLabel()
            if !Task.isCancelled { creator = name }
        }
    }
}
