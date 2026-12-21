# Third-party notices

supermega3000 bundles third-party software under its own license terms.
Both the development app and the release app ship their notices in
`Contents/Resources/Licenses`.

| Component | Notice in the app |
| --- | --- |
| [Ghostty](https://github.com/ghostty-org/ghostty) and its bundled components | `ghostty/` from the prebuilt GhosttyKit XCFramework |
| [libghostty-spm](https://github.com/Lakr233/libghostty-spm) | `libghostty-spm/` from the XCFramework and `libghostty-spm.txt` from the pinned wrapper |
| [DisplayLink](https://github.com/Lakr233/DisplayLink) | `DisplayLink.txt` |
| [Yams](https://github.com/jpsim/Yams) | `Yams.txt` |
| [libyaml](https://github.com/yaml/libyaml/blob/acd6f6f014c25e46363e718381e0b35205df2d83/License), bundled by Yams | `libyaml.txt` |
| [Tree-sitter](https://github.com/tree-sitter/tree-sitter), including Unicode data | `tree-sitter.txt`, `tree-sitter-icu.txt` |
| Tree-sitter grammars for [Java](https://github.com/tree-sitter/tree-sitter-java), [Kotlin](https://github.com/tree-sitter-grammars/tree-sitter-kotlin) and [C#](https://github.com/tree-sitter/tree-sitter-c-sharp) | `tree-sitter-java.txt`, `tree-sitter-kotlin.txt`, `tree-sitter-c-sharp.txt` |

The Ghostty resource bundle carries additional runtime notices, including
bash-preexec's license beside the shell integration. The release build
uses the dependency revisions recorded in [Package.resolved](Package.resolved).
tmux and optional external command-line tools are installed separately.
