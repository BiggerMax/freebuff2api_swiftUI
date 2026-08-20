import Foundation

/// Sliding-window per-client rate limiter, keyed by client IP.
/// Memory-bounded: stale buckets are pruned and the oldest are evicted under load.
public actor RateLimiter {
    public struct Config: Sendable {
        public var window: TimeInterval
        public var limit: Int
        public var maxClients: Int

        public init(window: TimeInterval = 60, limit: Int = 120, maxClients: Int = 256) {
            self.window = window
            self.limit = limit
            self.maxClients = maxClients
        }
    }

    private struct Entry: Sendable {
        var windowStart: Date
        var count: Int
    }

    private let config: Config
    private var entries: [String: Entry] = [:]

    public init(config: Config = Config()) {
        self.config = config
    }

    /// Returns `true` if the client still has quota for this window.
    public func allow(_ key: String, now: Date = Date()) -> Bool {
        prune(now: now)

        if entries.count >= config.maxClients {
            let stale = entries.filter { now.timeIntervalSince($0.value.windowStart) >= config.window }
            if !stale.isEmpty {
                for key in stale.keys { entries.removeValue(forKey: key) }
            } else if let oldest = entries.min(by: { $0.value.windowStart < $1.value.windowStart }) {
                entries.removeValue(forKey: oldest.key)
            }
        }

        var entry = entries[key] ?? Entry(windowStart: now, count: 0)
        if now.timeIntervalSince(entry.windowStart) >= config.window {
            entry = Entry(windowStart: now, count: 0)
        }
        guard entry.count < config.limit else { return false }
        entry.count += 1
        entries[key] = entry
        return true
    }

    public func activeClients() -> Int {
        entries.count
    }

    private func prune(now: Date) {
        for (key, entry) in entries where now.timeIntervalSince(entry.windowStart) >= config.window {
            entries.removeValue(forKey: key)
        }
        if entries.count > config.maxClients * 2 {
            let sorted = entries.sorted { $0.value.windowStart < $1.value.windowStart }
            for pair in sorted.prefix(sorted.count - config.maxClients) {
                entries.removeValue(forKey: pair.key)
            }
        }
    }
}