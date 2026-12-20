import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Zoom Region

/// Result of a high-resolution normalized sub-region zoom crop.
struct ZoomRegion: Sendable {
    let imageData: Data
    let mimeType: String
    /// Actual cropped region in parent normalized coordinates (`0...1000`, top-left origin).
    let parentNormRect: CGRect
    let centerNormX: Int
    let centerNormY: Int
    let span: Int
    let pixelWidth: Int
    let pixelHeight: Int

    /// Effective magnification relative to the parent frame.
    var zoomFactor: Double {
        let maxSpan = max(1.0, max(Double(parentNormRect.width), Double(parentNormRect.height)))
        return 1000.0 / maxSpan
    }

    /// Translates a `0...1000` coordinate inside this zoomed crop back to parent `0...1000` coordinates.
    func mapToParent(localX: Int, localY: Int) -> (Int, Int) {
        let fx = Double(min(1000, max(0, localX))) / 1000.0
        let fy = Double(min(1000, max(0, localY))) / 1000.0
        let px = Int((Double(parentNormRect.minX) + Double(parentNormRect.width) * fx).rounded())
        let py = Int((Double(parentNormRect.minY) + Double(parentNormRect.height) * fy).rounded())
        return (min(1000, max(0, px)), min(1000, max(0, py)))
    }

    /// Translates a `0...1000` bounding box inside this zoomed crop back to parent `0...1000` coordinates.
    func mapRectToParent(localX: Int, localY: Int, localW: Int, localH: Int) -> (x: Int, y: Int, w: Int, h: Int) {
        let topLeft = mapToParent(localX: localX, localY: localY)
        let bottomRight = mapToParent(localX: localX + max(0, localW), localY: localY + max(0, localH))
        return (
            x: topLeft.0,
            y: topLeft.1,
            w: max(1, bottomRight.0 - topLeft.0),
            h: max(1, bottomRight.1 - topLeft.1)
        )
    }
}

// MARK: - Visual Grounding

/// Offscreen Set-of-Mark (SoM) overlay renderer and high-res zoom crop engine.
/// Rendered images are sent exclusively to the vision model and never displayed to the user.
enum VisualGrounding {
    private static let sRGBColorSpace: CGColorSpace =
        CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

    // MARK: Public API

    /// Renders clean numbered Set-of-Mark badges and faint `0..1000` top/left edge tick rulers
    /// onto an offscreen copy of `image`, then encodes as JPEG (`0.76`) with PNG fallback.
    ///
    /// - Parameters:
    ///   - image: Captured window or screen `CGImage`.
    ///   - bounds: Logical CG window/screen bounds corresponding to `image` (used for HiDPI scale tuning; `.zero` allowed).
    ///   - points: Array of `[id, normX, normY]` triples where `normX` and `normY` are in `0...1000` (top-left origin).
    ///   - roles: Optional short role strings (e.g. `"btn"`, `"input"`, `"link"`) parallel to `points` for high-contrast color coding.
    static func renderSetOfMark(
        image: CGImage,
        bounds: CGRect = .zero,
        points: [[Int]],
        roles: [String] = []
    ) throws -> (data: Data, mimeType: String) {
        let annotated = try renderSetOfMarkImage(image: image, bounds: bounds, points: points, roles: roles)
        return try encodeImage(annotated, jpegQuality: 0.76)
    }

