import SwiftUI

enum BeaconAppearance: String, CaseIterable {
    case night = "Night", day = "Day", system = "System"

    var scheme: ColorScheme? {
        switch self {
        case .night: .dark
        case .day: .light
        case .system: nil
        }
    }
}

extension Color {
    static let ocean = adaptive(0x74E8C8, 0x006D5E)
    static let action = adaptive(0x007966, 0x007363)
    static let tide = adaptive(0x82BDD9, 0x27658A)
    static let canvas = adaptive(0x0D1B29, 0xF1F6F7)
    static let navigation = adaptive(0x0A1622, 0xE8F0F2)
    static let surface = adaptive(0x142636, 0xFFFFFF)
    static let edge = adaptive(0x2A3E4D, 0xD8E3E7)
    static let lantern = Color(red: 0.48, green: 0.94, blue: 0.82)
    static let ink = Color(red: 0.035, green: 0.103, blue: 0.15)

    private static func adaptive(_ night: Int, _ day: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let value = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? night : day
            return NSColor(srgbRed: CGFloat(value >> 16) / 255, green: CGFloat((value >> 8) & 255) / 255,
                           blue: CGFloat(value & 255) / 255, alpha: 1)
        })
    }
}

struct BeaconButton: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @Environment(\.colorScheme) private var scheme
    var onNavy = false

    func makeBody(configuration: Configuration) -> some View {
        let light = scheme == .light && !onNavy
        configuration.label.font(.system(size: 14, weight: .semibold))
            .padding(.horizontal, 19).frame(height: 38)
            .foregroundStyle(light ? .white : Color.ink)
            .background(light ? Color.action : .lantern, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle()).opacity(!enabled ? 0.5 : configuration.isPressed ? 0.76 : 1)
    }
}

struct BeaconSettings: View {
    @AppStorage("beaconAppearance") private var appearance = BeaconAppearance.night
    @AppStorage("showMenuMonitor") private var showMonitor = true

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Theme", selection: $appearance) {
                    ForEach(BeaconAppearance.allCases, id: \.self) { Text($0.rawValue) }
                }.pickerStyle(.segmented)
                Toggle("Show CPU load in the menu bar", isOn: $showMonitor)
            }
            Section("How TidyBeacon works") {
                Text("Set up scans and reminders in Smart Care → Assistant. Manage storage, alerts and notifications in Performance → System Monitor.")
                Text("Your settings and activity carry over from DiskCove.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 310)
        .preferredColorScheme(appearance.scheme)
        .tint(.action)
    }
}
