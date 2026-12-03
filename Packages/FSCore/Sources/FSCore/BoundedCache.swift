public import AemiRuntime
public import Dispatch
public import Synchronization

/// A thread-safe single-flight cache backed by `AemiRuntime.BoundedS3FIFO` (Yang et al., SOSP 2023).
///
/// Replaces bulk half-FIFO eviction with scan-resistant S3-FIFO (Small 10% probation + Main 90%
/// protected + Ghost key-hash ring) so sequential filesystem extent scans do not evict hot Btrfs,
/// ext4, NTFS, or XFS metadata blocks. Concurrent misses on the same key coalesce via `Making`.
public final class BoundedCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
    @usableFromInline struct State: Sendable {
        @usableFromInline var cache: BoundedS3FIFO<Key, Value>
        /// Keys being made: their callers wait on the maker instead of making them again.
        @usableFromInline var making: [Key: Making] = [:]

        @usableFromInline init(capacity: Int) {
            self.cache = BoundedS3FIFO(capacity: capacity)
        }
    }

    /// One make in progress; waiters block on `done` outside the lock.
    @usableFromInline final class Making: Sendable {
        @usableFromInline let done = DispatchGroup()
        /// Set when the key is invalidated while this make runs: its value is then not cached.
        @usableFromInline let stale = Atomic(false)
        @usableFromInline init() { done.enter() }
    }

    @usableFromInline enum Claim {
        case hit(Value)
        case wait(Making)
        case make(Making)
    }

    @usableFromInline let capacity: Int
    @usableFromInline let state: Mutex<State>

    public init(capacity: Int) {
        precondition(capacity > 1, "a cache needs room for at least two entries")
        self.capacity = capacity
        self.state = Mutex(State(capacity: capacity))
    }

    @inlinable public subscript(key: Key) -> Value? {
        state.withLock { $0.cache.get(key) }
    }

    /// Forgets `key`'s value: a writer's, after changing what it was made from. A make already under way keeps its result for
    /// its own caller but does not cache it.
    @inlinable public func invalidate(_ key: Key) {
        state.withLock { state in
            _ = state.cache.remove(key)
            state.making[key]?.stale.store(true, ordering: .relaxed)
        }
    }

    @inlinable public func insert(_ value: Value, for key: Key) {
        state.withLock { $0.cache.set(value, forKey: key) }
    }

    /// The cached value, or the result of `make`, which is then cached. `make` runs outside the lock, once however many
    /// callers miss the same key together (Everest's in-flight fetches): the others wait for it, then take its value, or make
    /// it themselves if it failed. So `make` must not wait for a key whose maker waits for this one.
    @inlinable public func value<E: Error>(for key: Key, _ make: () throws(E) -> Value) throws(E) -> Value {
        while true {
            let claim = state.withLock { state -> Claim in
                if let hit = state.cache.get(key) { return .hit(hit) }
                if let making = state.making[key] { return .wait(making) }
                let making = Making()
                state.making[key] = making
                return .make(making)
            }
            switch claim {
                case .hit(let value):
                    return value
                case .wait(let making):
                    making.done.wait()
                case .make(let making):
                    defer {
                        _ = state.withLock { $0.making.removeValue(forKey: key) }
                        making.done.leave()
                    }
                    let made = try make()
                    // Under the lock `invalidate` sets the flag under: no invalidation slips between the check and the insert.
                    state.withLock { state in
                        if !making.stale.load(ordering: .relaxed) {
                            state.cache.set(made, forKey: key)
                        }
                    }
                    return made
            }
        }
    }
}
