//
//  UserManagerInterface.swift
//  Qonversion
//

import Foundation

/// The account a purchase report was sent under. An identify can link a new
/// external identity while keeping the same Qonversion uid.
struct UserIdentitySnapshot: Equatable, Sendable {
    let userId: String
    let revision: Int

    func followingOwner(_ owner: String?) -> Self {
        guard let owner, !owner.isEmpty, owner != userId else { return self }
        return Self(userId: owner, revision: revision + 1)
    }
}

/// Owns the user lifecycle: single-flight creation, identity linking, logout.
///
/// `obtainUser()` is the gate every data-sending flow (properties, purchases,
/// device, attribution) must pass before firing its request: it guarantees the
/// backend user exists, creating it at most once no matter how many callers
/// arrive concurrently, and — when an identify is pending — releases waiters
/// only after the identity has been sent.
protocol UserManagerInterface {

    /// Ensures the backend user exists and any pending identity is sent, then
    /// returns the current user. Concurrent callers share one in-flight
    /// creation request and all receive the same user. On creation failure the
    /// gate resets so the next caller retries.
    @discardableResult
    func obtainUser() async throws -> Qonversion.User

    /// Links the current user to the integrator's external user id.
    /// If the external id is already linked to another Qonversion user,
    /// the SDK switches to that user.
    @discardableResult
    func identify(_ externalId: String) async throws -> Qonversion.User

    /// Unlinks the current identity and returns the SDK to the install's
    /// original anonymous user, invalidating every user-scoped cache. When an
    /// identify moved the uid to another Qonversion user, that uid is restored
    /// as well — the original user owns the purchases made before the identify.
    /// A logout on a user that was never identified changes nothing.
    func logout() async

    /// Waits until no identify is in flight and the user pipeline settled.
    /// A failed identify is rethrown: the caller asked for a settled user and
    /// there is none, so answering for the previous one would be wrong.
    func awaitUserStability() async throws

    /// Switches the SDK to another Qonversion user (e.g. the resolved owner
    /// of restored transactions) and invalidates the user-scoped caches.
    func switchToUser(with uid: String, from session: UserIdentitySnapshot) async throws

    var identitySnapshot: UserIdentitySnapshot { get async }

    /// Returns up-to-date info about the current user from the backend.
    func userInfo() async throws -> Qonversion.User
}
