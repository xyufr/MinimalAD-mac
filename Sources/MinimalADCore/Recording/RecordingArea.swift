import Foundation

/// Changes the area of a recording before it starts.
public enum RecordingArea {
    /// Drags the given edges. They stop at `bounds` and where the area would become too small for the encoder.
    public static func resize(
        _ start: PixelRect,
        edges: SelectionEdge,
        dx: Int,
        dy: Int,
        bounds: PixelRect
    ) -> PixelRect {
        var left = start.x
        var top = start.y
        var right = start.right
        var bottom = start.bottom

        if edges.contains(.left) {
            left = max(bounds.x, min(left + dx, right - VideoFormat.minSize))
        }
        if edges.contains(.right) {
            right = min(bounds.right, max(right + dx, left + VideoFormat.minSize))
        }
        if edges.contains(.top) {
            top = max(bounds.y, min(top + dy, bottom - VideoFormat.minSize))
        }
        if edges.contains(.bottom) {
            bottom = min(bounds.bottom, max(bottom + dy, top + VideoFormat.minSize))
        }

        return PixelRect(x: left, y: top, width: right - left, height: bottom - top)
    }
}
