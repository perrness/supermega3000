import SwiftUI
import Testing

@testable import AgentWorkspace

@MainActor
struct WorkspaceThemeTests {
    @Test func systemFollowsTheWindowAndExplicitThemesStayFixed() {
        for appearance in [ColorScheme.light, .dark] {
            let matching: WorkspaceTheme = appearance == .dark ? .dark : .light
            #expect(WorkspaceTheme.system.palette(for: appearance) == matching.palette(for: appearance))
        }
        for theme in WorkspaceTheme.allCases where theme != .system {
            #expect(theme.palette(for: .light) == theme.palette(for: .dark))
        }
    }

    @Test func nativePalettesSpecifyNormalAndBrightANSIColors() {
        for theme in WorkspaceTheme.allCases {
            let native = theme.terminalTheme
            for (appearance, configuration) in [(ColorScheme.light, native.light), (.dark, native.dark)] {
                let colors = theme.palette(for: appearance).terminal
                #expect(colors.ansi.count == 16)
                let lines = configuration.rendered.split(separator: "\n")
                #expect(lines.contains("minimum-contrast = 4.5"))
                for (index, color) in colors.ansi.enumerated() {
                    let entry = String(format: "palette = %d=%06x", index, color)
                    #expect(lines.contains(Substring(entry)))
                }
            }
        }
    }

    @Test func bothSpecialThemesLoadTheirVectorArtwork() {
        for theme in WorkspaceTheme.allCases {
            let illustrated = theme == .gta6 || theme == .christmas
            #expect((theme.landscape != nil) == illustrated)
            #expect((theme.emblem != nil) == illustrated)
        }
    }

    @Test(arguments: WorkspaceTheme.allCases)
    func emptyPaneArtworkKeepsTheWordmarkInsideTheCompactPane(theme: WorkspaceTheme) throws {
        _ = NSApplication.shared
        func bitmap<Content: View>(of content: Content) throws -> NSBitmapImageRep {
            let view = content.frame(width: 200, height: 79)
                .environment(\.workspaceTheme, theme)
            return NSBitmapImageRep(cgImage: try #require(ImageRenderer(content: view).cgImage))
        }
        let background = try bitmap(of: WorkspaceCanvas(surface: .launch))
        let pane = try bitmap(
            of: EmptyTerminalArtwork(content: .sessionControl) {
                Button("New Session", systemImage: "plus") {}
            })
        let inkedColumns = (0..<pane.pixelsWide).filter { x in
            (0..<45).contains { y in
                guard let base = background.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB),
                    let ink = pane.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB)
                else { return false }
                return max(
                    abs(ink.redComponent - base.redComponent),
                    abs(ink.greenComponent - base.greenComponent),
                    abs(ink.blueComponent - base.blueComponent)) > 0.28
            }
        }
        #expect(inkedColumns.count > 115)
        #expect((inkedColumns.first ?? 0) >= 14)
        #expect((inkedColumns.last ?? pane.pixelsWide) < pane.pixelsWide - 14)
    }

    @Test func workingBarStaysInTheTerminalInsetWithMotionPaused() throws {
        _ = NSApplication.shared
        for working in [false, true] {
            let frame = TerminalFrame(selected: false, working: working)
                .frame(width: 320, height: 120)
                .environment(\.workspaceTheme, .gta6)
                .environment(\.scenePhase, .inactive)
            let image = try #require(ImageRenderer(content: frame).cgImage)
            let pixels = NSBitmapImageRep(cgImage: image)
            // The neon frame is always present. Only working panes have a
            // second, solid highlight in Ghostty's 12-point bottom margin.
            let column = (0..<pixels.pixelsHigh).map {
                pixels.colorAt(x: pixels.pixelsWide / 2, y: $0)?.alphaComponent ?? 0
            }
            #expect(column.dropFirst(12).dropLast(12).allSatisfy { $0 < 0.1 })
            #expect(column.suffix(12).dropLast(2).contains { $0 > 0.9 } == working)
        }
    }

    @Test func snowIsSparseBoundedAndTransparentToClicks() throws {
        _ = NSApplication.shared
        let snow = SnowView(frame: CGRect(x: 0, y: 0, width: 1120, height: 720))
        snow.layoutSubtreeIfNeeded()
        let field = try #require(snow.layer?.sublayers?.first)
        let flakes = try #require(field.sublayers)
        #expect((40...70).contains(flakes.count))
        #expect(snow.hitTest(CGPoint(x: 600, y: 400)) == nil)
        #expect(field.speed == 0)
        snow.moving = true
        #expect(field.speed == 1)
        let fall = try #require(flakes.first?.animation(forKey: "fall") as? CABasicAnimation)
        // AppKit's y-axis runs up from the bottom of the view.
        #expect(try #require(fall.fromValue as? CGFloat) > snow.bounds.height)
        #expect(try #require(fall.toValue as? CGFloat) < 0)
        #expect(fall.duration > 15)
        snow.setFrameSize(CGSize(width: 6000, height: 4000))
        snow.layoutSubtreeIfNeeded()
        #expect(field.frame == snow.bounds)
        #expect((field.sublayers?.count ?? 0) <= 140)
        snow.setFrameSize(CGSize(width: 700, height: 450))
        snow.layoutSubtreeIfNeeded()
        #expect((field.sublayers?.count ?? 0) < flakes.count)
        #expect(field.sublayers?.first === flakes.first)
        snow.moving = false
        #expect(field.speed == 0)
    }
}
