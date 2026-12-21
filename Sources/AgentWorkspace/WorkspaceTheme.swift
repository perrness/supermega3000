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

    // Resolve System at the point of use, so a window can change appearance in place.
    func palette(for appearance: ColorScheme) -> Palette {
        switch self {
        case .system: return appearance == .dark ? .midnight : .daylight
        case .light: return .daylight
        case .dark: return .midnight
        case .christmas: return .winter
        case .gta6: return .sunset
        }
    }

    struct TerminalColors: Equatable {
        let background: UInt32
        let foreground: UInt32
        let cursor: UInt32
        let selection: UInt32
        let ansi: [UInt32]
    }

    struct Palette: Equatable {
        let base: Color
        let accent: Color
        let working: Color
        let glow: Color
        let edge: Color
        let header: [Color]
        let terminal: TerminalColors

        var canvas: Color { Color(rgb: terminal.background) }

        var attention: Color { self == .daylight ? Color(rgb: 0x993f00) : Color(rgb: 0xffb35c) }
        var done: Color { self == .daylight ? Color(rgb: 0x006354) : Color(rgb: 0x64dfad) }

        var banner: LinearGradient {
            LinearGradient(colors: header, startPoint: .leading, endPoint: .trailing)
        }

        var spectrum: LinearGradient {
            LinearGradient(colors: [working, glow, edge], startPoint: .leading, endPoint: .trailing)
        }

        static let daylight = Palette(
            base: Color(rgb: 0xf2f5fc), accent: Color(rgb: 0x3854c6),
            working: Color(rgb: 0x225aca), glow: Color(rgb: 0x8346db), edge: Color(rgb: 0x008097),
            header: [0xe1eaff, 0xf4f6ff, 0xe5e5ff].map(Color.init(rgb:)),
            terminal: TerminalColors(
                background: 0xfcfdff, foreground: 0x202b43, cursor: 0x3854c6,
                selection: 0xc6daff,
                ansi: [
                    0x20273b, 0xb42146, 0x067353, 0x965300, 0x2e55c8, 0x8e32ad, 0x006e81, 0xe5eafa,
                    0x626d85, 0xce2041, 0x008154, 0xaa5600, 0x144cde, 0xad269c, 0x007a91, 0xffffff,
                ]))
        static let midnight = Palette(
            base: Color(rgb: 0x161c28), accent: Color(rgb: 0xbad3ff),
            working: Color(rgb: 0x6acfff), glow: Color(rgb: 0x859cff), edge: Color(rgb: 0xc99bff),
            header: [0x263755, 0x1c253a, 0x312947].map(Color.init(rgb:)),
            terminal: TerminalColors(
                background: 0x0e131e, foreground: 0xe2eaff, cursor: 0xbad3ff,
                selection: 0x35456b,
                ansi: [
                    0x080b13, 0xff8195, 0x68dbac, 0xf8c879, 0x8cadff, 0xd399ff, 0x6acfff, 0xdae2f6,
                    0x8d9bb8, 0xffa6b7, 0x94f8c8, 0xffe3a9, 0xb2c9ff, 0xe7bfff, 0xa0ecff, 0xffffff,
                ]))
        static let winter = Palette(
            base: Color(rgb: 0x0d2928), accent: Color(rgb: 0xffd687),
            working: Color(rgb: 0x82eae8), glow: Color(rgb: 0xffd687), edge: Color(rgb: 0xff6d80),
            header: [0x105843, 0x18443b, 0x552036, 0x871f3d].map(Color.init(rgb:)),
            terminal: TerminalColors(
                background: 0x071e20, foreground: 0xfff7e7, cursor: 0xffd687,
                selection: 0x674050,
                ansi: [
                    0x031214, 0xff7888, 0x73e5a7, 0xffd687, 0x94cfff, 0xfda3ca, 0x72e3db, 0xf6f4e8,
                    0x91adae, 0xffa4ac, 0x9dffc9, 0xffedb1, 0xbcdeff, 0xffc3df, 0xb0fff1, 0xfffffa,
                ]))
        static let sunset = Palette(
            base: Color(rgb: 0x201337), accent: Color(rgb: 0x64faff),
            working: Color(rgb: 0x4dfbff), glow: Color(rgb: 0xbd74ff), edge: Color(rgb: 0xff49b7),
            header: [0x123e69, 0x412080, 0x8c146a, 0x953347].map(Color.init(rgb:)),
            terminal: TerminalColors(
                background: 0x100c23, foreground: 0xf5efff, cursor: 0x4dfbff,
                selection: 0x593075,
                ansi: [
                    0x090618, 0xff6b88, 0x37f7be, 0xffb465, 0x91a4ff, 0xff58c6, 0x4dfbff, 0xf3e7ff,
                    0xa099c5, 0xff9899, 0x8bffd5, 0xffda8c, 0xbba2ff, 0xff97e3, 0xa1ffff, 0xfffaff,
                ]))
    }
}

