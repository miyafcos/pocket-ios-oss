import Foundation
import CoreGraphics
import CoreText

struct DeskRGBA: Equatable, Sendable {
    var red: Double
    var green: Double
    var blue: Double
    var alpha: Double = 1
    static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    var cgColor: CGColor {
        CGColor(colorSpace: Self.colorSpace, components: [CGFloat(red), CGFloat(green), CGFloat(blue), CGFloat(alpha)])!
    }
    static func hex(_ value: String, fallback: String = "#1e1e1e") -> Self {
        let raw = value.hasPrefix("#") ? String(value.dropFirst()) : value
        guard raw.count == 6, let number = UInt32(raw, radix: 16) else {
            return hex(fallback, fallback: "#1e1e1e")
        }
        return Self(red: Double((number >> 16) & 255) / 255,
                    green: Double((number >> 8) & 255) / 255, blue: Double(number & 255) / 255)
    }
}

enum DeskTerminalColors {
    static let ansi = ["#000000", "#cd0000", "#00cd00", "#cdcd00", "#0000ee", "#cd00cd", "#00cdcd", "#e5e5e5",
                       "#7f7f7f", "#ff0000", "#00ff00", "#ffff00", "#5c5cff", "#ff00ff", "#00ffff", "#ffffff"]
    static func color(_ value: DeskColor?, default defaultColor: String, theme: DeskTheme) -> DeskRGBA {
        guard let value else { return .hex(defaultColor) }
        switch value {
        case .rgb(let rgb): return .hex(rgb, fallback: defaultColor)
        case .indexed(let index):
            guard (0...255).contains(index) else { return .hex(defaultColor) }
            if index < 16 { return .hex(theme.palette.indices.contains(index) ? theme.palette[index] : ansi[index]) }
            if index >= 232 {
                let channel = Double(8 + (index - 232) * 10) / 255
                return DeskRGBA(red: channel, green: channel, blue: channel)
            }
            let cube = index - 16
            let levels: [Double] = [0, 95, 135, 175, 215, 255]
            return DeskRGBA(red: levels[cube / 36] / 255, green: levels[(cube / 6) % 6] / 255, blue: levels[cube % 6] / 255)
        }
    }
    static func attributes(_ run: DeskRun, theme: DeskTheme) -> (foreground: DeskRGBA, background: DeskRGBA) {
        var fg = color(run.fg, default: theme.foreground, theme: theme)
        var bg = color(run.bg, default: theme.background, theme: theme)
        if run.flags & 16 != 0 { swap(&fg, &bg) }
        if run.flags & 8 != 0 { fg.alpha = 0.5 }
        return (fg, bg)
    }
}

struct DeskRenderKey: Hashable, Sendable {
    var tabID: String
    var revision: String
    var width: Int
    var height: Int
    var scale: Double
    var zoom: Bool

    init(screen: DeskSnapshot, size: CGSize, scale: CGFloat, zoom: Bool) {
        tabID = screen.tabId; revision = screen.rev
        width = max(1, Int(ceil(size.width * scale))); height = max(1, Int(ceil(size.height * scale)))
        self.scale = Double(scale); self.zoom = zoom
    }
}
struct DeskRaster: Sendable {
    let image: CGImage
    let renderMilliseconds: Double
}

