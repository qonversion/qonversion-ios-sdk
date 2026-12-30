//
//  UserChangesNotifier.swift
//  Qonversion
//

import Foundation

/// Teardown order declared rather than emergent: registration order depends on
/// which manager the graph happens to build first.
enum UserChangeTeardownPriority {

    /// Stop sending the previous user's queued requests first.
    static let outgoingQueue = 0

    /// Then the purchase bookkeeping, so a restore right after the switch can
    /// re-report the store transactions.
    static let purchaseBookkeeping = 10

    /// Then everything that is merely cached.
    static let cache = 20
}

/// A cache that must not survive a user switch (logout or identify resolving
/// to another user) registers itself as an observer.
protocol UserChangedObserver: AnyObject {
    /// The last moment the previous user's uid is still current: data queued
    /// under it has to be claimed here or never. The switch waits for this to
    /// return, so MUST NOT block — no network, no I/O. Synchronous handoff:
    /// snapshot what belongs to the outgoing user (uid included), take it out
    /// of the shared state before returning, then send it in the background.
    func userWillChange() async

    func userDidChange()

    /// The uid did not change, but the identity linked to it did (an identify
    /// that resolved to the current user). Nothing user-scoped is wiped; caches
    /// whose content depends on the identity refresh themselves. Synchronous
    /// and called before the identify settles. MUST NOT block.
    func userIdentityDidChange()

    /// Lower runs first. See ``UserChangeTeardownPriority``.
    var userChangeTeardownPriority: Int { get }
}

extension UserChangedObserver {

    func userWillChange() async {}

    func userIdentityDidChange() {}

    var userChangeTeardownPriority: Int { UserChangeTeardownPriority.cache }
}

/// Sendable: the will-change step is awaited from the user gate's actor, which
/// sends the notifier across that isolation boundary.
protocol UserChangesNotifierInterface: Sendable {
    func add(observer: UserChangedObserver)
    func notifyUserWillChange() async
    func notifyUserChanged()
    func notifyUserIdentityChanged()
}

// @unchecked: the observer list is lock-guarded.
final class UserChangesNotifier: UserChangesNotifierInterface, @unchecked Sendable {

    private struct WeakBox {
        weak var observer: UserChangedObserver?
    }

    private let lock = NSLock()
    private var boxes: [WeakBox] = []

    func add(observer: UserChangedObserver) {
        lock.lock()
        defer { lock.unlock() }

        boxes.removeAll { $0.observer == nil }
        guard !boxes.contains(where: { $0.observer === observer }) else { return }
        boxes.append(WeakBox(observer: observer))
    }

    /// Teardown order: by priority, then registration order. The index
    /// tiebreak is what makes it stable — Swift's sort is not.
    var registeredObservers: [UserChangedObserver] {
        lock.lock()
        let observers: [UserChangedObserver] = boxes.compactMap { $0.observer }
        lock.unlock()

        return observers
            .enumerated()
            .sorted { ($0.element.userChangeTeardownPriority, $0.offset) < ($1.element.userChangeTeardownPriority, $1.offset) }
            .map { $0.element }
    }

    /// Sequential on purpose: each observer must finish before the next runs.
    func notifyUserWillChange() async {
        let observers: [UserChangedObserver] = registeredObservers

        for observer in observers {
            await observer.userWillChange()
        }
    }

    func notifyUserChanged() {
        let observers: [UserChangedObserver] = registeredObservers

        observers.forEach { $0.userDidChange() }
    }

    func notifyUserIdentityChanged() {
        let observers: [UserChangedObserver] = registeredObservers

        observers.forEach { $0.userIdentityDidChange() }
    }
}
