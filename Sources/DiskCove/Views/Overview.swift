import SwiftUI

struct Overview: View {
    let workspace: Workspace
    let metrics: Metrics
    @State private var hovering: Page?
    var body: some View {
        GeometryReader { frame in
            let compact = frame.size.height < 580
            VStack(alignment: .leading, spacing: 0) {
                banner
                    .frame(height: min(290, frame.size.height * 0.385))
                Spacer(minLength: 12)
                Text("Storage tools").font(.title2.bold()).padding(.bottom, 12)
                HStack(spacing: 14) {
                    ForEach(Page.tools) { page in
                        Button { workspace.page = page } label: {
                            VStack(alignment: .leading, spacing: 0) {
                                HStack {
                                    TileIcon(page: page)
                                    Spacer()
                                    Image(systemName: "chevron.right").font(.callout.bold()).foregroundStyle(.secondary)
                                }.padding(.bottom, compact ? 9 : 13)
                                Text(page.rawValue).font(.system(size: 16, weight: .semibold)).padding(.bottom, 5)
                                Text(page.summary).font(.system(size: 13)).lineSpacing(2)
                                    .foregroundStyle(.secondary).lineLimit(2, reservesSpace: true)
                            }
                            .padding(compact ? 14 : 18).frame(maxWidth: .infinity, alignment: .leading)
                            .panel()
                            .overlay(RoundedRectangle(cornerRadius: 16).stroke(page.color.opacity(hovering == page ? 0.7 : 0)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering = $0 ? page : nil }
                    }
                }
                Spacer(minLength: 14)
                HStack {
                    Text("System monitor").font(.title2.bold())
                    Button {
                        workspace.monitorTab = .health
                        workspace.page = .monitor
                    } label: { HealthBadge(health: metrics.health) }
                        .buttonStyle(.plain).help("Open health monitoring and notification settings")
                    Spacer()
                    Button { workspace.monitorTab = .system; workspace.page = .monitor } label: {
                        HStack(spacing: 4) {
                            Text("View details")
                            Image(systemName: "chevron.right").font(.caption.bold())
                        }.foregroundStyle(Color.ocean)
                    }.buttonStyle(.plain)
                }.padding(.bottom, 12)
                Snapshot(metrics: metrics).frame(height: compact ? 82 : 98).panel()
            }
        }
    }

    private var banner: some View {
        ZStack(alignment: .leading) {
            Color(red: 0.78, green: 0.92, blue: 1)
            if let image = Bundle.main.image(forResource: "Cove") {
                Image(nsImage: image).resizable().accessibilityHidden(true)
            }
            LinearGradient(colors: [Color(red: 0.88, green: 0.96, blue: 1).opacity(0.65), .clear],
                           startPoint: .leading, endPoint: .center)
            VStack(alignment: .leading, spacing: 0) {
                Label("Mac storage", systemImage: "internaldrive.fill")
                    .font(.system(size: 14, weight: .semibold))
                if let disk = metrics.disk {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(bytes(disk.available)).font(.system(size: 40, weight: .bold, design: .rounded))
                        Text("free").font(.title2.weight(.medium))
                    }.padding(.top, 4)
                    GeometryReader { proxy in
                        Capsule().fill(.white.opacity(0.78))
                            .overlay(alignment: .leading) {
                                Capsule().fill(Color.ocean)
                                    .frame(width: proxy.size.width * (1 - Double(disk.available) / Double(disk.total)))
                            }
                    }.frame(width: 245, height: 8).padding(.vertical, 10)
                    Text("\(bytes(disk.total - disk.available)) used of \(bytes(disk.total))")
                        .font(.system(size: 13, weight: .medium))
                } else {
                    Text("Storage unavailable").font(.title.bold()).padding(.top, 10)
                }
                Spacer(minLength: 10)
                Button {
                    if let busy = workspace.busy { workspace.page = busy }
                    else if workspace.smart != nil { workspace.showingSummary = true }
                    else { workspace.startSmartScan() }
                } label: {
                    Label(workspace.scanning ? "View scan" : workspace.smart == nil ? "Run Smart Scan" : "Review Smart Scan",
                          systemImage: "sparkles")
                        .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 20).frame(height: 39).background(Color.ocean, in: Capsule())
                }.buttonStyle(.plain)
                    .help("Review old caches, logs, installers, Downloads, exact duplicates in Downloads and Xcode output.")
            }
            .foregroundStyle(Color.ink)
            .padding(.vertical, 21).padding(.leading, 26)
        }
        .clipShape(RoundedRectangle(cornerRadius: 20))
    }
}
