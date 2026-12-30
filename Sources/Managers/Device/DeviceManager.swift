//
//  DeviceManager.swift
//  Qonversion
//
//  Created by Suren Sarkisyan on 02.04.2024.
//

import Foundation

// @unchecked: the collect chain is guarded by chainLock; deps are thread-safe.
final class DeviceManager: DeviceManagerInterface, @unchecked Sendable {

    private let deviceInfoCollector: DeviceInfoCollectorInterface
    private let deviceService: DeviceServiceInterface
    private let logger: LoggerWrapper

    private let chainLock = NSLock()
    /// The last enqueued collect pass. A pass decides create-or-update from a
    /// snapshot the previous one has not persisted yet, so two of them running
    /// at once both see "no device" and create the row twice.
    private var lastCollect: Task<Void, Never>?
    /// Bumped by every user switch. A pass that started under the previous
    /// user must still reach the backend — that is the departing user's last
    /// report — but its snapshot must not be written back over the record the
    /// switch cleared, or the new user never gets a device row.
    private var deviceGeneration = 0
    // InternalConfig changes before observers run. Keep the uid paired with
    // its generation even in that window.
    private var reporter: DeviceServiceInterface

    init(deviceInfoCollector: DeviceInfoCollectorInterface, deviceService: DeviceServiceInterface, logger: LoggerWrapper) {
        self.deviceInfoCollector = deviceInfoCollector
        self.deviceService = deviceService
        self.reporter = deviceService.boundToCurrentUser()
        self.logger = logger
    }

    func collectDeviceInfo() async {
        await enqueueCollect().value
    }

    func collectAdvertisingId(userPropertiesManager: UserPropertiesManagerInterface) {
        let currentDevice: Device? = storedDevice(from: Result { try deviceService.currentDevice() })
        let advertisingId: String? = deviceInfoCollector.advertisingId()

        guard let advertisingId else {
            return logger.warning(LoggerInfoMessages.advertisingIdUnavailable.rawValue)
        }

        // The device may already have the IDFA from startup, before this explicit call.
        userPropertiesManager.setUserProperty(key: .advertisingId, value: advertisingId)

        guard currentDevice?.advertisingId != advertisingId else {
            return logger.info(LoggerInfoMessages.advertisingIdAlreadyCollected.rawValue)
        }

        Task {
            await collectDeviceInfo()
        }
    }

}

// MARK: - Private

extension DeviceManager {

    /// Chains onto the pass already queued, so the passes run one after
    /// another and each of them sees what the previous one persisted.
    private func enqueueCollect() -> Task<Void, Never> {
        chainLock.lock()
        defer { chainLock.unlock() }

        let previous: Task<Void, Never>? = lastCollect
        let task = Task<Void, Never> { [weak self] in
            await previous?.value
            await self?.performCollect()
        }
        lastCollect = task

        return task
    }

    private func performCollect() async {
        // A switch during collection must not change either the request uid
        // or the create/update decision for the departing user.
        let (generation, reporter, record) = chainLock.withLock {
            (deviceGeneration, self.reporter, Result { try deviceService.currentDevice() })
        }
        let currentDevice = storedDevice(from: record)
        let deviceInfo = await deviceInfoCollector.deviceInfo()
        if currentDevice == nil {
            return await create(deviceInfo: deviceInfo, reporter: reporter, generation: generation)
        }

        guard deviceInfo != currentDevice else { return }
        await update(deviceInfo: deviceInfo, reporter: reporter, generation: generation)
    }

    /// Checks the generation and writes in one step, so a switch landing
    /// between the two cannot let the write through.
    private func persist(_ deviceInfo: Device, ifGenerationIs generation: Int) throws {
        chainLock.lock()
        defer { chainLock.unlock() }

        guard deviceGeneration == generation else { return }

        try deviceService.save(device: deviceInfo)
    }

    /// Both paths persist the snapshot that was SENT, not the record the
    /// endpoint echoed back: the stored copy is only ever compared against the
    /// next local collection, and an echo differing in any field (a
    /// server-side advertising id, a normalised value, a truncated answer)
    /// would make that comparison non-empty on every launch from then on.
    private func create(deviceInfo: Device, reporter: DeviceServiceInterface, generation: Int) async {
        do {
            _ = try await reporter.create(device: deviceInfo)
            try persist(deviceInfo, ifGenerationIs: generation)
            return logger.info(LoggerInfoMessages.deviceCreated.rawValue)
        } catch {
            return logger.warning("Failed to create device: " + error.message)
        }
    }

    private func update(deviceInfo: Device, reporter: DeviceServiceInterface, generation: Int) async {
        do {
            _ = try await reporter.update(device: deviceInfo)
            try persist(deviceInfo, ifGenerationIs: generation)
            return logger.info(LoggerInfoMessages.deviceUpdated.rawValue)
        } catch {
            return logger.warning("Failed to update device: " + error.message)
        }
    }

    private func storedDevice(from result: Result<Device?, Error>) -> Device? {
        do {
            return try result.get()
        } catch {
            logger.error("Failed to load current device from storage: " + error.message)
            return nil
        }
    }
}

// MARK: - UserChangedObserver

extension DeviceManager: UserChangedObserver {

    func userDidChange() {
        chainLock.withLock {
            deviceGeneration += 1
            reporter = deviceService.boundToCurrentUser()
            // A queued pass must never see the old record in the new generation.
            deviceService.removeStoredDevice()
        }
        _ = enqueueCollect()
    }
}
