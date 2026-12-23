import Foundation

/// Ordered list of applied items with undo and redo. Adding an item discards the redo branch.
public struct UndoHistory<T> {
    private var applied: [T] = []
    private var undone: [T] = []

    public init() {}

    public var items: [T] { applied }
    public var canUndo: Bool { !applied.isEmpty }
    public var canRedo: Bool { !undone.isEmpty }

    public mutating func add(_ item: T) {
        applied.append(item)
        undone.removeAll()
    }

    @discardableResult
    public mutating func undo() -> Bool {
        guard let last = applied.popLast() else { return false }
        undone.append(last)
        return true
    }

    @discardableResult
    public mutating func redo() -> Bool {
        guard let item = undone.popLast() else { return false }
        applied.append(item)
        return true
    }

    public mutating func clear() {
        applied.removeAll()
        undone.removeAll()
    }
}