    /// Renders Set-of-Mark badges and edge rulers onto a new offscreen `CGImage`.
    static func renderSetOfMarkImage(
        image: CGImage,
        bounds: CGRect = .zero,
        points: [[Int]],
        roles: [String] = []
    ) throws -> CGImage {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { throw Problem("无法渲染空截图") }

        let ctx = try makeOpaqueRGBAContext(width: width, height: height)
        let canvasW = CGFloat(width)
        let canvasH = CGFloat(height)

        // Draw base image right-side up in Quartz coordinates.
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: canvasW, height: canvasH))

        let scale = visualScale(imageWidth: canvasW, imageHeight: canvasH, bounds: bounds)

        // 1. Faint 100-unit edge tick rulers (0..1000) along top and left borders.
        let rulerAvoidRects = drawEdgeRulers(
            in: ctx,
            canvasWidth: canvasW,
            canvasHeight: canvasH,
            scale: scale,
            includeQuarterTicks: false
        )

        // 2. Parse valid points into top-left pixel space.
        struct MarkItem {
            let id: Int
            let anchor: CGPoint
            let role: String
        }

        var items = [MarkItem]()
        items.reserveCapacity(points.count)
        for (idx, pt) in points.enumerated() {
            guard pt.count >= 3 else { continue }
            let id = pt[0]
            let nx = min(1000, max(0, pt[1]))
            let ny = min(1000, max(0, pt[2]))
            let px = (CGFloat(nx) / 1000.0) * canvasW
            let py = (CGFloat(ny) / 1000.0) * canvasH
            let role: String
            if idx < roles.count {
                role = roles[idx]
            } else if id >= 0 && id < roles.count {
                role = roles[id]
            } else {
                role = ""
            }
            items.append(MarkItem(id: id, anchor: CGPoint(x: px, y: py), role: role))
        }

        guard !items.isEmpty else {
            guard let output = ctx.makeImage() else { throw Problem("生成标注图像失败") }
            return output
        }

        // 3. Layout collision-avoiding pill rects in top-left pixel coordinates.
        let fontSize = (10.5 * scale).rounded()
        let badgeFont = makeBoldFont(size: fontSize)
        let pillHeight = ceil(fontSize + 5.0 * scale)
        let hPad = ceil(4.5 * scale)
        let anchorRadius = max(2.2, 2.6 * scale)

        let anchorBoxes: [CGRect] = items.map { item in
            let r = anchorRadius + 2.0 * scale
            return CGRect(x: item.anchor.x - r, y: item.anchor.y - r, width: r * 2, height: r * 2)
        }

        struct PlannedBadge {
            let item: MarkItem
            let label: String
            let pillRectTopLeft: CGRect
            let fillColor: CGColor
        }

        var planned = [PlannedBadge]()
        planned.reserveCapacity(items.count)
        var placedRects = [CGRect]()
        placedRects.reserveCapacity(items.count)

        let whiteColor = rgba(1, 1, 1, 1)
        for (idx, item) in items.enumerated() {
            let label = String(item.id)
            let textWidth = measureLineWidth(text: label, font: badgeFont, color: whiteColor)
            let pillWidth = max(pillHeight, ceil(textWidth + hPad * 2))
            let rect = chooseBadgeRect(
                anchor: item.anchor,
                badgeSize: CGSize(width: pillWidth, height: pillHeight),
                anchorRadius: anchorRadius,
                scale: scale,
                canvasWidth: canvasW,
                canvasHeight: canvasH,
                placedRects: placedRects,
                rulerRects: rulerAvoidRects,
                allAnchorBoxes: anchorBoxes,
                selfIndex: idx
            )
            placedRects.append(rect)
            planned.append(PlannedBadge(
                item: item,
                label: label,
                pillRectTopLeft: rect,
                fillColor: badgeColor(forRole: item.role)
            ))
        }

        // 4. Draw subtle connector stems underneath anchors and pills.
        for badge in planned {
            drawConnectorStem(
                in: ctx,
                anchorTopLeft: badge.item.anchor,
                pillRectTopLeft: badge.pillRectTopLeft,
                anchorRadius: anchorRadius,
                scale: scale,
                canvasHeight: canvasH
            )
        }

        // 5. Draw exact target anchor dots.
        for badge in planned {
            drawAnchorDot(
                in: ctx,
                anchorTopLeft: badge.item.anchor,
                radius: anchorRadius,
                fillColor: badge.fillColor,
                scale: scale,
                canvasHeight: canvasH
            )
        }

        // 6. Draw high-contrast numbered pill badges on top.
        for badge in planned {
            drawPillBadge(
                in: ctx,
                rectTopLeft: badge.pillRectTopLeft,
                text: badge.label,
                font: badgeFont,
                fillColor: badge.fillColor,
                scale: scale,
                canvasHeight: canvasH
            )
        }

        guard let output = ctx.makeImage() else { throw Problem("生成标注图像失败") }
        return output
    }

    /// Crops a normalized sub-region centered near `(normX, normY)` with normalized width/height `span`
    /// (e.g. `span = 260` yields ~3.8x zoom), upscales cleanly when needed, renders fine local `0..1000`
    /// coordinate ticks, encodes as JPEG with PNG fallback, and returns a `ZoomRegion` mapper.
    static func cropRegion(
        image: CGImage,
        normX: Int,
        normY: Int,
        span: Int = 260,
        jpegQuality: CGFloat = 0.80
    ) throws -> ZoomRegion {
        let imgW = image.width
        let imgH = image.height
        guard imgW > 0, imgH > 0 else { throw Problem("无法裁剪空截图") }

        let clampedX = min(1000, max(0, normX))
        let clampedY = min(1000, max(0, normY))
        let clampedSpan = min(1000, max(60, span))

        let halfSpan = Double(clampedSpan) / 2.0
        var normMinX = Double(clampedX) - halfSpan
        var normMinY = Double(clampedY) - halfSpan
        normMinX = min(1000.0 - Double(clampedSpan), max(0.0, normMinX))
        normMinY = min(1000.0 - Double(clampedSpan), max(0.0, normMinY))

        let pxMinX = max(0, min(imgW - 1, Int((normMinX / 1000.0 * Double(imgW)).rounded(.down))))
        let pxMinY = max(0, min(imgH - 1, Int((normMinY / 1000.0 * Double(imgH)).rounded(.down))))
        let pxMaxX = max(pxMinX + 1, min(imgW, Int(((normMinX + Double(clampedSpan)) / 1000.0 * Double(imgW)).rounded(.up))))
        let pxMaxY = max(pxMinY + 1, min(imgH, Int(((normMinY + Double(clampedSpan)) / 1000.0 * Double(imgH)).rounded(.up))))

        let cropRect = CGRect(
            x: pxMinX,
            y: pxMinY,
            width: pxMaxX - pxMinX,
            height: pxMaxY - pxMinY
        )
        guard let cropped = image.cropping(to: cropRect) else {
            throw Problem("局部区域裁剪失败")
        }

        // Compute exact parent normalized rect from actual integer pixel bounds to prevent rounding drift.
        let parentNormRect = CGRect(
            x: Double(pxMinX) / Double(imgW) * 1000.0,
            y: Double(pxMinY) / Double(imgH) * 1000.0,
            width: Double(cropRect.width) / Double(imgW) * 1000.0,
            height: Double(cropRect.height) / Double(imgH) * 1000.0
        )

        // Upscale small crops smoothly so fine local ticks and small controls stay legible to vision models.
        let cropLongest = max(CGFloat(cropped.width), CGFloat(cropped.height))
        let targetLongest: CGFloat = 840.0
        let upscale = cropLongest < targetLongest ? min(3.0, targetLongest / max(1.0, cropLongest)) : 1.0
        let outW = max(1, Int((CGFloat(cropped.width) * upscale).rounded()))
        let outH = max(1, Int((CGFloat(cropped.height) * upscale).rounded()))

        let ctx = try makeOpaqueRGBAContext(width: outW, height: outH)
        let canvasW = CGFloat(outW)
        let canvasH = CGFloat(outH)

        ctx.interpolationQuality = .high
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: canvasW, height: canvasH))

        let scale = min(1.25, max(0.85, max(canvasW, canvasH) / 960.0))
        _ = drawEdgeRulers(
            in: ctx,
            canvasWidth: canvasW,
            canvasHeight: canvasH,
            scale: scale,
            includeQuarterTicks: true
        )
        drawCenterReticle(in: ctx, canvasWidth: canvasW, canvasHeight: canvasH, scale: scale)

        guard let rendered = ctx.makeImage() else { throw Problem("生成局部放大图失败") }
        let (data, mime) = try encodeImage(rendered, jpegQuality: jpegQuality)

        return ZoomRegion(
            imageData: data,
            mimeType: mime,
            parentNormRect: parentNormRect,
            centerNormX: clampedX,
            centerNormY: clampedY,
            span: clampedSpan,
            pixelWidth: outW,
            pixelHeight: outH
        )
    }

    /// Encodes a `CGImage` to JPEG at `jpegQuality` with automatic PNG fallback.
    static func encodeImage(_ cgImage: CGImage, jpegQuality: CGFloat = 0.76) throws -> (data: Data, mimeType: String) {
        let quality = min(1.0, max(0.1, jpegQuality))
        let jpegOptions: CFDictionary = [
            kCGImageDestinationLossyCompressionQuality: quality
        ] as CFDictionary
        if let jpeg = encodeCGImage(cgImage, typeIdentifier: UTType.jpeg.identifier as CFString, options: jpegOptions) {
            return (jpeg, "image/jpeg")
        }
        if let png = encodeCGImage(cgImage, typeIdentifier: UTType.png.identifier as CFString, options: nil) {
            return (png, "image/png")
        }
        throw Problem("截图编码失败")
    }

    // MARK: Private Rendering Helpers

    private static func makeOpaqueRGBAContext(width: Int, height: Int) throws -> CGContext {
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: sRGBColorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw Problem("无法创建离屏绘图上下文")
        }
        ctx.setShouldAntialias(true)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldSmoothFonts(true)
        return ctx
    }

    private static func encodeCGImage(_ image: CGImage, typeIdentifier: CFString, options: CFDictionary?) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, typeIdentifier, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return data as Data
    }

    private static func visualScale(imageWidth: CGFloat, imageHeight: CGFloat, bounds: CGRect) -> CGFloat {
        let longest = max(imageWidth, imageHeight)
        var scale = longest / 1280.0
        if bounds.width > 10 && bounds.height > 10 {
            let density = imageWidth / bounds.width
            // Slightly boost readability on 2x Retina window captures without oversized pills.
            scale = max(scale, density * 0.62)
        }
        return min(1.35, max(0.78, scale))
    }

    private static func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat) -> CGColor {
        CGColor(colorSpace: sRGBColorSpace, components: [r, g, b, a]) ?? CGColor(red: r, green: g, blue: b, alpha: a)
    }

    private static func badgeColor(forRole role: String) -> CGColor {
        switch role.lowercased() {
        case "input", "text", "search", "combo":
            return rgba(0.11, 0.31, 0.85, 0.94) // Cobalt Blue
        case "link":
            return rgba(0.06, 0.46, 0.43, 0.94) // Deep Teal
        case "tab", "menu", "item", "pop":
            return rgba(0.43, 0.16, 0.85, 0.94) // Vivid Violet
        case "chk", "radio", "slider", "fold":
            return rgba(0.76, 0.25, 0.05, 0.94) // Warm Burnt Orange
        default:
            return rgba(0.86, 0.15, 0.15, 0.94) // High-Contrast Crimson
        }
    }

    private static func makeBoldFont(size: CGFloat) -> CTFont {
        let base = CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("Helvetica-Bold" as CFString, size, nil)
        return CTFontCreateCopyWithSymbolicTraits(base, size, nil, .boldTrait, .boldTrait) ?? base
    }

    private static func makeRulerFont(size: CGFloat) -> CTFont {
        let base = CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        return CTFontCreateCopyWithSymbolicTraits(base, size, nil, .boldTrait, .boldTrait) ?? base
    }

    private static func measureLineWidth(text: String, font: CTFont, color: CGColor) -> CGFloat {
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color
        ]
        let attrStr = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrStr)
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        return max(CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)), bounds.width)
    }

    private static func drawCenteredText(
        in ctx: CGContext,
        text: String,
        font: CTFont,
        color: CGColor,
        quartzRect: CGRect
    ) {
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color
        ]
        let attrStr = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrStr)
        let glyphBounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)

        ctx.saveGState()
        ctx.textMatrix = .identity
        let tx = quartzRect.midX - glyphBounds.midX
        let ty = quartzRect.midY - glyphBounds.midY
        ctx.textPosition = CGPoint(x: tx, y: ty)
        CTLineDraw(line, ctx)
        ctx.restoreGState()
    }

    private static func toQuartzRect(_ topLeftRect: CGRect, canvasHeight: CGFloat) -> CGRect {
        CGRect(
            x: topLeftRect.minX,
            y: canvasHeight - topLeftRect.maxY,
            width: topLeftRect.width,
            height: topLeftRect.height
        )
    }

    private static func toQuartzPoint(_ topLeftPoint: CGPoint, canvasHeight: CGFloat) -> CGPoint {
        CGPoint(x: topLeftPoint.x, y: canvasHeight - topLeftPoint.y)
    }

    /// Draws faint `0..1000` edge tick rulers along the top and left borders.
    /// Returns top-left exclusion rects covering the ruler strips so badges avoid them when possible.
    private static func drawEdgeRulers(
        in ctx: CGContext,
        canvasWidth: CGFloat,
        canvasHeight: CGFloat,
        scale: CGFloat,
        includeQuarterTicks: Bool
    ) -> [CGRect] {
        let fontSize = (8.5 * scale).rounded()
        let font = makeRulerFont(size: fontSize)
        let majorLen = 8.0 * scale
        let minorLen = 4.5 * scale
        let microLen = 2.5 * scale
        let labelH = ceil(fontSize + 3.0 * scale)

        let darkBacking = rgba(0.05, 0.06, 0.09, 0.44)
        let majorLineDark = rgba(0.0, 0.0, 0.0, 0.42)
        let majorLineLight = rgba(1.0, 1.0, 1.0, 0.68)
        let minorLineLight = rgba(1.0, 1.0, 1.0, 0.42)
        let labelTextColor = rgba(1.0, 1.0, 1.0, 0.86)

        ctx.saveGState()

        // Subtle translucent edge strips so ticks remain legible on both bright and dark UIs.
        let topStripHeight = majorLen + labelH + 2.0 * scale
        let leftStripWidth = ceil(26.0 * scale)

        ctx.setFillColor(rgba(0.04, 0.05, 0.08, 0.22))
        ctx.fill(toQuartzRect(CGRect(x: 0, y: 0, width: canvasWidth, height: majorLen + 2), canvasHeight: canvasHeight))
        ctx.fill(toQuartzRect(CGRect(x: 0, y: 0, width: majorLen + 2, height: canvasHeight), canvasHeight: canvasHeight))

        let step = includeQuarterTicks ? 25 : 50
        for value in stride(from: step, through: 1000 - step, by: step) {
            let isMajor = (value % 100 == 0)
            let isMinor = (value % 50 == 0)
            let tickLen = isMajor ? majorLen : (isMinor ? minorLen : microLen)
            let frac = CGFloat(value) / 1000.0

            // Top border tick
            let x = (frac * canvasWidth).rounded() + 0.5
            let topStart = toQuartzPoint(CGPoint(x: x, y: 0), canvasHeight: canvasHeight)
            let topEnd = toQuartzPoint(CGPoint(x: x, y: tickLen), canvasHeight: canvasHeight)
            drawDualContrastLine(
                in: ctx,
                from: topStart,
                to: topEnd,
                width: isMajor ? 1.2 * scale : 0.9 * scale,
                darkColor: majorLineDark,
                lightColor: isMajor ? majorLineLight : minorLineLight
            )

            // Left border tick
            let y = (frac * canvasHeight).rounded() + 0.5
            let leftStart = toQuartzPoint(CGPoint(x: 0, y: y), canvasHeight: canvasHeight)
            let leftEnd = toQuartzPoint(CGPoint(x: tickLen, y: y), canvasHeight: canvasHeight)
            drawDualContrastLine(
                in: ctx,
                from: leftStart,
                to: leftEnd,
                width: isMajor ? 1.2 * scale : 0.9 * scale,
                darkColor: majorLineDark,
                lightColor: isMajor ? majorLineLight : minorLineLight
            )

            if isMajor {
                let text = String(value)
                let textW = ceil(measureLineWidth(text: text, font: font, color: labelTextColor) + 5.0 * scale)

                // Top label pill
                let topLabelRect = CGRect(
                    x: min(canvasWidth - textW - 2, max(leftStripWidth + 2, x - textW / 2)),
                    y: majorLen + 1.0 * scale,
                    width: textW,
                    height: labelH
                )
                drawRulerLabel(in: ctx, rectTopLeft: topLabelRect, text: text, font: font, bg: darkBacking, fg: labelTextColor, canvasHeight: canvasHeight)

                // Left label pill
                let leftLabelRect = CGRect(
                    x: majorLen + 1.0 * scale,
                    y: min(canvasHeight - labelH - 2, max(topStripHeight + 2, y - labelH / 2)),
                    width: textW,
                    height: labelH
                )
                drawRulerLabel(in: ctx, rectTopLeft: leftLabelRect, text: text, font: font, bg: darkBacking, fg: labelTextColor, canvasHeight: canvasHeight)
            }
        }

        ctx.restoreGState()

        return [
            CGRect(x: 0, y: 0, width: canvasWidth, height: topStripHeight),
            CGRect(x: 0, y: 0, width: leftStripWidth, height: canvasHeight)
        ]
    }

    private static func drawRulerLabel(
        in ctx: CGContext,
        rectTopLeft: CGRect,
        text: String,
        font: CTFont,
        bg: CGColor,
        fg: CGColor,
        canvasHeight: CGFloat
    ) {
        let qRect = toQuartzRect(rectTopLeft, canvasHeight: canvasHeight)
        let path = CGPath(roundedRect: qRect, cornerWidth: 3, cornerHeight: 3, transform: nil)
        ctx.setFillColor(bg)
        ctx.addPath(path)
        ctx.fillPath()
        drawCenteredText(in: ctx, text: text, font: font, color: fg, quartzRect: qRect)
    }

    private static func drawDualContrastLine(
        in ctx: CGContext,
        from: CGPoint,
        to: CGPoint,
        width: CGFloat,
        darkColor: CGColor,
        lightColor: CGColor
    ) {
        ctx.setLineCap(.butt)
        ctx.setStrokeColor(darkColor)
        ctx.setLineWidth(width + 1.2)
        ctx.move(to: from)
        ctx.addLine(to: to)
        ctx.strokePath()

        ctx.setStrokeColor(lightColor)
        ctx.setLineWidth(width)
        ctx.move(to: from)
        ctx.addLine(to: to)
        ctx.strokePath()
    }

    private static func drawCenterReticle(in ctx: CGContext, canvasWidth: CGFloat, canvasHeight: CGFloat, scale: CGFloat) {
        let cx = canvasWidth * 0.5
        let cy = canvasHeight * 0.5
        let gap = 7.0 * scale
        let arm = 10.0 * scale
        let dark = rgba(0, 0, 0, 0.35)
        let light = rgba(1, 1, 1, 0.55)
        let w = 1.0 * scale

        let segments: [(CGPoint, CGPoint)] = [
            (CGPoint(x: cx - gap - arm, y: cy), CGPoint(x: cx - gap, y: cy)),
            (CGPoint(x: cx + gap, y: cy), CGPoint(x: cx + gap + arm, y: cy)),
            (CGPoint(x: cx, y: cy - gap - arm), CGPoint(x: cx, y: cy - gap)),
            (CGPoint(x: cx, y: cy + gap), CGPoint(x: cx, y: cy + gap + arm))
        ]
        ctx.saveGState()
        for (a, b) in segments {
            drawDualContrastLine(
                in: ctx,
                from: toQuartzPoint(a, canvasHeight: canvasHeight),
                to: toQuartzPoint(b, canvasHeight: canvasHeight),
                width: w,
                darkColor: dark,
                lightColor: light
            )
        }
        ctx.restoreGState()
    }

    private static func chooseBadgeRect(
        anchor: CGPoint,
        badgeSize: CGSize,
        anchorRadius: CGFloat,
        scale: CGFloat,
        canvasWidth: CGFloat,
        canvasHeight: CGFloat,
        placedRects: [CGRect],
        rulerRects: [CGRect],
        allAnchorBoxes: [CGRect],
        selfIndex: Int
    ) -> CGRect {
        let bw = badgeSize.width
        let bh = badgeSize.height
        let gap = anchorRadius + 3.5 * scale
        let wideGap = anchorRadius + 6.5 * scale

        // Prefer offsets above/below the anchor centerline so button text remains uncovered.
        let candidates: [CGPoint] = [
            // Ring 1: tight offset around the anchor
            CGPoint(x: anchor.x - bw * 0.85, y: anchor.y - bh - gap),      // above-left
            CGPoint(x: anchor.x - bw * 0.50, y: anchor.y - bh - gap),      // above
            CGPoint(x: anchor.x - bw * 0.15, y: anchor.y - bh - gap),      // above-right
            CGPoint(x: anchor.x - bw * 0.85, y: anchor.y + gap),           // below-left
            CGPoint(x: anchor.x - bw * 0.50, y: anchor.y + gap),           // below
            CGPoint(x: anchor.x - bw * 0.15, y: anchor.y + gap),           // below-right
            CGPoint(x: anchor.x - bw - gap, y: anchor.y - bh * 0.5),       // left
            CGPoint(x: anchor.x + gap, y: anchor.y - bh * 0.5),            // right
            // Ring 2: expanded offsets for dense toolbars / tab strips
            CGPoint(x: anchor.x - bw - wideGap, y: anchor.y - bh - wideGap),
            CGPoint(x: anchor.x + wideGap, y: anchor.y - bh - wideGap),
            CGPoint(x: anchor.x - bw - wideGap, y: anchor.y + wideGap),
            CGPoint(x: anchor.x + wideGap, y: anchor.y + wideGap),
            CGPoint(x: anchor.x - bw * 0.5, y: anchor.y - bh * 2.0 - wideGap),
            CGPoint(x: anchor.x - bw * 0.5, y: anchor.y + bh + wideGap),
            CGPoint(x: anchor.x - bw * 1.8 - wideGap, y: anchor.y - bh * 0.5),
            CGPoint(x: anchor.x + bw * 0.8 + wideGap, y: anchor.y - bh * 0.5)
        ]

        let margin: CGFloat = 2.0
        let maxX = max(margin, canvasWidth - bw - margin)
        let maxY = max(margin, canvasHeight - bh - margin)
        let selfAnchorBox = allAnchorBoxes[selfIndex]

        var bestRect = CGRect(
            x: min(maxX, max(margin, candidates[0].x)),
            y: min(maxY, max(margin, candidates[0].y)),
            width: bw,
            height: bh
        )
        var bestPenalty = CGFloat.greatestFiniteMagnitude

        for origin in candidates {
            let clampedX = min(maxX, max(margin, origin.x))
            let clampedY = min(maxY, max(margin, origin.y))
            let cand = CGRect(x: clampedX, y: clampedY, width: bw, height: bh)
            let paddedCand = cand.insetBy(dx: -1.5, dy: -1.5)

            var penalty: CGFloat = 0

            // Strong penalty for overlapping any previously placed badge.
            for other in placedRects {
                let inter = paddedCand.intersection(other)
                if !inter.isNull {
                    penalty += inter.width * inter.height * 12.0
                }
            }

            // Moderate penalty for covering own anchor/button text center.
            let selfInter = cand.intersection(selfAnchorBox)
            if !selfInter.isNull {
                penalty += selfInter.width * selfInter.height * 4.5
            }

            // Penalty for covering other target anchor dots.
            for (idx, box) in allAnchorBoxes.enumerated() where idx != selfIndex {
                let inter = cand.intersection(box)
                if !inter.isNull {
                    penalty += inter.width * inter.height * 4.0
                }
            }

            // Soft penalty for overlapping top/left coordinate ruler strips.
            for rRect in rulerRects {
                let inter = cand.intersection(rRect)
                if !inter.isNull {
                    penalty += inter.width * inter.height * 1.8
                }
            }

            // Small distance tie-breaker keeps badge close to its target.
            let dist = hypot(cand.midX - anchor.x, cand.midY - anchor.y)
            penalty += dist * 0.08

            if penalty < bestPenalty {
                bestPenalty = penalty
                bestRect = cand
            }
        }

        return bestRect
    }

    private static func drawConnectorStem(
        in ctx: CGContext,
        anchorTopLeft: CGPoint,
        pillRectTopLeft: CGRect,
        anchorRadius: CGFloat,
        scale: CGFloat,
        canvasHeight: CGFloat
    ) {
        let clampedX = min(pillRectTopLeft.maxX, max(pillRectTopLeft.minX, anchorTopLeft.x))
        let clampedY = min(pillRectTopLeft.maxY, max(pillRectTopLeft.minY, anchorTopLeft.y))
        let edgePoint = CGPoint(x: clampedX, y: clampedY)
        let dist = hypot(edgePoint.x - anchorTopLeft.x, edgePoint.y - anchorTopLeft.y)
        guard dist > anchorRadius + 0.5 else { return }

        let qStart = toQuartzPoint(anchorTopLeft, canvasHeight: canvasHeight)
        let qEnd = toQuartzPoint(edgePoint, canvasHeight: canvasHeight)

        ctx.saveGState()
        drawDualContrastLine(
            in: ctx,
            from: qStart,
            to: qEnd,
            width: 1.0 * scale,
            darkColor: rgba(0, 0, 0, 0.55),
            lightColor: rgba(1, 1, 1, 0.85)
        )
        ctx.restoreGState()
    }

    private static func drawAnchorDot(
        in ctx: CGContext,
        anchorTopLeft: CGPoint,
        radius: CGFloat,
        fillColor: CGColor,
        scale: CGFloat,
        canvasHeight: CGFloat
    ) {
        let center = toQuartzPoint(anchorTopLeft, canvasHeight: canvasHeight)
        let outerR = radius + 1.2 * scale
        let outerRect = CGRect(x: center.x - outerR, y: center.y - outerR, width: outerR * 2, height: outerR * 2)
        let innerRect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)

        ctx.saveGState()
        // Outer white halo for contrast on dark backgrounds
        ctx.setFillColor(rgba(1, 1, 1, 0.96))
        ctx.fillEllipse(in: outerRect)
        // Vivid inner dot
        ctx.setFillColor(fillColor)
        ctx.fillEllipse(in: innerRect)
        ctx.restoreGState()
    }

    private static func drawPillBadge(
        in ctx: CGContext,
        rectTopLeft: CGRect,
        text: String,
        font: CTFont,
        fillColor: CGColor,
        scale: CGFloat,
        canvasHeight: CGFloat
    ) {
        let qRect = toQuartzRect(rectTopLeft, canvasHeight: canvasHeight)
        let cornerR = min(qRect.width, qRect.height) * 0.5
        let pillPath = CGPath(roundedRect: qRect, cornerWidth: cornerR, cornerHeight: cornerR, transform: nil)

        ctx.saveGState()
        // Subtle dark outer halo so the crisp white border stands out on white surfaces.
        ctx.setStrokeColor(rgba(0, 0, 0, 0.45))
        ctx.setLineWidth(2.4 * scale)
        ctx.addPath(pillPath)
        ctx.strokePath()

        // Solid high-contrast fill.
        ctx.setFillColor(fillColor)
        ctx.addPath(pillPath)
        ctx.fillPath()

        // Crisp white inner rim.
        ctx.setStrokeColor(rgba(1, 1, 1, 0.94))
        ctx.setLineWidth(1.1 * scale)
        ctx.addPath(pillPath)
        ctx.strokePath()

        drawCenteredText(
            in: ctx,
            text: text,
            font: font,
            color: rgba(1, 1, 1, 1),
            quartzRect: qRect
        )
        ctx.restoreGState()
    }
}

