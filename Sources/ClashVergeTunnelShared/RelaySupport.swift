import Foundation

/// FIFO buffer with a hard capacity; appending beyond the capacity drops the oldest elements.
///
/// Used by the UDP relay to keep pending writes, pending local-DNS queries and pending
/// SOCKS5 datagrams bounded even when the downstream side is slow.
public struct BoundedQueue<Element> {
    public let capacity: Int
    private var storage: [Element]

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
        self.storage = []
        self.storage.reserveCapacity(min(self.capacity, 1024))
    }

    public init(capacity: Int, elements: [Element]) {
        self.init(capacity: capacity)
        append(contentsOf: elements)
    }

    public var count: Int { storage.count }
    public var isEmpty: Bool { storage.isEmpty }
    public var elements: [Element] { storage }

    public mutating func append(_ element: Element) {
        if storage.count >= capacity {
            storage.removeFirst(storage.count - capacity + 1)
        }
        storage.append(element)
    }

    public mutating func append(contentsOf newElements: [Element]) {
        guard !newElements.isEmpty else { return }
        if newElements.count >= capacity {
            storage = Array(newElements.suffix(capacity))
            return
        }
        storage.append(contentsOf: newElements)
        if storage.count > capacity {
            storage.removeFirst(storage.count - capacity)
        }
    }

    public mutating func popFirst() -> Element? {
        guard !storage.isEmpty else { return nil }
        return storage.removeFirst()
    }

    public mutating func takeAll() -> [Element] {
        guard !storage.isEmpty else { return [] }
        let result = storage
        storage.removeAll(keepingCapacity: true)
        return result
    }

    public mutating func removeFirst(_ count: Int) {
        guard count > 0 else { return }
        storage.removeFirst(min(count, storage.count))
    }

    public mutating func removeAll() {
        storage.removeAll(keepingCapacity: true)
    }
}

/// Tracks DNS queries relayed through the shared local DNS listener.
///
/// DNS responses only carry a 16-bit transaction ID, so two endpoints that happen to use
/// the same ID concurrently cannot be told apart from the response alone. Each tracked
/// query is rewritten to a unique upstream transaction ID, and the pending record keeps
/// both the originating endpoint and the original ID. Responses are matched by the unique
/// upstream ID and restored to the original ID before being written back to the flow.
/// Pending records expire after `lifetime` seconds and are evicted oldest-first when
/// `capacity` is reached, preventing stale entries and unbounded growth.
public struct DNSQueryTracker<Endpoint: Hashable> {
    public struct Pending: Equatable {
        public let endpoint: Endpoint
        public let originalTransactionID: UInt16
        public let createdAt: TimeInterval
        public let expiresAt: TimeInterval
    }

    public let capacity: Int
    public let lifetime: TimeInterval
    private var entries: [UInt16: Pending] = [:]
    private var nextCandidate: UInt16 = 1

    public init(capacity: Int = 256, lifetime: TimeInterval = 10) {
        self.capacity = max(1, min(capacity, 65_536))
        self.lifetime = max(0, lifetime)
    }

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }
    public var pendingEntries: [UInt16: Pending] { entries }

    /// Rewrites `query` with a unique upstream transaction ID and records its origin.
    /// Returns `nil` for malformed queries shorter than a transaction ID.
    public mutating func track(query: Data, endpoint: Endpoint, now: TimeInterval) -> Data? {
        guard query.count >= 2 else { return nil }
        prune(expiredAt: now)
        if entries.count >= capacity,
           let oldest = entries.min(by: { lhs, rhs in
               if lhs.value.createdAt != rhs.value.createdAt {
                   return lhs.value.createdAt < rhs.value.createdAt
               }
               return lhs.key < rhs.key
           })?.key {
            entries.removeValue(forKey: oldest)
        }
        guard entries.count < capacity else { return nil }
        var candidate = nextCandidate
        var attempts = 0
        while entries[candidate] != nil && attempts < 65_536 {
            candidate &+= 1
            attempts += 1
        }
        guard entries[candidate] == nil else { return nil }
        nextCandidate = candidate &+ 1
        let originalID = Self.transactionID(of: query)
        var rewritten = Data(query)
        Self.setTransactionID(candidate, in: &rewritten)
        entries[candidate] = Pending(
            endpoint: endpoint,
            originalTransactionID: originalID,
            createdAt: now,
            expiresAt: now + lifetime
        )
        return rewritten
    }

    /// Matches a response by its upstream transaction ID, restores the original ID and
    /// returns the destination endpoint. Unknown or expired responses yield `nil`.
    public mutating func resolve(response: Data, now: TimeInterval) -> (endpoint: Endpoint, payload: Data)? {
        prune(expiredAt: now)
        guard response.count >= 2 else { return nil }
        let upstreamID = Self.transactionID(of: response)
        guard let pending = entries.removeValue(forKey: upstreamID) else { return nil }
        var restored = Data(response)
        Self.setTransactionID(pending.originalTransactionID, in: &restored)
        return (pending.endpoint, restored)
    }

    /// Removes pending queries whose deadline is at or before `now`.
    public mutating func prune(expiredAt now: TimeInterval) {
        var expired: [UInt16] = []
        for (key, value) in entries where value.expiresAt <= now {
            expired.append(key)
        }
        for key in expired {
            entries.removeValue(forKey: key)
        }
    }

    public mutating func removeAll() {
        entries.removeAll()
    }

    private static func transactionID(of data: Data) -> UInt16 {
        let base = data.startIndex
        return UInt16(data[base]) << 8 | UInt16(data[base + 1])
    }

    private static func setTransactionID(_ id: UInt16, in data: inout Data) {
        let base = data.startIndex
        data[base] = UInt8(truncatingIfNeeded: id >> 8)
        data[base + 1] = UInt8(truncatingIfNeeded: id & 0xFF)
    }
}
