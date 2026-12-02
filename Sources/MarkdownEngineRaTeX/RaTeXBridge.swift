//
//  RaTeXBridge.swift
//  MarkdownEngineRaTeX
//
//  Ready-made LatexRenderer conformance backed by RaTeX.
//

import AppKit
import CryptoKit
import Foundation
import MarkdownEngine
import RaTeX

/// A drop-in ``LatexRenderer`` backed by [RaTeX], a KaTeX-compatible math engine
/// written in Rust (parsing and layout) that draws with Core Graphics / Core Text.
///
/// Same contract as `SwiftMathBridge` in `MarkdownEngineLatex`: block (`$$ … $$`,
/// ``LatexRenderMode/display``) and inline (`$ … $`) formulas become `NSImage`s, cached in
/// memory and on disk per (latex, mode, font size, appearance, theme colour). It covers what
/// KaTeX covers — `array`, `\boxed`, `\underbrace`, `\xlongequal`, `\tag`, CJK in `\text{}` … —
/// where SwiftMath leaves a formula unrendered as soon as one command is unknown.
///
/// Light/dark appearance is taken from the key window's effective appearance (falling back to
/// the app's), as `SwiftMathBridge` does. `render` is main-thread-only for that reason.
///
/// [RaTeX]: https://github.com/erweixin/RaTeX
public final class RaTeXBridge: LatexRenderer, @unchecked Sendable {
    private struct CacheKey: Hashable {
        let latex: String
        let mode: LatexRenderMode
        let fontSize: CGFloat
        let isDarkMode: Bool
        let lightColorRGB: UInt32
        let darkColorRGB: UInt32
    }

    private struct CacheEntry {
        let image: NSImage
        let size: CGSize
        let baselineOffset: CGFloat
    }

    private let singleLetterPaddingBottom: CGFloat
    private let usesDiskCache: Bool
    private var cache: [CacheKey: CacheEntry] = [:]
    private let cacheLock = NSLock()