// MARK: - Perceptual Frame Fingerprint & Diff Monitor

/// A small sRGB grid retains color changes even when brightness stays constant.
struct FrameFingerprint: Sendable, Equatable {
    static let gridSize = 128
    static let pixelCount = gridSize * gridSize

    /// Top-left origin, four bytes per pixel. Skip alpha in comparisons.
    let rgba: [UInt8]
    let timestamp: Double
    let sourceWidth: Int
    let sourceHeight: Int

    init?(image: CGImage, timestamp: Double = now()) {
        guard image.width > 0, image.height > 0 else { return nil }
        let size = Self.gridSize
        var buffer = [UInt8](repeating: 0, count: Self.pixelCount * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB) else {return nil}
        let ok: Bool = buffer.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: size,
                      height: size,
                      bitsPerComponent: 8,
                      bytesPerRow: size * 4,
                      space: space,
                      bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))
            return true
        }
        guard ok else { return nil }
        self.rgba = buffer
        self.timestamp = timestamp
        self.sourceWidth = image.width
        self.sourceHeight = image.height
    }
}

/// Summary returned by `FrameMonitor.waitUntilSettled`.
struct FrameSettleResult: Sendable {
    let fingerprint: FrameFingerprint?
    let settled: Bool
    let changedFromInitial: Bool
    let diffFromInitial: Double
    let transitionDescription: String
    let elapsed: TimeInterval
    let samples: Int
}

