import SwiftUI

/// Small, self-contained sprites. Only the desk redraws at animation cadence.
struct SpecialistAvatar: View {
    enum Pose { case typing, thinking, waiting, quiet, recent, done }
    let number: Int
    let pose: Pose
    var animates = true
    @Environment(\.animateWorkspace) private var animate

    var body: some View {
        Group {
            if animates && animate && (pose == .typing || pose == .thinking) {
                TimelineView(.animation(minimumInterval: 1.0 / 6)) { tick in
                    frame(Int(tick.date.timeIntervalSinceReferenceDate * 6) + number * 11)
                }
            } else {
                frame(0)
            }
        }
        .aspectRatio(40 / 32, contentMode: .fit)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    func frame(_ tick: Int) -> some View {
        Canvas { context, size in
            context.scaleBy(x: size.width / 40, y: size.height / 32)
            let ink = Color(pixel: 0x101428), chair = Color(pixel: 0x44466c)
            let screen = Color(pixel: 0x102637), mint = Color(pixel: 0x5df4cb)
            let bright = Color(pixel: 0xfff3d5), glass = Color(pixel: 0x93dfff)
            let variant = (max(number, 1) - 1) % 6
            let coat = Color(pixel: [0xffa452, 0x71e0b6, 0xf3a5cd, 0x9acaff, 0xd3b4ff, 0xf9ebd5][variant])
            let hoodie = Color(pixel: [0x5c74e8, 0xc375d9, 0x18b5bd, 0xe3745f, 0xd2608b, 0x368ad0][variant])
            let shade = Color(pixel: [0xbe5c40, 0x318a80, 0xb95b8f, 0x4579ae, 0x875fc2, 0x9794ac][variant])
            let working = pose == .typing || pose == .thinking
            let tap = pose == .typing ? tick % 2 : 0
            let lift = working && (tick % 18 >= 14) ? 1 : 0
            let blink = working && tick % 25 == 17
            func box(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ color: Color) {
                context.fill(
                    Path(CGRect(x: x, y: y, width: w, height: h)),
                    with: .color(color), style: FillStyle(antialiased: false))
            }

            // Dusk, two stars, and the pool of light under the desk.
            context.fill(
                Path(CGRect(x: 0, y: 0, width: 40, height: 32)),
                with: .linearGradient(
                    Gradient(colors: [Color(pixel: 0x212342), Color(pixel: 0x31365c), Color(pixel: 0x505077)]),
                    startPoint: .zero, endPoint: CGPoint(x: 35, y: 32)))
            box(0, 26, 40, 6, Color(pixel: 0x242943))
            box(2, 28, 36, 2, ink)
            box(3, 6, 1, 1, glass)
            box(34, 3, 1, 3, bright)
            box(33, 4, 3, 1, bright)
            box(26, 6, 1, 1, glass)
            // Chair, legs, shoes and the back of the hoodie.
            box(2, 14, 6, 9, ink)
            box(3, 15, 4, 7, chair)
            box(4, 21, 10, 4, ink)
            box(5, 22, 8, 2, chair)
            box(8, 25, 2, 3, chair)
            box(5, 27, 8, 1, chair)
            box(12, 22, 6, 5, ink)
            box(15, 25, 5, 3, ink)
            box(15, 26, 4, 1, bright)
            box(7, 16, 10, 7, ink)
            box(8, 17, 8, 5, hoodie)
            box(8, 19, 2, 3, .black.opacity(0.24))
            box(14, 18, 1, 3, bright)

            // Cat, frog, bunny, robot, bear and panda silhouettes.
            let y = 6 - lift
            switch variant {
            case 0, 4, 5:
                for x in [7, 17] {
                    let roundEar = variant != 0
                    box(x, y - 2, 5, 5, ink)
                    if !roundEar { box(x + (x == 7 ? 0 : 3), y - 3, 2, 1, ink) }
                    if roundEar {
                        box(x + 1, y - 3, 3, 1, ink)
                        box(x - 1, y - 1, 7, 3, ink)
                    }
                    box(x + 1, y - 1, 3, 3, variant == 5 ? chair : coat)
                    box(x + 2, y, 1, 1, shade)
                }
            case 1:
                for x in [10, 17] { box(x, y - 2, 6, 6, ink) }
            case 2:
                for x in [9, 16] {
                    box(x, y - 5, 4, 7, ink)
                    box(x + 1, y - 4, 2, 6, coat)
                    box(x + 1, y - 2, 1, 3, shade)
                }
            default:
                box(13, y - 3, 1, 4, ink)
                box(12, y - 4, 3, 2, mint)
            }
            box(8, y, 13, 12, ink)
            box(6, y + 2, 17, 8, ink)
            box(8, y + 1, 13, 10, coat)
            box(7, y + 3, 15, 6, coat)
            box(8, y + 9, 3, 1, shade)
            box(10, y + 10, 5, 1, shade)
            if variant == 3 {
                box(12, y + 3, 10, 6, screen)
            } else if variant == 5 {
                box(12, y + 3, 4, 5, chair)
                box(18, y + 3, 4, 5, chair)
            } else if variant == 0 {
                box(12, y + 1, 1, 2, shade)
                box(15, y + 1, 1, 3, shade)
                box(18, y + 1, 1, 2, shade)
            }
            let eye = variant == 3 ? mint : variant == 5 ? bright : ink
            let eyeY = variant == 1 ? y + 1 : y + 5
            for x in [14, 19] {
                if variant == 1 {
                    box(x - 2, y - 1, 5, 5, coat)
                    box(x - 1, y, 4, 4, bright)
                }
                box(x, eyeY, 2, blink || pose == .quiet || pose == .done ? 1 : 2, eye)
                if pose == .done {
                    box(x - 1, eyeY + 1, 1, 1, eye)
                    box(x + 2, eyeY + 1, 1, 1, eye)
                }
            }
            if variant != 3 {
                box(12, y + 7, 2, 1, Color(pixel: 0xf68383))
                if variant == 1 || pose == .done {
                    box(15, y + 7, 1, 1, ink)
                    box(16, y + 8, 4, 1, ink)
                    box(20, y + 7, 1, 1, ink)
                } else {
                    box(17, y + 8, 2, 1, ink)
                }
            }
            // Headphones and the little microphone.
            box(8, y + 1, 2, 4, ink)
            box(6, y + 4, 5, 5, ink)
            box(7, y + 5, 3, 3, hoodie)
            box(8, y + 5, 1, 2, glass)
            box(10, y + 8, 2, 1, ink)
            box(11, y + 9, 3, 1, ink)

            // Work surface, feet, keyboard and alternating keystrokes.
            box(19, 24, 2, 5, ink)
            box(35, 24, 2, 5, ink)
            box(15, 22, 24, 3, ink)
            box(15, 22, 24, 1, Color(pixel: 0xd99971))
            box(16, 23, 22, 1, Color(pixel: 0x915976))
            box(17, 21, 10, 1, glass)
            box(11, 19, 6, 3, ink)
            box(12, 19, 5, 2, hoodie)
            box(16, 19 - tap, 4, 2, coat)
            box(21, 18 + tap, 3, 2, coat)
            // A changing screen is a signal of activity, never a progress estimate.
            box(30, 18, 3, 4, ink)
            box(28, 21, 7, 1, chair)
            box(24, 8, 14, 12, ink)
            box(25, 9, 12, 9, screen)
            box(25, 9, 12, 1, chair)
            box(26, 9, 1, 1, Color(pixel: 0xff817e))
            box(28, 9, 1, 1, bright)
            box(35, 19, 1, 1, working ? mint : glass)
            switch pose {
            case .typing:
                let lengths = [6, 4, 8, 5, 7, 3]
                for i in 0..<3 {
                    let n = (tick / 3 + i) % lengths.count
                    box(26 + i % 2, 11 + i * 2, lengths[n], 1, [mint, glass, coat][i])
                }
                if tick % 6 < 4 { box(26, 17, 2, 1, bright) }
            case .thinking:
                for i in 0..<3 { box(27 + i * 3, 14 - (i == (tick / 2) % 3 ? 2 : 0), 2, 2, mint) }
            case .waiting:
                box(29, 11, 5, 1, bright)
                box(30, 12, 3, 1, bright)
                box(31, 13, 1, 2, bright)
                box(30, 15, 3, 1, bright)
                box(29, 16, 5, 1, bright)
            case .quiet:
                box(29, 11, 5, 1, glass)
                for i in 0..<3 { box(32 - i, 12 + i, 1, 1, glass) }
                box(29, 15, 5, 1, glass)
            case .recent:
                box(28, 12, 7, 1, glass)
                box(28, 14, 5, 1, glass)
                box(28, 16, 3, 1, mint)
            case .done:
                for i in 0..<3 { box(27 + i, 13 + i, 2, 2, mint) }
                for i in 0..<5 { box(30 + i, 15 - i, 2, 2, mint) }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
    }
}

private extension Color {
    init(pixel: Int) {
        self.init(
            .sRGB, red: Double(pixel >> 16) / 255, green: Double(pixel >> 8 & 255) / 255,
            blue: Double(pixel & 255) / 255)
    }

}
