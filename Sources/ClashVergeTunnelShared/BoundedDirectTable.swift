import Foundation

/// Bounded, least-recently-used table of direct UDP endpoints with per-endpoint and
/// global pending-datagram limits plus idle expiry.
///
/// Used by `UDPRelay` so a single UDP flow cannot spawn an unbounded number of
/// `NWConnection`s or buffer an unbounded number of datagrams for bypassed destinations.
public struct BoundedDirectTable<Key: Hashable, Value> {
    public struct Configuration: Equatable, Sendable {
        public let maxEndpoints: Int
        public let maxPendingPerEndpoint: Int
        public let maxPendingTotal: Int
        public let maxPendingBytes: Int
        public let idleTimeout: TimeInterval

        public init(
            maxEndpoints: Int = 256,
            maxPendingPerEndpoint: Int = 32,
            maxPendingTotal: Int = 512,
            maxPendingBytes: Int = 1024 * 1024,
            idleTimeout: TimeInterval = 45
        ) {
            self.maxEndpoints = max(1, maxEndpoints)
            self.maxPendingPerEndpoint = max(1, maxPendingPerEndpoint)
            self.maxPendingTotal = max(1, maxPendingTotal)
            self.maxPendingBytes = max(1, maxPendingBytes)
            self.idleTimeout = max(0, idleTimeout)
        }
    }

    public struct Eviction {
        public let key: Key
        public let value: Value

        public init(key: Key, value: Value) {
            self.key = key
            self.value = value
        }
    }

    private struct PendingDatagram {
        let data: Data
    }

    private struct Entry {
        var value: Value
        var ready: Bool
        var pending: [PendingDatagram]
        var pendingBytes: Int
        var lastActivity: TimeInterval
        var lastAccess: UInt64
    }

