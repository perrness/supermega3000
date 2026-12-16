import SwiftUI

/// One overlay above the split view, including the live terminal panes. Neither
/// the weather nor the edge lights participate in hit testing or focus.
struct WorkspaceEffects: View {
    @Environment(\.workspaceTheme) private var theme
    @Environment(\.animateWorkspace) private var animate
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        ZStack {
            if theme == .christmas && !reduceMotion {
                Snowfall(moving: animate)
            } else if theme == .gta6 {
                NeonEdges()
            }
        }
        .opacity(contrast == .increased ? 0.45 : 1)
        .clipped().allowsHitTesting(false).accessibilityHidden(true)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: theme)
    }
}

private struct NeonEdges: View {
    @Environment(\.workspacePalette) private var palette
    @Environment(\.animateWorkspace) private var animate

    var body: some View {
        GeometryReader { proxy in
            let height = proxy.size.height
            HStack(spacing: 0) {
                tube(palette.working, height: height, inverted: false)
                Spacer(minLength: 0)
                tube(palette.edge, height: height, inverted: true)
            }
            .frame(height: height)
        }
        .overlay(alignment: .bottom) {
            palette.spectrum.frame(height: 2)
                .shadow(color: palette.edge, radius: 5)
        }
    }

    @ViewBuilder private func tube(_ color: Color, height: CGFloat, inverted: Bool) -> some View {
        let light = LinearGradient(colors: [.clear, color, .white, color, .clear], startPoint: .top, endPoint: .bottom)
            .frame(width: 2, height: height * 0.66)
            .shadow(color: color, radius: 3)
            .shadow(color: color, radius: 9)
        if animate {
            light.phaseAnimator([false, true]) { tube, down in
                tube.offset(y: (down == inverted ? -1 : 1) * height * 0.22)
            } animation: { _ in
                .easeInOut(duration: 6)
            }
        } else {
            light
        }
    }
}

private struct Snowfall: NSViewRepresentable {
    let moving: Bool

    func makeNSView(context: Context) -> SnowView { SnowView() }

    func updateNSView(_ view: SnowView, context: Context) {
        view.moving = moving
    }
}

// Give the compositor individual flakes to move. A full-window SwiftUI or
// Canvas redraw on every frame would compete with scrolling terminal text.
final class SnowView: NSView {
    private let field = CALayer()
    var moving = false {
        didSet {
            guard moving != oldValue else { return }
            let now = CACurrentMediaTime()
            if moving {
                field.beginTime = now - field.timeOffset
                field.speed = 1
                field.timeOffset = 0
            } else {
                field.timeOffset = field.convertTime(now, from: nil)
                field.speed = 0
            }
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        field.masksToBounds = true
        field.speed = 0
        layer?.addSublayer(field)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        guard bounds != field.frame, !bounds.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let oldHeight = field.bounds.height
        field.frame = bounds
        // Roughly 55 flakes in a standard window, with a hard cap on large displays.
        let count = Int(min(140, bounds.width * bounds.height / 14_000))
        let existing = field.sublayers ?? []
        for flake in existing.dropFirst(count) { flake.removeFromSuperlayer() }
        for index in 0..<count {
            let flake = index < existing.count ? existing[index] : CALayer()
            let adding = flake.superlayer == nil
            // A golden-ratio sequence spreads flakes across the width without
            // reshuffling the whole sky on a window resize.
            let x = (CGFloat(index + 1) * 0.618033989).truncatingRemainder(dividingBy: 1)
            flake.position.x = x * bounds.width
            if adding {
                field.addSublayer(flake)
                decorate(flake)
            }
            if adding || oldHeight != bounds.height {
                let previous = flake.presentation()?.position.y
                let phase = previous.map { (oldHeight + 4 - $0) / (oldHeight + 8) }
                fall(flake, phase: adding ? nil : phase)
            }
        }
    }

    private func decorate(_ flake: CALayer) {
        let depth = CGFloat.random(in: 0...1)
        let diameter = 1.2 + depth * depth * 2.6
        flake.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        flake.cornerRadius = diameter / 2
        flake.backgroundColor = CGColor(gray: 1, alpha: 0.22 + 0.44 * depth)
        let drift = CABasicAnimation(keyPath: "transform.translation.x")
        let amplitude = CGFloat.random(in: 6...22)
        drift.fromValue = -amplitude
        drift.toValue = amplitude
        drift.duration = .random(in: 4...8)
        drift.timeOffset = .random(in: 0...(drift.duration * 2))
        drift.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        drift.autoreverses = true
        drift.repeatCount = .infinity
        flake.add(drift, forKey: "drift")
    }

    private func fall(_ flake: CALayer, phase: CGFloat?) {
        let fall = CABasicAnimation(keyPath: "position.y")
        fall.fromValue = bounds.height + 4
        fall.toValue = -4
        fall.duration = (bounds.height + 8) / (9 + 8 * flake.bounds.width)
        fall.timeOffset = (phase ?? .random(in: 0...1)) * fall.duration
        fall.repeatCount = .infinity
        flake.add(fall, forKey: "fall")
    }
}
