import SwiftUI

struct WorkspaceWordmark: View {
    let size: CGFloat
    var glint: CGFloat? = nil

    @Environment(\.workspacePalette) private var palette
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let lettering = Text(verbatim: "supermega3000")
            .font(font)
            .tracking(-size * (theme == .christmas ? 0.005 : 0.013))
            .lineLimit(1)
            .minimumScaleFactor(0.25)
        if contrast == .increased {
            lettering.foregroundStyle(Color(rgb: palette.terminal.foreground))
        } else {
            lettering
                .foregroundStyle(finish)
                .overlay {
                    if let glint {
                        GeometryReader { space in
                            LinearGradient(
                                colors: [.clear, .white.opacity(0.78), .clear],
                                startPoint: .leading, endPoint: .trailing
                            )
                            .frame(width: space.size.width * 0.22, height: space.size.height * 2)
                            .rotationEffect(.degrees(19))
                            .position(x: space.size.width * glint, y: space.size.height / 2)
                        }
                        .mask { lettering }
                    }
                }
                .shadow(color: depth, radius: 0, x: size * 0.015, y: size * 0.034)
                .shadow(color: halo, radius: size * 0.16, y: size * 0.02)
        }
    }

    private var font: Font {
        switch theme {
        case .christmas: .system(size: size, weight: .black, design: .serif)
        case .gta6: .system(size: size, weight: .black).italic()
        default: .system(size: size, weight: .black, design: .rounded)
        }
    }

    private var finish: AnyShapeStyle {
        switch theme {
        case .christmas:
            AnyShapeStyle(
                LinearGradient(
                    stops: [
                        .init(color: Color(rgb: 0xf1ffff), location: 0.24),
                        .init(color: Color(rgb: 0xfff6d9), location: 0.54),
                        .init(color: Color(rgb: 0xeeb35f), location: 0.84),
                    ], startPoint: .top, endPoint: .bottom))
        case .gta6:
            AnyShapeStyle(
                LinearGradient(
                    stops: [
                        .init(color: Color(rgb: 0x65faff), location: 0.22),
                        .init(color: Color(rgb: 0xf5ffff), location: 0.47),
                        .init(color: Color(rgb: 0xc378ff), location: 0.49),
                        .init(color: Color(rgb: 0xff67cf), location: 0.76),
                        .init(color: Color(rgb: 0xffbbeb), location: 0.90),
                    ], startPoint: .top, endPoint: .bottom))
        default:
            AnyShapeStyle(
                LinearGradient(
                    colors: [palette.working, palette.glow, palette.edge],
                    startPoint: .topLeading, endPoint: .bottomTrailing))
        }
    }

    private var depth: Color {
        switch theme {
        case .christmas: Color(rgb: 0x781e42)
        case .gta6: Color(rgb: 0x7d35d5)
        default: palette.accent.opacity(0.36)
        }
    }

    private var halo: Color {
        palette.glow.opacity(theme == .gta6 ? 0.62 : 0.26)
    }
}

struct WorkspaceLandscape: View {
    let width: CGFloat
    let height: CGFloat

    @Environment(\.workspaceTheme) private var theme
    @Environment(\.animateWorkspace) private var animate

    var body: some View {
        if let image = theme.landscape {
            image.resizable().scaledToFill()
                .frame(width: width, height: height)
                .clipped()
                .mask {
                    if height < width * 0.30 {
                        LinearGradient(
                            colors: [.clear, .white], startPoint: .top,
                            endPoint: UnitPoint(x: 0.5, y: 0.30))
                    } else {
                        Color.white
                    }
                }
                .contentTransition(.opacity)
                .animation(animate ? .easeInOut(duration: 0.32) : nil, value: theme)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

struct EmptyTerminalArtwork<Prompt: View>: View {
    enum Content {
        case message, sessionControl

        var promptHeight: CGFloat { self == .message ? 74 : 40 }
        var landscapeClearance: CGFloat { self == .message ? 135 : 74 }
        var horizontalPadding: CGFloat { self == .message ? 12 : 8 }
    }

    let content: Content
    @ViewBuilder let prompt: () -> Prompt
    @Environment(\.workspaceTheme) private var theme

    var body: some View {
        GeometryReader { pane in
            let width = pane.size.width
            let landscapeHeight = width * 0.30
            let showsLandscape =
                pane.size.height - landscapeHeight >= content.landscapeClearance
                && theme.landscape != nil
            let space = pane.size.height - (showsLandscape ? landscapeHeight : 0)
            let markHeight = min(106, width * 0.17, max(0, space - content.promptHeight))
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    if markHeight >= 22 {
                        WorkspaceWordmark(size: markHeight * 0.70)
                            .frame(maxWidth: width * 0.80)
                            .frame(height: markHeight)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    prompt()
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, content.horizontalPadding)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if showsLandscape { WorkspaceLandscape(width: width, height: landscapeHeight) }
            }
        }
        .background { WorkspaceCanvas(surface: .launch) }
    }
}