/// Fast perceptual frame-change detector and UI settle waiter.
enum FrameMonitor {
    /// Minimum per-channel delta (out of 255) counted as a changed pixel,
    /// filtering out subpixel antialiasing and minor compression jitter.
    private static let pixelChangeThreshold = 12

    /// Creates a color fingerprint from `image`.
    static func fingerprint(of image: CGImage) -> FrameFingerprint? {
        FrameFingerprint(image: image)
    }

    /// Computes a `0.0...1.0` perceptual difference score combining mean absolute channel delta
    /// and changed-pixel ratio across the full frame.
    static func diffScore(from before: FrameFingerprint, to after: FrameFingerprint) -> Double {
        let size = FrameFingerprint.gridSize
        return gridDiffScore(from: before, to: after, x0: 0, y0: 0, x1: size, y1: size)
    }

    /// Computes a `0.0...1.0` perceptual difference score inside `normRect`.
    /// Accepts `0...1000` normalized rectangles (matching `DesktopSnapshot` and `ZoomRegion`),
    /// and automatically adapts unit `0.0...1.0` rectangles when `maxX <= 1` and `maxY <= 1`.
    static func regionDiffScore(
        from before: FrameFingerprint,
        to after: FrameFingerprint,
        normRect: CGRect
    ) -> Double {
        let size = FrameFingerprint.gridSize
        let isUnitSpace = normRect.minX >= 0 && normRect.minY >= 0 && normRect.maxX <= 1.0 && normRect.maxY <= 1.0
        let denom: CGFloat = isUnitSpace ? 1.0 : 1000.0

        let fx0 = min(1.0, max(0.0, normRect.minX / denom))
        let fy0 = min(1.0, max(0.0, normRect.minY / denom))
        let fx1 = min(1.0, max(fx0, normRect.maxX / denom))
        let fy1 = min(1.0, max(fy0, normRect.maxY / denom))

        let x0 = max(0, min(size - 1, Int((fx0 * CGFloat(size)).rounded(.down))))
        let y0 = max(0, min(size - 1, Int((fy0 * CGFloat(size)).rounded(.down))))
        let x1 = max(x0 + 1, min(size, Int((fx1 * CGFloat(size)).rounded(.up))))
        let y1 = max(y0 + 1, min(size, Int((fy1 * CGFloat(size)).rounded(.up))))

        return gridDiffScore(from: before, to: after, x0: x0, y0: y0, x1: x1, y1: y1)
    }

