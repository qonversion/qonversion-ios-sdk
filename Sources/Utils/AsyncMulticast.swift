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

    /// The first subscriber reserves the value until it reads it. If that
    /// subscriber leaves first, the unread value waits again. For events the host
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
        let sequence: UInt64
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
    private var sequence: UInt64 = 0
    private var liveScope: String?
    private var discardedThrough: UInt64 = 0

    // A buffered event is not a delivery. Keep one reservation per event
    // until any live recipient reads it or the last recipient disconnects.
    private struct Reservation {
        let entry: Entry
        var recipients: Set<UUID>
    }
    private var unread: [UInt64: Reservation] = [:]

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

        return AsyncStream(unfolding: { [weak self] in
            var iterator = source.makeAsyncIterator()
            while let entry = await iterator.next(), !Task.isCancelled {
                // AsyncStream buffers cannot be emptied in place. Skip old
                // copies, including those a different reader already heard.
                if self?.isDiscarded(entry) == true { continue }
                guard let output = await transform(entry.element), !Task.isCancelled else { break }
                // A scope change can also occur during the projection.
                guard self?.didRead(entry, by: id) != false else {
                    if self?.isDiscarded(entry) == true { continue }
                    return nil
                }
                entry.delivery?.acknowledge()
                return output
            }
            continuation.finish()
            return nil
        }, onCancel: { continuation.finish() })
    }

    /// Broadcasts to every current subscriber. The first successful read runs
    /// onDelivery once, even if several subscribers read the same value.
    /// A scoped producer racing a switch gets its reservation back.
    @discardableResult
    func yield(_ element: Element, scope: String? = nil, onDelivery: (@Sendable () -> Void)? = nil) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let scope {
            guard liveScope == nil || liveScope == scope else { return false }
            liveScope = scope
        }
        pruneBacklogLocked()
        sequence += 1
        let entry = Entry(sequence: sequence, element: element, addedAt: now(), delivery: onDelivery.map(Delivery.init))
        if backlog == .replayed || (backlog == .deliveredOnce && continuations.isEmpty) {
            appendBacklogLocked(entry)
        }
        if !continuations.isEmpty { broadcastLocked(entry) }
        return true
    }

    private func broadcastLocked(_ entry: Entry) {
        if backlog == .deliveredOnce {
            unread[entry.sequence] = Reservation(entry: entry, recipients: Set(continuations.keys))
        }

        // Serialize the nonblocking enqueues so concurrent producers agree on
        // the order across subscribers. No delivery hook runs on this path.
        for (id, continuation) in continuations {
            enqueueLocked(entry, to: id, using: continuation)
        }
    }

    /// Drops what is waiting for a future subscriber, without touching the
    /// values already delivered. Returns the dropped elements so the caller can
    /// undo the bookkeeping it did when it yielded them.
    /// Changing the live scope also retires buffered deliveries. Only
    /// reservations no subscriber has acknowledged are returned.
    @discardableResult
    func clearBacklog(keepingLiveFor scope: String? = nil) -> [Element] {
        lock.lock()
        defer { lock.unlock() }

        var dropped: [Element] = backlogEntries.map(\.element)
        backlogEntries.removeAll()

        if let scope, scope != liveScope {
            liveScope = scope
            discardedThrough = sequence
            dropped.append(contentsOf: unread.values.map { $0.entry.element })
            unread.removeAll()
        }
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
            if backlog == .deliveredOnce {
                unread[entry.sequence] = Reservation(entry: entry, recipients: [id])
            }
            enqueueLocked(entry, to: id, using: continuation)
        }
        if backlog == .deliveredOnce {
            backlogEntries.removeAll()
        }
    }

    private func enqueueLocked(_ entry: Entry, to id: UUID, using continuation: AsyncStream<Entry>.Continuation) {
        // Respect explicitly bounded buffers without retaining evicted entries.
        if case .dropped(let dropped) = continuation.yield(entry), backlog == .deliveredOnce {
            unread[dropped.sequence]?.recipients.remove(id)
            if unread[dropped.sequence]?.recipients.isEmpty == true {
                unread.removeValue(forKey: dropped.sequence)
            }
        }
    }

    private func isDiscarded(_ entry: Entry) -> Bool {
        lock.withLock { entry.sequence <= discardedThrough }
    }

    private func didRead(_ entry: Entry, by id: UUID) -> Bool {
        guard backlog == .deliveredOnce else { return true }
        return lock.withLock {
            // Cancellation may have returned this reservation while the
            // projection was suspended. Never take it from its new recipient.
            guard continuations[id] != nil, entry.sequence > discardedThrough else { return false }
            unread.removeValue(forKey: entry.sequence)
            return true
        }
    }

    private func unregister(id: UUID) {
        lock.lock()
        defer { lock.unlock() }
        continuations.removeValue(forKey: id)
        guard backlog == .deliveredOnce else { return }

        var returned: [Entry] = []
        for key in Array(unread.keys) {
            guard unread[key]?.recipients.remove(id) != nil,
                  unread[key]?.recipients.isEmpty == true,
                  let reservation = unread.removeValue(forKey: key) else { continue }
            returned.append(reservation.entry)
        }
        guard !returned.isEmpty else { return }
        // A replacement may have subscribed while the departing reader
        // still owned these entries. It must not need to subscribe again.
        if !continuations.isEmpty {
            for entry in returned.sorted(by: { $0.sequence < $1.sequence }) {
                broadcastLocked(entry)
            }
            return
        }
        backlogEntries.append(contentsOf: returned)
        backlogEntries.sort { $0.sequence < $1.sequence }
        pruneBacklogLocked()
        trimBacklogLocked()
    }

    private func appendBacklogLocked(_ entry: Entry) {
        backlogEntries.append(entry)
        trimBacklogLocked()
    }

    private func trimBacklogLocked() {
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