    /// On-disk mirror of the render cache (see `SwiftMathBridge`): a later launch loads the PNG
    /// instead of typesetting. Its own directory, so images rendered by SwiftMath are never reused.
    private lazy var diskCacheDir: URL? = {
        guard usesDiskCache, let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        else { return nil }
        let dir = base.appendingPathComponent("MarkdownEngineRaTeX", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// - Parameter singleLetterPaddingBottom: Extra bottom padding (in points) added to
    ///   single-letter formulas, as `SwiftMathBridge` does.
    public init(singleLetterPaddingBottom: CGFloat = 1.0) {
        self.singleLetterPaddingBottom = singleLetterPaddingBottom
        self.usesDiskCache = true
    }

    /// Without the disk mirror: tests must typeset every time (the mirror would hand back an earlier
    /// run's image), and must not touch the app's cache directory, which they share.
    init(singleLetterPaddingBottom: CGFloat = 1.0, usesDiskCache: Bool) {
        self.singleLetterPaddingBottom = singleLetterPaddingBottom
        self.usesDiskCache = usesDiskCache
    }

    /// Clears the rendered-image cache, in memory and on disk.
    public func clearCache() {
        cacheLock.lock()
        cache.removeAll()
        cacheLock.unlock()
        if let dir = diskCacheDir {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    /// Why `latex` cannot be drawn — RaTeX's message, such as "Undefined control sequence: \\foo" —
    /// or `nil` if it can. For telling an author what to fix; rendering does not need it.
    public static func parseError(_ latex: String, mode: LatexRenderMode = .inline) -> String? {
        do {
            _ = try RaTeXEngine.shared.parse(latex, displayMode: mode == .display)
            return nil
        } catch RaTeXError.parseError(let message) {
            return message
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: - LatexRenderer

    public func render(
        latex: String,
        fontSize: CGFloat,
        theme: MarkdownEditorTheme
    ) -> LatexRenderResult? {
        render(latex: latex, mode: .inline, fontSize: fontSize, theme: theme)
    }

    /// One autorelease pool per formula, so a note styling hundreds of cold formulas in one pass
    /// doesn't pile up the bitmap and disk-cache temporaries (see `SwiftMathBridge`).
    public func render(
        latex: String,
        mode: LatexRenderMode,
        fontSize: CGFloat,
        theme: MarkdownEditorTheme
    ) -> LatexRenderResult? {
        autoreleasepool { renderUnpooled(latex: latex, mode: mode, fontSize: fontSize, theme: theme) }
    }

    private func renderUnpooled(
        latex: String,
        mode: LatexRenderMode,
        fontSize: CGFloat,
        theme: MarkdownEditorTheme
    ) -> LatexRenderResult? {
        let normalizedLatex = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedLatex.isEmpty else { return nil }

        let appearance = NSApp.keyWindow?.effectiveAppearance ?? NSApp.effectiveAppearance
        let isDarkMode = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let textColor = isDarkMode ? theme.latexDarkModeText : theme.latexLightModeText
        let key = CacheKey(
            latex: normalizedLatex,
            mode: mode,
            fontSize: fontSize,
            isDarkMode: isDarkMode,
            lightColorRGB: Self.colorFingerprint(theme.latexLightModeText),
            darkColorRGB: Self.colorFingerprint(theme.latexDarkModeText)
        )

        cacheLock.lock()
        if let cached = cache[key] {
            cacheLock.unlock()
            return LatexRenderResult(image: cached.image, size: cached.size, baselineOffset: cached.baselineOffset)
        }
        cacheLock.unlock()

        if let entry = loadFromDisk(key: key) {
            cacheLock.lock()
            cache[key] = entry
            cacheLock.unlock()
            return LatexRenderResult(image: entry.image, size: entry.size, baselineOffset: entry.baselineOffset)
        }

        guard let entry = renderLatex(normalizedLatex, mode: mode, fontSize: fontSize, textColor: textColor) else {
            return nil
        }

        cacheLock.lock()
        cache[key] = entry
        cacheLock.unlock()
        saveToDisk(key: key, entry: entry)

        return LatexRenderResult(image: entry.image, size: entry.size, baselineOffset: entry.baselineOffset)
    }

    // MARK: - Disk cache

    private func diskFilename(for key: CacheKey) -> String {
        let mode = key.mode == .display ? "display" : "inline"
        let composite = "r1|\(key.latex)|\(mode)|\(key.fontSize)|\(key.isDarkMode)|\(key.lightColorRGB)|\(key.darkColorRGB)"
        let digest = SHA256.hash(data: Data(composite.utf8))
        return digest.map { String(format: "%02x", $0) }.joined() + ".mathcache"
    }

    private func loadFromDisk(key: CacheKey) -> CacheEntry? {
        guard let dir = diskCacheDir else { return nil }
        let url = dir.appendingPathComponent(diskFilename(for: key))
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let png = plist["png"] as? Data,
              let w = plist["w"] as? Double, let h = plist["h"] as? Double,
              let baseline = plist["b"] as? Double,
              let rep = NSBitmapImageRep(data: png) else {
            return nil
        }
        let size = CGSize(width: w, height: h)
        rep.size = size
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        return CacheEntry(image: image, size: size, baselineOffset: CGFloat(baseline))
    }

    private func saveToDisk(key: CacheKey, entry: CacheEntry) {
        guard let dir = diskCacheDir,
              let rep = entry.image.representations.first as? NSBitmapImageRep,
              let png = rep.representation(using: .png, properties: [:]) else { return }
        let plist: [String: Any] = [
            "png": png, "w": Double(entry.size.width), "h": Double(entry.size.height),
            "b": Double(entry.baselineOffset),
        ]
        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        else { return }
        try? data.write(to: dir.appendingPathComponent(diskFilename(for: key)), options: .atomic)
    }

    // MARK: - Rendering

    /// Fold an `NSColor` to a 24-bit fingerprint that busts the cache when the theme changes the
    /// formula colour.
    private static func colorFingerprint(_ color: NSColor) -> UInt32 {
        guard let rgb = color.usingColorSpace(.deviceRGB) else { return 0 }
        let r = UInt32(max(0, min(255, Int(rgb.redComponent * 255))))
        let g = UInt32(max(0, min(255, Int(rgb.greenComponent * 255))))
        let b = UInt32(max(0, min(255, Int(rgb.blueComponent * 255))))
        return (r << 16) | (g << 8) | b
    }

    /// Pixels per point for the bitmaps: the main screen's, or 2 when there is none (tests).
    private static var backingScale: CGFloat { NSScreen.main?.backingScaleFactor ?? 2 }

    private func renderLatex(
        _ latex: String,
        mode: LatexRenderMode,
        fontSize: CGFloat,
        textColor: NSColor
    ) -> CacheEntry? {
        // A parse error (unknown command, unbalanced braces) leaves no image: the host shows the source.
        guard let displayList = try? RaTeXEngine.shared.parse(latex, displayMode: mode == .display, color: textColor)
        else { return nil }
        let renderer = RaTeXRenderer(displayList: displayList, fontSize: fontSize)
        let exactWidth = renderer.width
        let exactHeight = renderer.totalHeight
        guard exactWidth > 0, exactHeight > 0 else { return nil }

        let isSimpleSingleLetter = latex.range(of: #"^[A-Za-z]{1,3}$"#, options: .regularExpression) != nil
        let paddingBottom: CGFloat = isSimpleSingleLetter ? singleLetterPaddingBottom : 0
        let canvasHeight = ceil(exactHeight) + paddingBottom

        // The layout box is KaTeX's: the ink of slanted glyphs overhangs it on the right, and accents,
        // scripts and big delimiters can reach past its height / depth. Draw with slack on every side
        // but the left, then crop to the measured ink (as `SwiftMathBridge` does).
        let rightSlack = ceil(fontSize)
        let vSlack = ceil(fontSize * 0.5)
        let probeWidth = ceil(exactWidth) + rightSlack
        let probeHeight = canvasHeight + 2 * vSlack
        let scale = Self.backingScale
        let pw = Int((probeWidth * scale).rounded()), ph = Int((probeHeight * scale).rounded())
        guard pw > 0, ph > 0,
              let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        // RaTeX draws y-down from the top-left of the formula's box (its views are flipped). The box
        // top sits `vSlack` below the probe's top; the box's baseline is `height` below that.
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: 0, y: probeHeight)
        ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: 0, y: vSlack)
        ctx.setShouldSmoothFonts(false)   // grayscale antialiasing: the image goes on any background
        renderer.draw(in: ctx)
        guard let probeCG = ctx.makeImage() else { return nil }

        let ink = Self.inkBounds(probeCG, sizeInPoints: CGSize(width: probeWidth, height: probeHeight))
        let finalWidth = max(ceil(exactWidth), ceil(ink?.right ?? exactWidth))
        // Whole points, so the crop lands on pixel rows at any backing scale.
        let extraTop = max(0, min(vSlack, ceil(vSlack - (ink?.top ?? vSlack))))
        let extraBottom = max(0, min(vSlack, ceil((ink?.bottom ?? 0) - (vSlack + canvasHeight))))
        let finalSize = CGSize(width: finalWidth, height: canvasHeight + extraTop + extraBottom)

        let cropRect = CGRect(
            x: 0,
            y: ((vSlack - extraTop) * scale).rounded(),
            width: min(CGFloat(probeCG.width), (finalWidth * scale).rounded()),
            height: (finalSize.height * scale).rounded()
        )
        guard cropRect.width > 0, cropRect.height > 0, let croppedCG = probeCG.cropping(to: cropRect) else {
            return nil
        }

        let finalRep = NSBitmapImageRep(cgImage: croppedCG)
        finalRep.size = finalSize
        let image = NSImage(size: finalSize)
        image.addRepresentation(finalRep)

        // Baseline from the image's bottom edge: the box's depth (+ the whole-point rounding of the
        // canvas, which sits below the box) + whatever ink hangs below the canvas.
        let baselineOffset = renderer.depth + (canvasHeight - exactHeight) + extraBottom
        return CacheEntry(image: image, size: finalSize, baselineOffset: baselineOffset)
    }

    /// Edges (in points, y from the top) of the non-transparent ink, or `nil` if empty.
    private static func inkBounds(
        _ image: CGImage, sizeInPoints: CGSize
    ) -> (right: CGFloat, top: CGFloat, bottom: CGFloat)? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0, sizeInPoints.width > 0, sizeInPoints.height > 0 else { return nil }

        let bytesPerRow = w * 4
        var data = [UInt8](repeating: 0, count: bytesPerRow * h)
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &data, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: bytesPerRow, space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Rows are stored top first. Scan each from the right, stopping once we pass the running
        // max; a row with any ink at all also bounds top/bottom.
        var maxX = -1, minY = -1, maxY = -1
        for y in 0..<h {
            let row = y * bytesPerRow
            var x = w - 1
            var rowHasInk = false
            while x >= 0 {
                if data[row + x * 4 + 3] > 10 {
                    rowHasInk = true
                    if x > maxX { maxX = x }
                    break
                }
                x -= 1
            }
            if rowHasInk {
                if minY < 0 { minY = y }
                maxY = y
            }
        }
        guard maxX >= 0 else { return nil }

        let sx = sizeInPoints.width / CGFloat(w)
        let sy = sizeInPoints.height / CGFloat(h)
        return ((CGFloat(maxX) + 1) * sx, CGFloat(minY) * sy, (CGFloat(maxY) + 1) * sy)
    }
}