    /// Returns `true` when the transition between `before` and `after` reflects a real UI change
    /// rather than idle noise or a blinking text cursor.
    static func isMeaningfulChange(
        from before: FrameFingerprint,
        to after: FrameFingerprint,
        threshold: Double = 0.014,
        focusRect: CGRect? = nil
    ) -> Bool {
        let global = diffScore(from: before, to: after)
        if global >= threshold {
            return true
        }
        if let focusRect, regionDiffScore(from: before, to: after, normRect: focusRect) >= 0.045 {
            return true
        }
        // Detect crisp localized updates (checkbox toggle, small popover, typed word) via local tiles.
        return changedRegion(from: before, to: after) != nil
    }

    /// Produces a concise human/model-readable Chinese summary of the screen transition.
    static func describeTransition(
        before: FrameFingerprint,
        after: FrameFingerprint,
        focusRect: CGRect? = nil
    ) -> String {
        let global = diffScore(from: before, to: after)
        if global >= 0.10 {
            return "界面已明显变化"
        }
        let region = changedRegion(from: before, to: after)
        let focus = focusRect.map { regionDiffScore(from: before, to: after, normRect: $0) } ?? 0.0
        if let region {
            return "局部已更新，范围 [\(Int(region.minX)),\(Int(region.minY)),\(Int(region.maxX)),\(Int(region.maxY))]"
        }
        if global >= 0.014 || focus >= 0.045 {
            return "局部已更新"
        }
        return "画面几乎无变化"
    }

