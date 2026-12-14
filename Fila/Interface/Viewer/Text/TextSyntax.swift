import FilaBackendUI
import Foundation
import RunestoneLanguageSupport
import RunestoneThemeSupport
import UIKit

enum TextSyntax {
    static let choices: [(name: String, language: () -> TreeSitterLanguage)] = [
        ("Astro", { .astro }), ("Bash", { .bash }), ("C", { .c }), ("C#", { .cSharp }),
        ("C++", { .cpp }), ("CSS", { .css }), ("Elixir", { .elixir }), ("Elm", { .elm }),
        ("Go", { .go }), ("Haskell", { .haskell }), ("HTML / XML", { .html }), ("Java", { .java }),
        ("JavaScript", { .javaScript }), ("JSON", { .json }), ("JSON5", { .json5 }), ("JSX", { .jsx }),
        ("Julia", { .julia }), ("LaTeX", { .latex }), ("Lua", { .lua }), ("Markdown", { .markdown }),
        ("OCaml", { .ocaml }), ("Perl", { .perl }), ("PHP", { .php }), ("Python", { .python }),
        ("R", { .r }), ("Ruby", { .ruby }), ("Rust", { .rust }), ("SCSS", { .scss }),
        ("SQL", { .sql }), ("Svelte", { .svelte }), ("Swift", { .swift }), ("TOML", { .toml }),
        ("TSX", { .tsx }), ("TypeScript", { .typeScript }), ("YAML", { .yaml }),
    ]

    static func language(named name: String) -> TreeSitterLanguage? {
        choices.first { $0.name == name }?.language()
    }

    static func language(for path: String, text: String) -> TreeSitterLanguage? {
        let name = (path as NSString).lastPathComponent
        return byExtension((name as NSString).pathExtension.lowercased())
            ?? byInterpreter(of: text)
            ?? byName(name, at: path)
    }

    private static func byExtension(_ ext: String) -> TreeSitterLanguage? {
        switch ext {
        case "c", "h", "m": .c
        case "cpp", "cc", "cxx", "hpp", "hh", "hxx", "mm": .cpp
        case "cs": .cSharp
        case "swift": .swift
        case "py", "pyw": .python
        case "rb", "gemspec", "podspec": .ruby
        case "pl", "pm", "t": .perl
        case "lua": .lua
        case "sh", "bash", "zsh", "zshrc", "zshenv", "zprofile", "bashrc", "bash_profile", "profile": .bash
        case "json": .json
        case "json5": .json5
        case "yml", "yaml": .yaml
        case "toml": .toml
        case "md", "markdown": .markdown
        case "html", "htm", "xhtml", "xml", "caml", "plist", "entitlements", "mobileconfig", "svg", "storyboard", "xib": .html
        case "css": .css
        case "scss", "sass": .scss
        case "js", "mjs", "cjs": .javaScript
        case "jsx": .jsx
        case "ts", "mts", "cts": .typeScript
        case "tsx": .tsx
        case "go": .go
        case "rs": .rust
        case "java": .java
        case "sql": .sql
        case "php": .php
        case "tex", "sty", "cls": .latex
        case "ex", "exs": .elixir
        case "elm": .elm
        case "hs": .haskell
        case "jl": .julia
        case "ml", "mli": .ocaml
        case "r": .r
        case "svelte": .svelte
        case "astro": .astro
        default: nil
        }
    }

    private static func byInterpreter(of text: String) -> TreeSitterLanguage? {
        guard text.hasPrefix("#!") else { return nil }
        // Normalize CRLF first: Swift treats "\r\n" as one Character that matches neither "\r" nor "\n".
        var words = text.prefix(512)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .prefix(while: { $0 != "\n" && $0 != "\r" })
            .dropFirst(2)
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .map(String.init)
        guard !words.isEmpty else { return nil }
        if (words[0] as NSString).lastPathComponent == "env" {
            words.removeFirst()
            while let word = words.first, word.hasPrefix("-") || word.contains("=") { words.removeFirst() }
            guard !words.isEmpty else { return nil }
        }
        return switch (words[0] as NSString).lastPathComponent.lowercased() {
        case "sh", "bash", "zsh", "dash", "ash", "ksh", "mksh": .bash
        case "python", "python2", "python3": .python
        case "perl": .perl
        case "ruby": .ruby
        case "lua": .lua
        case "node", "nodejs": .javaScript
        case "php": .php
        case "r", "rscript": .r
        case "julia": .julia
        case "swift": .swift
        default: nil
        }
    }

    private static func byName(_ name: String, at path: String) -> TreeSitterLanguage? {
        switch name {
        case "Makefile", "makefile", "GNUmakefile", "Dockerfile", "Containerfile": return .bash
        case ".gitconfig", ".gitmodules": return .toml
        case "Gemfile", "Rakefile", "Podfile", "Brewfile": return .ruby
        default: break
        }
        guard path.contains("/DEBIAN/") || path.contains("/debian/") else { return nil }
        return switch name {
        case "control": .yaml
        case "preinst", "postinst", "prerm", "postrm": .bash
        default: nil
        }
    }
}

final class ScaledEditorTheme: EditorTheme {
    static func theme(for traits: UITraitCollection) -> ScaledEditorTheme {
        ScaledEditorTheme(
            base: traits.userInterfaceStyle == .dark ? OneDarkTheme() : TomorrowTheme(),
            pointSize: UIFontMetrics(forTextStyle: .body).scaledValue(for: FilaUI.Font.monospacedBodySize, compatibleWith: traits),
        )
    }

    let font: UIFont
    let lineNumberFont: UIFont
    private let base: EditorTheme

    private init(base: EditorTheme, pointSize: CGFloat) {
        self.base = base
        font = .monospacedSystemFont(ofSize: pointSize, weight: .regular)
        lineNumberFont = font
    }

    var backgroundColor: UIColor { base.backgroundColor }
    var userInterfaceStyle: UIUserInterfaceStyle { base.userInterfaceStyle }
    var textColor: UIColor { base.textColor }
    var gutterBackgroundColor: UIColor { base.gutterBackgroundColor }
    var gutterHairlineColor: UIColor { base.gutterHairlineColor }
    var gutterHairlineWidth: CGFloat { base.gutterHairlineWidth }
    var lineNumberColor: UIColor { base.lineNumberColor }
    var selectedLineBackgroundColor: UIColor { base.selectedLineBackgroundColor }
    var selectedLinesLineNumberColor: UIColor { base.selectedLinesLineNumberColor }
    var selectedLinesGutterBackgroundColor: UIColor { base.selectedLinesGutterBackgroundColor }
    var invisibleCharactersColor: UIColor { base.invisibleCharactersColor }
    var pageGuideHairlineColor: UIColor { base.pageGuideHairlineColor }
    var pageGuideHairlineWidth: CGFloat { base.pageGuideHairlineWidth }
    var pageGuideBackgroundColor: UIColor { base.pageGuideBackgroundColor }
    var markedTextBackgroundColor: UIColor { base.markedTextBackgroundColor }
    var markedTextBackgroundCornerRadius: CGFloat { base.markedTextBackgroundCornerRadius }
    func textColor(for highlightName: String) -> UIColor? { base.textColor(for: highlightName) }
    func fontTraits(for highlightName: String) -> FontTraits { base.fontTraits(for: highlightName) }
}
