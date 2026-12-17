//
//  AsyncMulticast.swift
//  Qonversion
//

import Foundation

/// What a multicast does with a value produced while nobody is listening.
enum MulticastBacklog: Sendable, Equatable {

    /// The value is dropped.
    case dropped

    /// The value is kept and replayed to EVERY subscriber arriving inside the
    /// backlog lifetime. For idempotent snapshots, where reading the latest
    /// state again costs the host nothing.
    case replayed

    /// The value waits and is handed to the FIRST subscriber that arrives,
    /// which consumes it: nobody after that receives it. For events the host
    /// acts on, where a second delivery would repeat the action.
    case deliveredOnce
}

/// Fans one sequence of values out to any number of independent AsyncStreams
/// (StoreKit's Transaction.updates style: every stream() call is a separate
/// subscription).
///
/// A value produced while subscribers are listening is broadcast to all of
/// them, whatever the backlog policy is — the policy only decides the fate of
/// a value produced with nobody listening, see ``MulticastBacklog``.
///
/// Unless configured otherwise, the backlog retains up to `maxPending` values
/// for `defaultBacklogLifetime`. An event that cannot be replayed by its source
/// can wait until the first subscriber without a count or age limit.
// @unchecked: the continuations and the backlog are lock-guarded.
final class AsyncMulticast<Element: Sendable>: @unchecked Sendable {

    /// Bounds the backlog; the oldest values are dropped first.
    static var maxPending: Int { 10 }

    /// Bounds each subscriber's own buffer. INVARIANT: strictly greater than
    /// ``maxPending`` — a whole backlog can be handed over before a subscriber
    /// drains, so the headroom absorbs live values instead of evicting it.
    static var subscriberBufferSize: Int { maxPending * 4 }

    /// How long a value stays deliverable to subscribers arriving after it.
    /// Sized for "the host finished wiring its streams up", not for the whole
    /// session.
    static var defaultBacklogLifetime: TimeInterval { 300 }

    // Every copy of a broadcast or replay shares one acknowledgement.
    // @unchecked: the lock protects the hook until the first reader takes it.
    private final class Delivery: @unchecked Sendable {
        private let lock = NSLock()
        private var hook: (@Sendable () -> Void)?

        init(_ hook: @escaping @Sendable () -> Void) {
            self.hook = hook
        }

        func acknowledge() {
            let action = lock.withLock {
                defer { hook = nil }
                return hook
            }
            // Caller code may take locks or touch storage of its own.
            action?()
        }
    }

    private struct Entry: Sendable {
        let element: Element
        let addedAt: Date
        let delivery: Delivery?
    }

    let backlog: MulticastBacklog
    let backlogLifetime: TimeInterval
    private let backlogLimit: Int?
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Entry>.Continuation] = [:]
    private var backlogEntries: [Entry] = []

    init(
        backlog: MulticastBacklog = .dropped,
        backlogLifetime: TimeInterval = AsyncMulticast.defaultBacklogLifetime,
        backlogLimit: Int? = AsyncMulticast.maxPending,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.backlog = backlog
        self.backlogLifetime = backlogLifetime
        self.backlogLimit = backlogLimit
        self.now = now
    }

    /// Test observations only. Counts may change as soon as the lock is released.
    var backlogCount: Int {
        lock.withLock { backlogEntries.count }
    }

    var subscriberCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return continuations.count
    }

    func stream(bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy = .bufferingNewest(AsyncMulticast<Element>.subscriberBufferSize)) -> AsyncStream<Element> {
        stream(bufferingPolicy: bufferingPolicy) { $0 }
    }

    /// Subscribe immediately, but acknowledge only what next() returns. A
    /// projection can suspend (e.g. to refresh access after an account switch)
    /// or end the stream without delivering the buffered value.
    func stream<Output: Sendable>(
        bufferingPolicy: AsyncStream<Element>.Continuation.BufferingPolicy,
        transform: @escaping @Sendable (Element) async -> Output?
    ) -> AsyncStream<Output> {
        let policy: AsyncStream<Entry>.Continuation.BufferingPolicy
        switch bufferingPolicy {
        case .unbounded: policy = .unbounded
        case .bufferingNewest(let limit): policy = .bufferingNewest(limit)
        case .bufferingOldest(let limit): policy = .bufferingOldest(limit)
        @unknown default: policy = .unbounded
        }
        let (source, continuation) = AsyncStream<Entry>.makeStream(bufferingPolicy: policy)
        let id = UUID()
        continuation.onTermination = { [weak self] _ in self?.unregister(id: id) }
        register(id: id, continuation: continuation)

        return AsyncStream(unfolding: {
            var iterator = source.makeAsyncIterator()
            guard let entry = await iterator.next(), !Task.isCancelled,
                  let output = await transform(entry.element), !Task.isCancelled else { return nil }
            entry.delivery?.acknowledge()
            return output
        }, onCancel: { continuation.finish() })
    }

    /// Broadcasts to every current subscriber. The first successful read runs
    /// onDelivery once, even if several subscribers read the same value.
    func yield(_ element: Element, onDelivery: (@Sendable () -> Void)? = nil) {
        lock.lock()
        defer { lock.unlock() }
        pruneBacklogLocked()
        let entry = Entry(element: element, addedAt: now(), delivery: onDelivery.map(Delivery.init))
        if backlog == .replayed || (backlog == .deliveredOnce && continuations.isEmpty) {
            appendBacklogLocked(entry)
        }

        // Serialize the nonblocking enqueues so concurrent producers agree on
        // the order across subscribers. No delivery hook runs on this path.
        for continuation in continuations.values {
            continuation.yield(entry)
        }
    }

    /// Drops what is waiting for a future subscriber, without touching the
    /// values already delivered. Returns the dropped elements so the caller can
    /// undo the bookkeeping it did when it yielded them.
    @discardableResult
    func clearBacklog() -> [Element] {
        lock.lock()
        defer { lock.unlock() }

        let dropped: [Element] = backlogEntries.map(\.element)
        backlogEntries.removeAll()

        return dropped
    }

    // MARK: - Private

    /// Registers the subscriber and hands it the backlog, all under one lock.
    /// The yields happen INSIDE the critical section on purpose:
    /// `Continuation.yield` never blocks, and doing
    /// it outside would let a value yielded concurrently reach this subscriber
    /// BEFORE the backlog it is supposed to follow — the host would see the
    /// launch purchase after the live one.
    private func register(id: UUID, continuation: AsyncStream<Entry>.Continuation) {
        lock.lock()
        defer { lock.unlock() }
        continuations[id] = continuation
        pruneBacklogLocked()

        for entry in backlogEntries {
            continuation.yield(entry)
        }
        if backlog == .deliveredOnce {
            backlogEntries.removeAll()
        }
    }

    private func unregister(id: UUID) {
        lock.lock()
        continuations.removeValue(forKey: id)
        lock.unlock()
    }

    private func appendBacklogLocked(_ entry: Entry) {
        backlogEntries.append(entry)
        if let backlogLimit, backlogEntries.count > backlogLimit {
            backlogEntries.removeFirst(backlogEntries.count - backlogLimit)
        }
    }

    private func pruneBacklogLocked() {
        guard backlogLifetime.isFinite else { return }

        let deadline: Date = now().addingTimeInterval(-backlogLifetime)
        backlogEntries.removeAll { $0.addedAt < deadline }
    }
}
