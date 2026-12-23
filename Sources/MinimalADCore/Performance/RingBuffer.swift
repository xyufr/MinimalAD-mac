import Foundation

/// Fixed-capacity circular buffer with chronological iteration and zero steady-state allocations.
public struct RingBuffer<Element: Sendable>: Sendable {
    private var storage: [Element?]
    private var head: Int = 0
    public private(set) var count: Int = 0

    public var capacity: Int { storage.count }

    public init(capacity: Int) {
        let cap = max(1, capacity)
        self.storage = Array(repeating: nil, count: cap)
    }

    public mutating func push(_ item: Element) {
        storage[head] = item
        head = (head + 1) % storage.count
        if count < storage.count {
            count += 1
        }
    }

    public mutating func clear() {
        for i in 0..<storage.count {
            storage[i] = nil
        }
        head = 0
        count = 0
    }

    /// Returns up to `maxCount` most recent elements in chronological order (oldest -> newest).
    public func recent(_ maxCount: Int? = nil) -> [Element] {
        guard count > 0 else { return [] }
        let take = min(count, maxCount ?? count)
        guard take > 0 else { return [] }
        var result: [Element] = []
        result.reserveCapacity(take)
        let cap = storage.count
        let start = (head - take + cap) % cap
        for i in 0..<take {
            if let value = storage[(start + i) % cap] {
                result.append(value)
            }
        }
        return result
    }
}
