import Foundation

/// Integer rectangle in top-left image/screen coordinates.
public struct PixelRect: Equatable, Hashable, Sendable {
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public var right: Int { x + width }
    public var bottom: Int { y + height }
    public var isEmpty: Bool { width <= 0 || height <= 0 }

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public static let zero = PixelRect(x: 0, y: 0, width: 0, height: 0)

    public func contains(x px: Double, y py: Double) -> Bool {
        px >= Double(x) && px < Double(right) && py >= Double(y) && py < Double(bottom)
    }
}

public struct SelectionEdge: OptionSet, Sendable, Hashable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let none = SelectionEdge([])
    public static let left = SelectionEdge(rawValue: 1 << 0)
    public static let top = SelectionEdge(rawValue: 1 << 1)
    public static let right = SelectionEdge(rawValue: 1 << 2)
    public static let bottom = SelectionEdge(rawValue: 1 << 3)
}

/// Pure geometry behind the screenshot overlay: creating, moving and resizing the selection and placing the toolbar.
public enum SelectionGeometry {
    public static let handles: [SelectionEdge] = [
        [.left, .top], .top, [.right, .top],
        .left, .right,
        [.left, .bottom], .bottom, [.right, .bottom]
    ]

    public static func fromPoints(
        x1: Double,
        y1: Double,
        x2: Double,
        y2: Double,
        bounds: PixelRect
    ) -> PixelRect {
        let left = clamp(min(x1, x2), minVal: bounds.x, maxVal: bounds.right)
        let top = clamp(min(y1, y2), minVal: bounds.y, maxVal: bounds.bottom)
        let right = clamp(max(x1, x2), minVal: bounds.x, maxVal: bounds.right)
        let bottom = clamp(max(y1, y2), minVal: bounds.y, maxVal: bounds.bottom)
        return PixelRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// Moves the selection without letting it leave `bounds`.
    public static func move(
        _ start: PixelRect,
        dx: Double,
        dy: Double,
        bounds: PixelRect
    ) -> PixelRect {
        PixelRect(
            x: clamp(Double(start.x) + dx, minVal: bounds.x, maxVal: max(bounds.x, bounds.right - start.width)),
            y: clamp(Double(start.y) + dy, minVal: bounds.y, maxVal: max(bounds.y, bounds.bottom - start.height)),
            width: start.width,
            height: start.height
        )
    }

    /// Drags the given edges; dragging an edge past the opposite one flips the rectangle.
    public static func resize(
        _ start: PixelRect,
        edges: SelectionEdge,
        dx: Double,
        dy: Double,
        bounds: PixelRect
    ) -> PixelRect {
        let left = Double(start.x) + (edges.contains(.left) ? dx : 0)
        let right = Double(start.right) + (edges.contains(.right) ? dx : 0)
        let top = Double(start.y) + (edges.contains(.top) ? dy : 0)
        let bottom = Double(start.bottom) + (edges.contains(.bottom) ? dy : 0)
        return fromPoints(x1: left, y1: top, x2: right, y2: bottom, bounds: bounds)
    }

    public static func handlePosition(
        for selection: PixelRect,
        handle: SelectionEdge
    ) -> (x: Double, y: Double) {
        let x: Double
        if handle.contains(.left) {
            x = Double(selection.x)
        } else if handle.contains(.right) {
            x = Double(selection.right)
        } else {
            x = Double(selection.x) + Double(selection.width) / 2.0
        }

        let y: Double
        if handle.contains(.top) {
            y = Double(selection.y)
        } else if handle.contains(.bottom) {
            y = Double(selection.bottom)
        } else {
            y = Double(selection.y) + Double(selection.height) / 2.0
        }

        return (x, y)
    }

    /// Right-aligns the toolbar under the selection; when there is no room it goes above, then inside the selection.
    public static func placeToolbar(
        selection: PixelRect,
        width: Double,
        height: Double,
        gap: Double,
        monitor: PixelRect
    ) -> (x: Double, y: Double) {
        let maxX = max(Double(monitor.x), Double(monitor.right) - width)
        let x = min(max(Double(selection.right) - width, Double(monitor.x)), maxX)

        var y = Double(selection.bottom) + gap
        if y + height > Double(monitor.bottom) {
            y = Double(selection.y) - gap - height
        }
        if y < Double(monitor.y) {
            y = Double(min(selection.bottom, monitor.bottom)) - gap - height
        }
        return (x, max(y, Double(monitor.y)))
    }

    private static func clamp(_ value: Double, minVal: Int, maxVal: Int) -> Int {
        let rounded = Int(value.rounded(.toNearestOrAwayFromZero))
        return min(max(rounded, minVal), maxVal)
    }
}
