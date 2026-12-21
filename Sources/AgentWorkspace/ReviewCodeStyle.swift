import AppKit

// Keep syntax color local to the visible text. Source, search and copied excerpts stay literal.
enum ReviewCodeStyle {
    private static func color(light: Int, dark: Int) -> NSColor {
        NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                blue: CGFloat(rgb & 255) / 255, alpha: 1)
        }
    }

    static let addition = color(light: 0x16713c, dark: 0x7ce6a2)
    static let deletion = color(light: 0xbc2946, dark: 0xff949e)
    static let hunk = color(light: 0x33618c, dark: 0x91c7fc)
    private static let keyword = color(light: 0x932867, dark: 0xff91c9)
    private static let type = color(light: 0x6044a6, dark: 0xc7aeff)
    private static let literal = color(light: 0x015a82, dark: 0x8ed5ff)
    private static let comment = color(light: 0x586574, dark: 0xa3b2bd)
    private static let cStyle: Set<String> = [
        "swift", "c", "cpp", "cs", "h", "hpp", "m", "mm", "java", "kt", "js", "jsx", "ts", "tsx", "json",
        "go", "rs", "scala", "dart", "php",
    ]
    private static let scripts: Set<String> = ["py", "rb", "sh", "bash", "zsh", "yaml", "yml", "toml"]
    private static let cStyleTokens = tokens(commentPrefix: "//")
    private static let scriptTokens = tokens(commentPrefix: "#")

    private static func tokens(commentPrefix: String) -> NSRegularExpression? {
        let keywords =
            "as|async|await|break|case|catch|class|const|continue|def|default|defer|do|else|end|enum|export|"
            + "extends|false|final|for|from|func|function|guard|if|import|in|init|interface|is|let|new|nil|"
            + "null|private|protocol|public|return|self|static|struct|switch|this|throw|throws|true|try|type|var|while"
        let literals = #"("(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|\b\d+(?:\.\d+)?\b)"#
        return try? NSRegularExpression(
            pattern: #"(\#(commentPrefix).*)|\#(literals)|\b([A-Z]\w*)\b|\b(\#(keywords))\b"#)
    }

    static func attributed(_ line: ReviewPatch.Line, path: String, font: NSFont) -> NSAttributedString {
        let text = line.displayText
        let result = NSMutableAttributedString(
            string: text,
            attributes: [
                .font: font, .foregroundColor: line.isCode ? NSColor.labelColor : hunk,
            ])
        guard line.isCode, text.utf8.count <= 2048 else { return result }
        let ext = (path as NSString).pathExtension.lowercased()
        let tokens = cStyle.contains(ext) ? cStyleTokens : scripts.contains(ext) ? scriptTokens : nil
        let range = NSRange(location: 0, length: result.length)
        tokens?.enumerateMatches(in: text, range: range) { match, _, _ in
            guard let match else { return }
            let color: NSColor
            if match.range(at: 1).location != NSNotFound {
                color = comment
            } else if match.range(at: 2).location != NSNotFound {
                color = literal
            } else if match.range(at: 3).location != NSNotFound {
                color = type
            } else {
                color = keyword
            }
            result.addAttribute(.foregroundColor, value: color, range: match.range)
        }
        return result
    }
}
