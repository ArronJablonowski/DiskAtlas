import SwiftUI

enum AppAppearance: String, CaseIterable, Identifiable {
    case system = "System"
    case light = "Light"
    case dark = "Dark"
    case arctic = "Arctic"
    case midnight = "Midnight Indigo"
    case ember = "Ember"

    var id: Self { self }
    var title: String { self == .system ? "Disk Atlas (Default)" : rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light, .arctic: .light
        case .dark, .midnight, .ember: .dark
        }
    }

    func palette(for scheme: ColorScheme) -> AtlasStyle {
        switch self {
        case .system, .light: .original(scheme)
        case .dark: .graphite
        case .arctic: .arctic
        case .midnight: .midnight
        case .ember: .ember
        }
    }
}

struct AtlasStyle {
    let background: Color
    let sidebar: Color
    let panel: Color
    let accent: Color
    let action: Color
    let sidebarSelection: Color
    let cardGradient: [Color]
    let cardAccent: Color
    let chartColors: [Color]
    var chartLabelsUseBackdrop = true

    static let border = Color.primary.opacity(0.09)

    static func original(_ scheme: ColorScheme) -> Self {
        let darkMode = scheme == .dark
        let green = Color(red: 0.06, green: 0.49, blue: 0.38)
        let mint = Color(red: 0.53, green: 0.91, blue: 0.75)
        return Self(
            background: darkMode ? Color(red: 0.08, green: 0.10, blue: 0.10)
                                 : Color(red: 0.96, green: 0.97, blue: 0.96),
            sidebar: darkMode ? Color(red: 0.11, green: 0.13, blue: 0.13)
                              : Color(red: 0.92, green: 0.94, blue: 0.92),
            panel: Color(nsColor: .controlBackgroundColor),
            accent: darkMode ? mint : green,
            action: green,
            sidebarSelection: green.opacity(darkMode ? 0.27 : 0.12),
            cardGradient: [Color(red: 0.06, green: 0.19, blue: 0.17),
                           Color(red: 0.09, green: 0.31, blue: 0.26)],
            cardAccent: mint,
            chartColors: [
                Color(red: 0.10, green: 0.57, blue: 0.43),
                Color(red: 0.20, green: 0.46, blue: 0.74),
                Color(red: 0.79, green: 0.45, blue: 0.17),
                Color(red: 0.52, green: 0.38, blue: 0.73),
                Color(red: 0.15, green: 0.57, blue: 0.64),
                Color(red: 0.73, green: 0.33, blue: 0.47),
                Color(red: 0.45, green: 0.54, blue: 0.24),
                Color(red: 0.53, green: 0.39, blue: 0.29)
            ],
            chartLabelsUseBackdrop: false
        )
    }

    static let arctic = Self(
        background: Color(rgb: 0xF3F7FD), sidebar: Color(rgb: 0xE6EFFB), panel: .white,
        accent: Color(rgb: 0x184EAE), action: Color(rgb: 0x1D58C5),
        sidebarSelection: Color(rgb: 0xCFDFF8),
        cardGradient: [Color(rgb: 0x102851), Color(rgb: 0x194B8D)],
        cardAccent: Color(rgb: 0xA8DCFF),
        chartColors: chartColors([0x2159B7, 0x1981DC, 0x008999, 0x655DC4, 0x009DB8, 0x526993, 0x3F7D79, 0x758CC4])
    )

    static let graphite = Self(
        background: Color(rgb: 0x121418), sidebar: Color(rgb: 0x1C2027), panel: Color(rgb: 0x20242B),
        accent: Color(rgb: 0x9AD0FC), action: Color(rgb: 0x315C85),
        sidebarSelection: Color(rgb: 0x2D4053),
        cardGradient: [Color(rgb: 0x212A35), Color(rgb: 0x354C63)],
        cardAccent: Color(rgb: 0xB8DCFA),
        chartColors: chartColors([0x538FCE, 0x98AEC7, 0x57AAB8, 0xC19364, 0xA87899, 0x7385B0, 0x749491, 0xBB7C79])
    )

    static let midnight = Self(
        background: Color(rgb: 0x101426), sidebar: Color(rgb: 0x171C33), panel: Color(rgb: 0x14192B),
        accent: Color(rgb: 0xC5ADFF), action: Color(rgb: 0x6B47B6),
        sidebarSelection: Color(rgb: 0x373262),
        cardGradient: [Color(rgb: 0x1B2040), Color(rgb: 0x3E2C66)],
        cardAccent: Color(rgb: 0xD6C4FF),
        chartColors: chartColors([0x9258E5, 0x578AF1, 0x28B5CE, 0xD962BA, 0xE87E71, 0x3CB4A3, 0x7988DD, 0xBC70DD])
    )

    static let ember = Self(
        background: Color(rgb: 0x191515), sidebar: Color(rgb: 0x241C1B), panel: Color(rgb: 0x201818),
        accent: Color(rgb: 0xFFBC8F), action: Color(rgb: 0xA34827),
        sidebarSelection: Color(rgb: 0x4D2E24),
        cardGradient: [Color(rgb: 0x321D18), Color(rgb: 0x653721)],
        cardAccent: Color(rgb: 0xFFC08C),
        chartColors: chartColors([0xD66B36, 0xDDA142, 0xBF737B, 0x889C68, 0x6A9A94, 0xC9A688, 0xB77F53, 0xA0809D])
    )

    private static func chartColors(_ values: [UInt32]) -> [Color] {
        values.map { Color(rgb: $0) }
    }
}

private extension Color {
    init(rgb: UInt32) {
        self.init(red: Double((rgb >> 16) & 255) / 255,
                  green: Double((rgb >> 8) & 255) / 255,
                  blue: Double(rgb & 255) / 255)
    }
}

private struct AtlasStyleKey: EnvironmentKey {
    static let defaultValue = AtlasStyle.original(.light)
}

extension EnvironmentValues {
    var atlasStyle: AtlasStyle {
        get { self[AtlasStyleKey.self] }
        set { self[AtlasStyleKey.self] = newValue }
    }
}

/// Apply the override to the window so selecting the default restores native inheritance immediately.
struct WindowAppearance: NSViewRepresentable {
    let scheme: ColorScheme?

    func makeNSView(context: Context) -> AppearanceView {
        AppearanceView()
    }

    func updateNSView(_ view: AppearanceView, context: Context) {
        view.scheme = scheme
        view.applyAppearance()
    }

    final class AppearanceView: NSView {
        var scheme: ColorScheme?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            applyAppearance()
        }

        func applyAppearance() {
            guard let window else { return }
            let appearance = scheme.flatMap { NSAppearance(named: $0 == .dark ? .darkAqua : .aqua) }
            if window.appearance?.name != appearance?.name {
                window.appearance = appearance
            }
        }
    }
}
