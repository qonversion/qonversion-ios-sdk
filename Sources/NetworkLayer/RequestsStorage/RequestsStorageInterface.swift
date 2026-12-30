//
//  RequestsStorageInterface.swift
//  Qonversion
//

import Foundation

protocol RequestsStorageInterface: Sendable {

    /// Auxiliary requests expire on user switch. Purchase reports stay
    /// bound to the reporting UID and survive a switch even while in flight.
    func append(_ request: StoredRequest, ifGenerationIs generation: Int)

    /// Removes a delivered request from the queue.
    func remove(_ request: StoredRequest)

    /// Atomically updates an existing entry. A stale generation cannot
    /// replace auxiliary requests belonging to a new user.
    func replace(_ request: StoredRequest, with replacement: StoredRequest, ifGenerationIs generation: Int)

    /// Drops every queued request the predicate matches, and only while the
    /// queue still belongs to the same user: entries appended after a clean()
    /// (user switch) are the new user's and no longer superseded by whatever
    /// the previous one delivered.
    func removeAll(ifGenerationIs generation: Int, where shouldRemove: @Sendable (StoredRequest) -> Bool)

    func fetchRequests() -> [StoredRequest]

    /// Bumped by every clean(). A replay working from a snapshot compares it
    /// to tell whether the queue it is draining still belongs to the current
    /// user.
    var cleanGeneration: Int { get }

    func clean()
}

extension RequestsStorageInterface {

    /// Enqueues against the generation the queue has right now — for callers
    /// that hold no earlier snapshot of it (there was no window in which a
    /// user switch could have happened behind their back).
    func append(_ request: StoredRequest) {
        append(request, ifGenerationIs: cleanGeneration)
    }

    func removeAll(where shouldRemove: @Sendable (StoredRequest) -> Bool) {
        removeAll(ifGenerationIs: cleanGeneration, where: shouldRemove)
    }
}
