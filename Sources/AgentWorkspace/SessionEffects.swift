import SwiftUI

/// The sidebar and terminal share one activity signal. Keep animation in the
/// decoration so hook updates can't resize a PTY or restart a terminal view.
struct WorkingOutline: View {
    @Environment(\.workspacePalette) private var palette
    @Environment(\.animateWorkspace) private var animate

    var body: some View {
        let card = RoundedRectangle(cornerRadius: 10, style: .continuous)
        ZStack {
            card.strokeBorder(palette.spectrum, lineWidth: 1.5)
                .shadow(color: palette.working.opacity(0.38), radius: 4)
            if animate {
                Orbit()
                    .mask(card.strokeBorder(lineWidth: 2))
            }
        }
        .allowsHitTesting(false).accessibilityHidden(true)
    }

    // Rotate only a small highlight, never the card's text or its layout.
    private struct Orbit: View {
        @ViewState private var spinning = false

        var body: some View {
            GeometryReader { proxy in
                let size = proxy.size
                let diameter = hypot(size.width, size.height) + 2
                AngularGradient(
                    colors: [.clear, .white, .clear, .clear, .clear, .clear, .clear],
                    center: .center
                )
                .frame(width: diameter, height: diameter)
                .rotationEffect(.degrees(spinning ? 360 : 0))
                .position(x: size.width / 2, y: size.height / 2)
            }
            .onAppear {
                withAnimation(.linear(duration: 3.5).repeatForever(autoreverses: false)) { spinning = true }
            }
        }
    }
}

struct WorkingBar: View {
    @Environment(\.workspacePalette) private var palette
    @Environment(\.animateWorkspace) private var animate

    var body: some View {
        palette.spectrum
            .overlay {
                if animate {
                    GeometryReader { proxy in
                        let width = proxy.size.width
                        let length = min(230, width * 0.45)
                        LinearGradient(
                            colors: [.clear, .white.opacity(0.65), .white, .clear],
                            startPoint: .leading, endPoint: .trailing
                        )
                        .frame(width: length)
                        .phaseAnimator([false, true]) { light, right in
                            light.offset(x: right ? width - length : 0)
                        } animation: { _ in
                            .easeInOut(duration: 1.8)
                        }
                    }
                }
            }
            .clipShape(Capsule())
            .frame(height: 3)
            .shadow(color: palette.working.opacity(0.65), radius: 4)
            .padding(.horizontal, 8).padding(.bottom, 4)
            .allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct TerminalFrame: View {
    let selected: Bool
    let working: Bool
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.workspacePalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .bottom) {
            if theme == .gta6 {
                EllipticalGradient(
                    colors: [palette.edge.opacity(0.15), .clear],
                    center: UnitPoint(x: 0.9, y: -0.08), endRadiusFraction: 0.45)
                EllipticalGradient(
                    colors: [palette.working.opacity(0.12), .clear],
                    center: UnitPoint(x: 0.08, y: 1.1), endRadiusFraction: 0.42)
            }
            if theme == .gta6 || working {
                Rectangle().strokeBorder(palette.spectrum, lineWidth: 1)
                    .shadow(color: palette.glow, radius: 5)
                    .opacity(working ? 0.8 : 0.5)
                    .padding(selected ? 2 : 0)
            }
            if selected {
                Rectangle().strokeBorder(palette.accent, lineWidth: 2)
            }
            if working {
                WorkingBar().transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .clipped()
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.25), value: working)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: selected)
        .allowsHitTesting(false).accessibilityHidden(true)
    }
}
