import AppKit

/// Transparent layer behind the editor toolbar that shows annotations where
/// they extend past the canvas viewport into the window chrome. The canvas
/// still owns and draws everything inside the viewport; this layer skips the
/// viewport and the note bar so nothing is painted twice or over the note.
final class EditorChromeInkView: NSView {
    weak var canvas: EditorCanvasView?
    /// Areas the layer must not paint, in window coordinates.
    var excludedWindowRects: (() -> [NSRect])?

    override var isFlipped: Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard !dirtyRect.isEmpty,
              let canvas, canvas.window === window,
              let context = NSGraphicsContext.current else { return }

        let excludedRects = (excludedWindowRects?() ?? [])
            .map { convert($0, from: nil).standardized }
            .filter { !$0.isEmpty && $0.intersects(dirtyRect) }
        if excludedRects.contains(where: { $0.contains(dirtyRect) }) {
            return
        }

        // Both views are flipped, so canvas space maps here by a translate
        // and the scroll view's magnification.
        let origin = convert(NSPoint.zero, from: canvas)
        let unit = convert(NSPoint(x: 1, y: 1), from: canvas)
        let scaleX = unit.x - origin.x
        let scaleY = unit.y - origin.y
        let transform = NSAffineTransform()
        transform.translateX(by: origin.x, yBy: origin.y)
        transform.scaleX(by: scaleX, yBy: scaleY)

        // Convert the invalidated chrome rect to canvas coordinates so items
        // outside the dirty region are culled.
        let minScale = max(min(abs(scaleX), abs(scaleY)), 0.01)
        let canvasDirtyRect = canvas.convert(dirtyRect, from: self)
            .standardized
            .insetBy(dx: -1 / minScale, dy: -1 / minScale)

        // Draw into a transparency layer bounded to dirtyRect, then erase every
        // excluded rect with `.clear`. Unlike an even-odd clip path, clearing is
        // idempotent where excluded rects overlap (e.g. viewport + baseImageBounds
        // + note bar), so overlapping exclusions never flip parity back on.
        let cgContext = context.cgContext
        context.saveGraphicsState()
        cgContext.beginTransparencyLayer(in: dirtyRect, auxiliaryInfo: nil)

        context.saveGraphicsState()
        transform.concat()
        canvas.drawAnnotationsForChromeInk(in: canvasDirtyRect)
        context.restoreGraphicsState()

        if !excludedRects.isEmpty {
            cgContext.setBlendMode(.clear)
            for rect in excludedRects {
                cgContext.fill(rect.intersection(dirtyRect))
            }
        }

        cgContext.endTransparencyLayer()
        context.restoreGraphicsState()
    }
}
