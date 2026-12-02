//
//  RaTeXBridgeTests.swift
//  MarkdownEngineRaTeXTests
//
//  `RaTeXBridge` renders through RaTeX with the disk mirror off, so every case typesets.
//

import AppKit
import Testing
import MarkdownEngine
@testable import MarkdownEngineRaTeX

@MainActor
@Suite("RaTeX bridge")
struct RaTeXBridgeTests {
    private let bridge = RaTeXBridge(usesDiskCache: false)
    private let theme = MarkdownEditorTheme.default

    private func render(_ latex: String, _ mode: LatexRenderMode = .inline, size: CGFloat = 16) -> LatexRenderResult? {
        _ = NSApplication.shared
        return bridge.render(latex: latex, mode: mode, fontSize: size, theme: theme)
    }

    @Test("what KaTeX draws renders", arguments: [
        #"\frac{-b \pm \sqrt{b^2-4ac}}{2a}"#,
        #"\boxed{\frac{2}{3}}"#,
        #"x \xlongequal{u=\cos x} y"#,
        #"\begin{array}{c|cc} X & 0 & 1 \\ \hline P & 1-p & p \end{array}"#,
        #"f(x) = \underbrace{\frac{f(x)-f(-x)}{2}}_{\text{奇}}"#,
        #"\lim_{\substack{x \to 0 \\ y \to 0}} f(x, y)"#,
        #"\mathring{U}(x_0) \because a \nRightarrow b"#,
        #"\begin{cases} x = 1 \\ y = 2 \end{cases}"#,
        #"\left( a \middle| b \right) \tag{1}"#,
    ])
    func renders(_ latex: String) {
        let r = render(latex)
        #expect(r != nil)
        #expect((r?.size.width ?? 0) > 0 && (r?.size.height ?? 0) > 0)
    }

    @Test("a syntax error renders nothing, so the host shows the source")
    func parseError() {
        #expect(render(#"\frac{a}{b"#) == nil)
        #expect(render(#"\notACommand x"#) == nil)
    }

    @Test("display style is larger than inline style")
    func displayVersusInline() throws {
        let inline = try #require(render(#"\sum_{i=1}^n \frac{1}{i}"#, .inline))
        let display = try #require(render(#"\sum_{i=1}^n \frac{1}{i}"#, .display))
        #expect(display.size.height > inline.size.height * 1.3)
    }

    @Test("the baseline leaves room for what hangs below it")
    func baseline() throws {
        let plain = try #require(render("x"))
        let sub = try #require(render("x_n"))
        let frac = try #require(render(#"\frac{1}{2}"#))
        #expect(plain.baselineOffset >= 0 && plain.baselineOffset < plain.size.height * 0.3)
        #expect(sub.baselineOffset > plain.baselineOffset)
        #expect(frac.baselineOffset > plain.baselineOffset && frac.baselineOffset < frac.size.height)
    }

    @Test("CJK in \\text{} is drawn, one glyph per character")
    func cjk() throws {
        let one = try #require(render(#"\text{奇}"#))
        let two = try #require(render(#"\text{奇偶}"#))
        #expect(two.size.width > one.size.width * 1.6)
    }
}