extension Color {
    init(rgb: UInt32) {
        self.init(
            .sRGB, red: Double(rgb >> 16) / 255, green: Double(rgb >> 8 & 255) / 255,
            blue: Double(rgb & 255) / 255)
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

    var workspacePalette: WorkspaceTheme.Palette { workspaceTheme.palette(for: colorScheme) }

    var animateWorkspace: Bool { !accessibilityReduceMotion && scenePhase == .active }
}

struct WorkspaceCanvas: View {
    enum Surface { case content, sidebar, launch }
    var surface: Surface = .content
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.workspacePalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let sidebar = surface == .sidebar
        let launch = surface == .launch
        ZStack {
            sidebar ? palette.base : palette.canvas
            LinearGradient(colors: palette.header, startPoint: .topLeading, endPoint: .bottomTrailing)
                .opacity(sidebar ? 0.22 : launch ? 0.24 : 0.07)
            if launch {
                RadialGradient(
                    colors: [palette.working.opacity(0.12), .clear], center: .center,
                    startRadius: 0, endRadius: 300)
                if theme.landscape == nil { LaunchWaves(palette: palette) }
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: palette)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// A quiet contour pattern for the standard themes, confined to the launch screen.
private struct LaunchWaves: View {
    let palette: WorkspaceTheme.Palette

    var body: some View {
        Canvas { context, size in
            let width = size.width
            let height = size.height
            guard height > 250 else { return }
            let depth = min(260, height * 0.36)
            let color = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [palette.working, palette.glow, palette.edge]),
                startPoint: .zero, endPoint: CGPoint(x: width, y: 0))
            for line in 0...22 {
                let t = CGFloat(line) / 22
                var path = Path()
                path.move(to: CGPoint(x: 0, y: height - depth * (0.83 - t * 0.78)))
                path.addCurve(
                    to: CGPoint(x: width, y: height - depth * (0.3 + t * 0.7)),
                    control1: CGPoint(x: width * 0.32, y: height + depth * (0.38 - t * 1.16)),
                    control2: CGPoint(x: width * 0.72, y: height - depth * (0.96 - t * 1.41)))
                context.opacity = 0.1 + 0.10 * t
                context.stroke(path, with: color, lineWidth: 0.8)
            }
        }
    }
}

struct WorkspaceBanner: View {
    @Environment(\.workspacePalette) private var palette
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        palette.banner
            .overlay { if theme == .gta6 { NeonReflections() } }
            .overlay(alignment: .bottom) {
                palette.spectrum.frame(height: theme == .gta6 ? 2 : 1)
                    .opacity(theme == .gta6 ? 1 : 0.5)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.32), value: palette)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Move the reflections behind the controls, away from terminal text.
private struct NeonReflections: View {
    @Environment(\.animateWorkspace) private var animate

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let glass = HStack(spacing: 7) {
                Color.white.opacity(0.06).frame(width: 34)
                Color.white.opacity(0.12).frame(width: 3)
                Color.white.opacity(0.04).frame(width: 76)
            }
            .frame(height: size.height * 2)
            .rotationEffect(.degrees(28))
            .position(x: size.width / 2, y: size.height / 2)
            if animate {
                glass.phaseAnimator([false, true]) { beam, right in
                    beam.offset(x: size.width * (right ? 0.33 : -0.33))
                } animation: { _ in
                    .easeInOut(duration: 9)
                }
            } else {
                glass
            }
        }
        .clipped()
    }
}

extension WorkspaceTheme {
    @MainActor private static let artwork: [String: Image] = {
        var images: [String: Image] = [:]
        for name in ["Santa", "Palms", "Winter", "Coast"] {
            if let url = Assets.bundle.url(forResource: name, withExtension: "svg", subdirectory: "Themes"),
                let image = NSImage(contentsOf: url)
            {
                images[name] = Image(nsImage: image)
            }
        }
        return images
    }()

    @MainActor var landscape: Image? {
        switch self {
        case .christmas: Self.artwork["Winter"]
        case .gta6: Self.artwork["Coast"]
        default: nil
        }
    }

    @MainActor var emblem: Image? {
        switch self {
        case .christmas: Self.artwork["Santa"]
        case .gta6: Self.artwork["Palms"]
        default: nil
        }
    }
}

struct ThemeEmblem: View {
    let size: CGFloat
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.animateWorkspace) private var animate

    var body: some View {
        if let emblem = theme.emblem {
            emblem.resizable().scaledToFit()
                // Use the existing vertical padding so theme changes never resize a PTY.
                .frame(width: size, height: size).frame(height: 0)
                .contentTransition(.opacity)
                .animation(animate ? .easeInOut(duration: 0.32) : nil, value: theme)
                .shadow(color: theme == .gta6 ? .pink.opacity(0.65) : .black.opacity(0.3), radius: 4, y: 1)
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

struct LaunchMessage: View {
    let symbol: String
    let title: String
    let detail: String
    @Environment(\.workspacePalette) private var palette

    var body: some View {
        ViewThatFits(in: .vertical) {
            VStack(spacing: 10) {
                icon
                Text(verbatim: title).font(.title2.weight(.semibold)).lineLimit(2)
                Text(verbatim: detail).foregroundStyle(.secondary)
            }
            VStack(spacing: 6) {
                Label(title, systemImage: symbol).font(.headline).lineLimit(1)
                Text(verbatim: detail).font(.callout).foregroundStyle(.secondary).lineLimit(3)
            }
        }
        .truncationMode(.middle)
        .padding(.vertical, 10)
    }

    private var icon: some View {
        let tile = RoundedRectangle(cornerRadius: 18, style: .continuous)
        return Image(systemName: symbol)
            .font(.system(size: 30, weight: .medium))
            .foregroundStyle(palette.spectrum)
            .frame(width: 66, height: 66)
            .background(palette.base, in: tile)
            .overlay { tile.strokeBorder(palette.spectrum.opacity(0.75), lineWidth: 1.5) }
            .shadow(color: palette.glow.opacity(0.23), radius: 15, y: 4)
            .padding(.bottom, 6)
            .accessibilityHidden(true)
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