    /// Polls `capture` until consecutive frames settle below `settleThreshold` or `maxWait` elapses.
    /// Useful after clicks, form submissions, or page navigations to avoid capturing mid-animation frames.
    @MainActor static func waitUntilSettled(
        initial: FrameFingerprint? = nil,
        minWait: TimeInterval = 0.18,
        maxWait: TimeInterval = 2.4,
        pollInterval: TimeInterval = 0.16,
        settleThreshold: Double = 0.008,
        stableSamplesRequired: Int = 2,
        focusRect: CGRect? = nil,
        capture: @MainActor () async throws -> CGImage?
    ) async throws -> FrameSettleResult {
        let start = now()
        if minWait > 0 {
            try await Task.sleep(nanoseconds: UInt64(minWait * 1_000_000_000))
        }

        var baseline = initial
        var previous = initial
        var latest: FrameFingerprint? = initial
        var stableCount = 0
        var samples = 0
        let neededStable = max(1, stableSamplesRequired)
        let pollNanos = UInt64(max(0.04, pollInterval) * 1_000_000_000)

        while true {
            try Task.checkCancellation()
            if let img = try await capture(), let fp = fingerprint(of: img) {
                samples += 1
                if baseline == nil {
                    baseline = fp
                }
                if let prev = previous {
                    let stepDiff = diffScore(from: prev, to: fp)
                    let local = focusRect.map {regionDiffScore(from: prev, to: fp, normRect: $0)} ?? 0
                    if stepDiff <= settleThreshold && local < 0.045 && changedRegion(from: prev, to: fp) == nil {
                        stableCount += 1
                    } else {
                        stableCount = 0
                    }
                }
                previous = fp
                latest = fp

                let elapsed = now() - start
                if stableCount >= neededStable {
                    return makeSettleResult(
                        baseline: baseline,
                        latest: latest,
                        settled: true,
                        elapsed: elapsed,
                        samples: samples,
                        focusRect: focusRect
                    )
                }
                if elapsed >= maxWait {
                    return makeSettleResult(
                        baseline: baseline,
                        latest: latest,
                        settled: false,
                        elapsed: elapsed,
                        samples: samples,
                        focusRect: focusRect
                    )
                }
            } else if now() - start >= maxWait {
                return makeSettleResult(
                    baseline: baseline,
                    latest: latest,
                    settled: false,
                    elapsed: now() - start,
                    samples: samples,
                    focusRect: focusRect
                )
            }

            let remaining = maxWait - (now() - start)
            if remaining <= 0 {
                return makeSettleResult(
                    baseline: baseline,
                    latest: latest,
                    settled: false,
                    elapsed: now() - start,
                    samples: samples,
                    focusRect: focusRect
                )
            }
            let sleepNanos = min(pollNanos, UInt64(remaining * 1_000_000_000))
            if sleepNanos > 0 {
                try await Task.sleep(nanoseconds: sleepNanos)
            }
        }
    }

