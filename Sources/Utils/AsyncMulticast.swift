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

    private struct BacklogEntry {
        let element: Element
        let addedAt: Date
        // Cleared once it has run: a replayed value must not report a second
        // delivery.
        var onDelivery: (@Sendable () -> Void)?
    }

    let backlog: MulticastBacklog
    let backlogLifetime: TimeInterval
    private let backlogLimit: Int?
    private let now: @Sendable () -> Date
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<Element>.Continuation] = [:]
    private var backlogEntries: [BacklogEntry] = []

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
        return AsyncStream(bufferingPolicy: bufferingPolicy) { [weak self] continuation in
            guard let self else {
                continuation.finish()
                return
            }
            let id = UUID()
            self.register(id: id, continuation: continuation)

            continuation.onTermination = { [weak self] _ in
                self?.unregister(id: id)
            }
        }
    }

    /// Broadcasts to every subscriber listening right now; with none, the
    /// backlog policy decides what happens to the value. `onDelivery` runs
    /// once, when the value first reaches a subscriber — never for a value
    /// that expires or is evicted before that.
    func yield(_ element: Element, onDelivery: (@Sendable () -> Void)? = nil) {
        lock.lock()
        pruneBacklogLocked()
        let active: [AsyncStream<Element>.Continuation] = Array(continuations.values)
        let isDelivered: Bool = !active.isEmpty
        let addedAt: Date = now()

        switch backlog {
        case .dropped:
            break
        case .replayed:
            let hook: (@Sendable () -> Void)? = isDelivered ? nil : onDelivery
            let entry = BacklogEntry(element: element, addedAt: addedAt, onDelivery: hook)
            appendBacklogLocked(entry)
        case .deliveredOnce:
            if !isDelivered {
                let entry = BacklogEntry(element: element, addedAt: addedAt, onDelivery: onDelivery)
                appendBacklogLocked(entry)
            }
        }
        lock.unlock()

        active.forEach { $0.yield(element) }
        if isDelivered {
            onDelivery?()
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
    private func register(id: UUID, continuation: AsyncStream<Element>.Continuation) {
        lock.lock()
        continuations[id] = continuation
        pruneBacklogLocked()

        var hooks: [@Sendable () -> Void] = []
        switch backlog {
        case .dropped:
            break
        case .replayed:
            for index in backlogEntries.indices {
                continuation.yield(backlogEntries[index].element)
                if let hook = backlogEntries[index].onDelivery {
                    hooks.append(hook)
                    backlogEntries[index].onDelivery = nil
                }
            }
        case .deliveredOnce:
            let handedOver: [BacklogEntry] = backlogEntries
            backlogEntries.removeAll()
            handedOver.forEach { entry in
                continuation.yield(entry.element)
                if let hook = entry.onDelivery {
                    hooks.append(hook)
                }
            }
        }
        lock.unlock()

        // Outside the lock: a delivery hook is caller code and may take locks
        // or touch storage of its own.
        hooks.forEach { $0() }
    }

    private func unregister(id: UUID) {
        lock.lock()
        continuations.removeValue(forKey: id)
        lock.unlock()
    }

    private func appendBacklogLocked(_ entry: BacklogEntry) {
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