    public let configuration: Configuration
    private var entries: [Key: Entry] = [:]
    private var pendingCount = 0
    private var pendingBytes = 0
    private var accessSequence: UInt64 = 0

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    public var count: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty }
    public var totalPendingCount: Int { pendingCount }
    public var totalPendingBytes: Int { pendingBytes }

    public func value(forKey key: Key) -> Value? {
        entries[key]?.value
    }

    public func isReady(forKey key: Key) -> Bool {
        entries[key]?.ready ?? false
    }

    public func pendingCount(forKey key: Key) -> Int {
        entries[key]?.pending.count ?? 0
    }

    public func pendingBytes(forKey key: Key) -> Int {
        entries[key]?.pendingBytes ?? 0
    }

    public func lastActivity(forKey key: Key) -> TimeInterval? {
        entries[key]?.lastActivity
    }

    /// Records traffic for `key` so LRU eviction and idle expiry keep the connection alive.
    public mutating func touch(_ key: Key, now: TimeInterval) {
        guard var entry = entries[key] else { return }
        accessSequence &+= 1
        entry.lastActivity = now
        entry.lastAccess = accessSequence
        entries[key] = entry
    }

    /// Inserts `value`, evicting the least-recently-used entries when at capacity.
    /// The returned evictions should be closed/cancelled by the caller.
    @discardableResult
    public mutating func insert(_ value: Value, forKey key: Key, now: TimeInterval) -> [Eviction] {
        var evicted: [Eviction] = []
        if let old = removeValue(forKey: key) {
            evicted.append(Eviction(key: key, value: old))
        }
        while entries.count >= configuration.maxEndpoints,
              let victim = leastRecentlyUsedKey(),
              let old = removeValue(forKey: victim) {
            evicted.append(Eviction(key: victim, value: old))
        }
        accessSequence &+= 1
        entries[key] = Entry(
            value: value,
            ready: false,
            pending: [],
            pendingBytes: 0,
            lastActivity: now,
            lastAccess: accessSequence
        )
        return evicted
    }

    /// Marks the endpoint ready, returns any queued datagrams and clears the pending buffer.
    /// Returns `nil` when the endpoint is no longer present in the table.
    @discardableResult
    public mutating func markReady(forKey key: Key, now: TimeInterval) -> [Data]? {
        guard var entry = entries[key] else { return nil }
        accessSequence &+= 1
        entry.ready = true
        entry.lastActivity = now
        entry.lastAccess = accessSequence
        let pending = entry.pending.map(\.data)
        pendingCount -= pending.count
        pendingBytes -= entry.pendingBytes
        entry.pending.removeAll(keepingCapacity: false)
        entry.pendingBytes = 0
        entries[key] = entry
        return pending
    }

    /// Queues a datagram for an endpoint that is still connecting.
    ///
    /// Per-endpoint overflow drops the oldest queued datagram for that endpoint. Global
    /// overflow first drops this endpoint's oldest datagrams and otherwise rejects the new
    /// datagram, leaving the table bounded. Returns `false` when the datagram was dropped
    /// or the endpoint is missing/already ready.
    @discardableResult
    public mutating func appendPending(_ data: Data, forKey key: Key, now: TimeInterval) -> Bool {
        guard var entry = entries[key], !entry.ready else { return false }
        accessSequence &+= 1
        entry.lastActivity = now
        entry.lastAccess = accessSequence

        guard data.count <= configuration.maxPendingBytes else {
            entries[key] = entry
            return false
        }

        var pending = entry.pending
        var pendingEntryBytes = entry.pendingBytes
        var removedCount = 0
        var removedBytes = 0

        func dropOldest() {
            guard !pending.isEmpty else { return }
            let dropped = pending.removeFirst()
            pendingEntryBytes -= dropped.data.count
            removedCount += 1
            removedBytes += dropped.data.count
        }

        while pending.count >= configuration.maxPendingPerEndpoint {
            dropOldest()
        }

        let otherCount = pendingCount - entry.pending.count
        let otherBytes = pendingBytes - entry.pendingBytes
        while otherCount + pending.count + 1 > configuration.maxPendingTotal
            || otherBytes + pendingEntryBytes + data.count > configuration.maxPendingBytes {
            guard !pending.isEmpty else { break }
            dropOldest()
        }

        guard otherCount + pending.count + 1 <= configuration.maxPendingTotal,
              otherBytes + pendingEntryBytes + data.count <= configuration.maxPendingBytes else {
            entries[key] = entry
            return false
        }

        pending.append(PendingDatagram(data: data))
        pendingEntryBytes += data.count
        pendingCount = pendingCount - removedCount + 1
        pendingBytes = pendingBytes - removedBytes + data.count
        entry.pending = pending
        entry.pendingBytes = pendingEntryBytes
        entries[key] = entry
        return true
    }

    /// Removes the entry (and any pending datagrams) returning its value when present.
    @discardableResult
    public mutating func removeValue(forKey key: Key) -> Value? {
        guard let entry = entries.removeValue(forKey: key) else { return nil }
        pendingCount -= entry.pending.count
        pendingBytes -= entry.pendingBytes
        return entry.value
    }

    /// Removes endpoints that have been idle for at least the configured timeout.
    @discardableResult
    public mutating func pruneExpired(now: TimeInterval) -> [Eviction] {
        var expiredKeys: [Key] = []
        for (key, entry) in entries where now - entry.lastActivity >= configuration.idleTimeout {
            expiredKeys.append(key)
        }
        var evicted: [Eviction] = []
        for key in expiredKeys {
            if let old = removeValue(forKey: key) {
                evicted.append(Eviction(key: key, value: old))
            }
        }
        return evicted
    }

    /// Removes every entry and returns all of them for cancellation by the caller.
    @discardableResult
    public mutating func removeAll() -> [Eviction] {
        let result = entries.map { Eviction(key: $0.key, value: $0.value.value) }
        entries.removeAll()
        pendingCount = 0
        pendingBytes = 0
        return result
    }

    private func leastRecentlyUsedKey() -> Key? {
        var victim: Key?
        var oldest: UInt64 = .max
        for (key, entry) in entries where entry.lastAccess < oldest {
            oldest = entry.lastAccess
            victim = key
        }
        return victim
    }
}