    // MARK: Private Diff Helpers

    private static func makeSettleResult(
        baseline: FrameFingerprint?,
        latest: FrameFingerprint?,
        settled: Bool,
        elapsed: TimeInterval,
        samples: Int,
        focusRect: CGRect?
    ) -> FrameSettleResult {
        guard let baseline, let latest else {
            return FrameSettleResult(
                fingerprint: latest,
                settled: settled,
                changedFromInitial: false,
                diffFromInitial: 0,
                transitionDescription: "画面几乎无变化",
                elapsed: elapsed,
                samples: samples
            )
        }
        let diff = diffScore(from: baseline, to: latest)
        let changed = isMeaningfulChange(from: baseline, to: latest, focusRect: focusRect)
        let desc = describeTransition(before: baseline, after: latest, focusRect: focusRect)
        return FrameSettleResult(
            fingerprint: latest,
            settled: settled,
            changedFromInitial: changed,
            diffFromInitial: diff,
            transitionDescription: desc,
            elapsed: elapsed,
            samples: samples
        )
    }

    /// Changed tiles in the same 0...1000 coordinate space used by He.
    static func changedRegion(from before: FrameFingerprint, to after: FrameFingerprint) -> CGRect? {
        let size = FrameFingerprint.gridSize
        let tile = 8
        var area = CGRect.null
        for y in stride(from: 0, to: size, by: tile) {
            for x in stride(from: 0, to: size, by: tile) {
                if gridDiffScore(from: before, to: after, x0: x, y0: y, x1: x+tile, y1: y+tile) >= 0.075 {
                    area = area.union(CGRect(x: x, y: y, width: tile, height: tile))
                }
            }
        }
        let scale = 1000.0 / CGFloat(size)
        return area.isNull ? nil : area.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
    }