/// All Core Text layout and bitmap work runs on this actor's pool executor.
/// One image per revision/size is reused across clock and activity updates.
actor DeskTerminalRenderer {
    private var cache: [DeskRenderKey: DeskRaster] = [:]
    private var order: [DeskRenderKey] = []
    private var bytes = 0
    private var renderedCount = 0
    private var cacheHits = 0
    private var mainThreadRenders = 0

    func removeAll() { cache.removeAll(); order.removeAll(); bytes = 0 }
    func statistics() -> (renders: Int, hits: Int, bytes: Int, mainThreadRenders: Int) { (renderedCount, cacheHits, bytes, mainThreadRenders) }
    func image(_ screen: DeskSnapshot, size: CGSize, scale: CGFloat, zoom: Bool = false) -> DeskRaster? {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              scale.isFinite, scale > 0 else { return nil }
        let key = DeskRenderKey(screen: screen, size: size, scale: scale, zoom: zoom)
        if let saved = cache[key] { cacheHits += 1; return saved }
        if Thread.isMainThread { mainThreadRenders += 1 }
        let start = ContinuousClock.now
        // Bound a single bitmap without reducing its terminal coordinate space.
        guard key.width <= 16_384, key.height <= 32_768,
              key.width * key.height <= 16_000_000,
              let context = CGContext(data: nil, width: key.width, height: key.height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: DeskRGBA.colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let logical = CGSize(width: CGFloat(key.width) / scale, height: CGFloat(key.height) / scale)
        context.scaleBy(x: scale, y: scale)
        let theme = screen.theme ?? .fallback
        context.setFillColor(DeskRGBA.hex(theme.background).cgColor)
        context.fill(CGRect(origin: .zero, size: logical))
        switch screen.lines {
        case .cells(let lines):
            drawCells(screen, lines: lines, size: logical, context: context, theme: theme, zoom: zoom)
        case .text(let lines):
            drawText(lines, size: logical, context: context, theme: theme, fontSize: zoom ? 11 : 5.5)
        default: break
        }
        guard let image = context.makeImage() else { return nil }
        let elapsed = start.duration(to: .now)
        let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        let result = DeskRaster(image: image, renderMilliseconds: ms)
        renderedCount += 1
        let cost = image.bytesPerRow * image.height
        while !order.isEmpty && (bytes + cost > 64 * 1024 * 1024 || order.count >= 32) {
            let old = order.removeFirst()
            if let value = cache.removeValue(forKey: old) { bytes -= value.image.bytesPerRow * value.image.height }
        }
        cache[key] = result; order.append(key); bytes += cost
        return result
    }

    /// Keep long zoom scrollback in bounded images, laid out away from the UI.
    func zoomTiles(_ screen: DeskSnapshot, width: CGFloat, scale: CGFloat = 1) -> [DeskSnapshot] {
        guard screen.kind != "none", screen.lines != nil,
              width.isFinite, width > 0, scale.isFinite, scale > 0 else { return [] }
        var source = screen
        if case .text(let lines) = screen.lines {
            let string = NSAttributedString(string: lines.joined(separator: "\n"), attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Menlo" as CFString, 11, nil)
            ])
            let typesetter = CTTypesetterCreateWithAttributedString(string as CFAttributedString)
            var wrapped: [String] = []
            var offset = 0
            let text = string.string as NSString
            while offset < string.length {
                let count = max(1, CTTypesetterSuggestLineBreak(typesetter, offset, Double(max(1, width))))
                wrapped.append(text.substring(with: NSRange(location: offset, length: count))
                    .trimmingCharacters(in: .newlines))
                offset += count
            }
            source.lines = .text(wrapped)
        }
        let count: Int
        switch source.lines {
        case .cells(let lines): count = lines.count
        case .text(let lines): count = lines.count
        default: return []
        }
        let tileWidth = Self.zoomSize(source, width: width).width
        let rasterScale = Self.zoomScale(size: CGSize(width: tileWidth, height: 13.2), scale: scale)
        let pixelWidth = max(1, Int(ceil(tileWidth * rasterScale)))
        let pixelHeight = min(32_768, 16_000_000 / pixelWidth)
        var tileRows = min(48, max(1, Int(floor(CGFloat(pixelHeight) / (13.2 * rasterScale)))))
        while tileRows > 1 && ceil(CGFloat(tileRows) * 13.2 * rasterScale) > CGFloat(pixelHeight) { tileRows -= 1 }
        return stride(from: 0, to: count, by: tileRows).map { start in
            let end = min(count, start + tileRows)
            var tile = source
            tile.rev += "-tile-\(start)"
            tile.rows = end - start; tile.scrollbackLines = 0
            switch source.lines {
            case .cells(let lines): tile.lines = .cells(Array(lines[start..<end]))
            case .text(let lines): tile.lines = .text(Array(lines[start..<end]))
            default: break
            }
            if var cursor = source.cursor {
                cursor.row += (source.scrollbackLines ?? 0) - start
                cursor.visible = cursor.visible && cursor.row >= 0 && cursor.row < end - start
                tile.cursor = cursor
            }
            return tile
        }
    }

    static func cellRect(col: Int, row: Int, width: Int, cell: CGSize) -> CGRect {
        CGRect(x: CGFloat(col) * cell.width, y: CGFloat(row) * cell.height,
               width: CGFloat(width) * cell.width, height: cell.height)
    }
    static func cursorRect(_ screen: DeskSnapshot, cell: CGSize) -> CGRect? {
        guard let cursor = screen.cursor, cursor.visible, cursor.col >= 0, cursor.row >= 0,
              cursor.col < (screen.cols ?? 0), cursor.row < (screen.rows ?? 0) else { return nil }
        return cellRect(col: cursor.col, row: cursor.row + (screen.scrollbackLines ?? 0), width: 1, cell: cell)
    }
    static func zoomSize(_ screen: DeskSnapshot, width: CGFloat) -> CGSize {
        if case .cells(let lines) = screen.lines {
            return CGSize(width: max(width, CGFloat(max(1, screen.cols ?? 1)) * 6.6),
                          height: max(13.2, CGFloat(lines.count) * 13.2))
        }
        if case .text(let lines) = screen.lines {
            let columns = max(1, Int(width / 6.6))
            let count = lines.reduce(0) { $0 + max(1, Int(ceil(Double($1.count) / Double(columns)))) }
            return CGSize(width: width, height: max(13.2, CGFloat(count) * 13.2))
        }
        return CGSize(width: width, height: 80)
    }

    /// Keep logical terminal coordinates while reducing only bitmap density.
    static func zoomScale(size: CGSize, scale: CGFloat) -> CGFloat {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0,
              scale.isFinite, scale > 0 else { return scale }
        var result = min(scale, 16_384 / size.width, 32_768 / size.height)
        // ceil, including its rounding at a boundary, must match DeskRenderKey.
        while ceil(size.width * result) > 16_384 { result = result.nextDown }
        let pixelWidth = max(1, Int(ceil(size.width * result)))
        let pixelHeight = min(32_768, 16_000_000 / pixelWidth)
        result = min(result, CGFloat(pixelHeight) / size.height)
        while ceil(size.height * result) > CGFloat(pixelHeight) { result = result.nextDown }
        return result
    }

    private func drawCells(_ screen: DeskSnapshot, lines: [[DeskRun]], size: CGSize,
                           context: CGContext, theme: DeskTheme, zoom: Bool) {
        let cols = max(1, screen.cols ?? 1)
        let rows = max(1, zoom ? lines.count : (screen.rows ?? lines.count))
        let cell = CGSize(width: zoom ? 6.6 : size.width / CGFloat(cols), height: zoom ? 13.2 : size.height / CGFloat(rows))
        let fontSize = zoom ? 11 : min(cell.width / 0.6, cell.height / 1.2)
        let offset = zoom ? 0 : max(0, screen.scrollbackLines ?? 0)
        var fonts: [Int: CTFont] = [:]
        for (index, line) in lines.enumerated() where index >= offset && index < offset + rows {
            for run in line {
                let attributes = DeskTerminalColors.attributes(run, theme: theme)
                let traits = run.flags & 3
                let font: CTFont
                if let saved = fonts[traits] { font = saved }
                else {
                    let base = CTFontCreateWithName("Menlo" as CFString, fontSize, nil)
                    var symbolic: CTFontSymbolicTraits = []
                    if traits & 1 != 0 { symbolic.insert(.boldTrait) }
                    if traits & 2 != 0 { symbolic.insert(.italicTrait) }
                    font = CTFontCreateCopyWithSymbolicTraits(base, 0, nil, symbolic, symbolic) ?? base
                    fonts[traits] = font
                }
                for (characterIndex, character) in run.text.enumerated() {
                    let col = run.col + characterIndex * run.width
                    guard col < cols else { break }
                    let rect = Self.cellRect(col: col, row: index - offset, width: run.width, cell: cell)
                    fill(rect, color: attributes.background, in: context, height: size.height)
                    let string = NSAttributedString(string: String(character), attributes: [
                        NSAttributedString.Key(kCTFontAttributeName as String): font,
                        NSAttributedString.Key(kCTForegroundColorAttributeName as String): attributes.foreground.cgColor
                    ])
                    draw(CTLineCreateWithAttributedString(string as CFAttributedString), in: rect, context: context, height: size.height)
                    if run.flags & 4 != 0 {
                        fill(CGRect(x: rect.minX, y: rect.maxY - max(0.5, fontSize / 12), width: rect.width,
                                    height: max(0.5, fontSize / 12)), color: attributes.foreground, in: context, height: size.height)
                    }
                    if run.flags & 32 != 0 {
                        fill(CGRect(x: rect.minX, y: rect.midY, width: rect.width, height: max(0.5, fontSize / 12)),
                             color: attributes.foreground, in: context, height: size.height)
                    }
                }
            }
        }
        if var rect = Self.cursorRect(screen, cell: cell) {
            rect.origin.y -= CGFloat(offset) * cell.height
            var color = DeskRGBA.hex(theme.cursor); color.alpha = 0.55
            fill(rect, color: color, in: context, height: size.height)
        }
    }

    private func drawText(_ lines: [String], size: CGSize, context: CGContext, theme: DeskTheme, fontSize: CGFloat) {
        let string = NSAttributedString(string: lines.joined(separator: "\n"), attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName("Menlo" as CFString, fontSize, nil),
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): DeskRGBA.hex(theme.foreground).cgColor
        ])
        let typesetter = CTTypesetterCreateWithAttributedString(string as CFAttributedString)
        var ranges: [CFRange] = []
        var offset = 0
        while offset < string.length {
            let count = max(1, CTTypesetterSuggestLineBreak(typesetter, offset, Double(size.width)))
            ranges.append(CFRange(location: offset, length: count)); offset += count
        }
        let cellHeight = fontSize * 1.2
        let visible = ranges.suffix(max(1, Int(size.height / cellHeight)))
        let top = max(0, size.height - CGFloat(visible.count) * cellHeight)
        for (index, range) in visible.enumerated() {
            let rect = CGRect(x: 0, y: top + CGFloat(index) * cellHeight, width: size.width, height: cellHeight)
            draw(CTTypesetterCreateLine(typesetter, range), in: rect, context: context, height: size.height)
        }
    }
    private func fill(_ rect: CGRect, color: DeskRGBA, in context: CGContext, height: CGFloat) {
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height))
    }
    private func draw(_ line: CTLine, in rect: CGRect, context: CGContext, height: CGFloat) {
        var ascent: CGFloat = 0, descent: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, nil))
        context.saveGState()
        context.clip(to: CGRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height))
        context.textMatrix = .identity
        let xScale = width > rect.width ? rect.width / width : 1
        context.translateBy(x: rect.minX, y: height - rect.minY - (rect.height - ascent - descent) / 2 - ascent)
        context.scaleBy(x: xScale, y: 1)
        context.textPosition = .zero
        CTLineDraw(line, context)
        context.restoreGState()
    }
}
