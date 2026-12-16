import SwiftUI

enum WorkspaceTheme: String, CaseIterable {
    case system, light, dark, christmas, gta6

    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        case .christmas: "Christmas"
        case .gta6: "GTA 6 Vibes"
        }
    }

    var symbol: String {
        switch self {
        case .system: "circle.lefthalf.filled"
        case .light: "sun.max.fill"
        case .dark: "moon.stars.fill"
        case .christmas: "snowflake"
        case .gta6: "sunset.fill"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark, .christmas, .gta6: .dark
        }
    }

    struct Palette {
        let accent: Color
        let base: Color
        let shades: [Color]

        var banner: LinearGradient {
            LinearGradient(colors: shades, startPoint: .leading, endPoint: .trailing)
        }
    }

    var palette: Palette? {
        switch self {
        case .system, .light, .dark:
            nil
        case .christmas:
            Palette(
                accent: Color(red: 1, green: 0.8, blue: 0.4),
                base: Color(red: 0.04, green: 0.12, blue: 0.1),
                shades: [
                    Color(red: 0.03, green: 0.29, blue: 0.21),
                    Color(red: 0.06, green: 0.18, blue: 0.15),
                    Color(red: 0.42, green: 0.08, blue: 0.16),
                ])
        case .gta6:
            Palette(
                accent: Color(red: 0.35, green: 0.94, blue: 0.91),
                base: Color(red: 0.1, green: 0.06, blue: 0.18),
                shades: [
                    Color(red: 0.21, green: 0.12, blue: 0.46),
                    Color(red: 0.4, green: 0.08, blue: 0.38),
                    Color(red: 0.54, green: 0.2, blue: 0.22),
                ])
        }
    }
}

private struct WorkspaceThemeKey: EnvironmentKey {
    static let defaultValue = WorkspaceTheme.system
}

extension EnvironmentValues {
    var workspaceTheme: WorkspaceTheme {
        get { self[WorkspaceThemeKey.self] }
        set { self[WorkspaceThemeKey.self] = newValue }
    }
}

struct WorkspaceCanvas: View {
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        if let palette = theme.palette {
            palette.base.overlay {
                LinearGradient(colors: palette.shades, startPoint: .topLeading, endPoint: .bottomTrailing)
                    .opacity(0.3)
            }
        } else {
            Rectangle().fill(.background)
        }
    }
}

struct ThemePicker: View {
    @Binding var selection: WorkspaceTheme

    var body: some View {
        Picker("Theme", selection: $selection) {
            ForEach(WorkspaceTheme.allCases, id: \.self) { theme in
                Label(theme.title, systemImage: theme.symbol).tag(theme)
            }
        }
        .pickerStyle(.inline)
        .labelsHidden()
    }
}