    private static func gridDiffScore(
        from before: FrameFingerprint,
        to after: FrameFingerprint,
        x0: Int,
        y0: Int,
        x1: Int,
        y1: Int
    ) -> Double {
        let size = FrameFingerprint.gridSize
        guard before.rgba.count == FrameFingerprint.pixelCount * 4,
              after.rgba.count == FrameFingerprint.pixelCount * 4,
              x1 > x0, y1 > y0 else {
            return 0.0
        }

        let a = before.rgba
        let b = after.rgba
        var sumAbsDiff = 0
        var changedCount = 0
        let total = (x1 - x0) * (y1 - y0)

        for row in y0..<y1 {
            let rowOffset = row * size
            for col in x0..<x1 {
                let idx = (rowOffset + col) * 4
                let delta = max(abs(Int(a[idx]) - Int(b[idx])),
                                abs(Int(a[idx+1]) - Int(b[idx+1])),
                                abs(Int(a[idx+2]) - Int(b[idx+2])))
                sumAbsDiff += delta
                if delta >= pixelChangeThreshold {
                    changedCount += 1
                }
            }
        }

        let meanAbsDiff = Double(sumAbsDiff) / (Double(total) * 255.0)
        let changedRatio = Double(changedCount) / Double(total)
        return min(1.0, max(0.0, 0.55 * meanAbsDiff + 0.45 * changedRatio))
    }
}
