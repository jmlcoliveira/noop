import BackgroundTasks
import Foundation

@MainActor
enum PulseCloudBackupScheduler {
    private static let taskIdentifier = BackgroundTaskIdentifier.identifier("pulsecloudbackup")
    private static var pendingForce = true

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            let completion = TaskCompletion(task)
            let work = Task { @MainActor in
                // This wake is already a background processing task. Asking for a second
                // continued-processing task from the background is rejected.
                await PulseCloudBackupCoordinator.shared.runAutomaticBackupIfDue(survivesLock: false)
                completion.finish(success: !Task.isCancelled)
            }
            task.expirationHandler = {
                work.cancel()
                Task { @MainActor in PulseCloudBackupCoordinator.shared.noteBackgroundExpired() }
                completion.finish(success: false)
            }
        }
    }

    /// Ask iOS to keep a backup the person just started running after the phone locks.
    /// Returns false when this install cannot do that, and the caller runs the backup in-process instead.
    ///
    /// The permitted entry is a wildcard. iOS only accepts a concrete identifier under that wildcard,
    /// and submitting one that was not registered asserts inside BackgroundTasks and aborts the process.
    /// AltStore rewrites the bundle id, so the baked wildcard no longer matches and this returns false.
    static func submitUserContinuation(force: Bool) async -> Bool {
        guard #available(iOS 26, *) else { return false }
        let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? []
        guard let wildcard = BackgroundTaskIdentifier.continuedProcessingTask(
            task: "pulsecloudbackup.continued.*",
            permitted: permitted,
            bundleIdentifier: Bundle.main.bundleIdentifier
        ) else {
            NSLog("pulse cloud backup: this install cannot keep a backup running after the phone locks")
            return false
        }
        let identifier = concreteIdentifier(wildcard: wildcard)
        pendingForce = force
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            guard let continued = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let completion = TaskCompletion(continued)
            let requestedForce = pendingForce
            let work = Task { @MainActor in
                PulseCloudBackupCoordinator.shared.attachContinuedTask(continued)
                let ok = await PulseCloudBackupCoordinator.shared.performUserBackup(force: requestedForce, claimed: true)
                PulseCloudBackupCoordinator.shared.attachContinuedTask(nil)
                completion.finish(success: ok)
            }
            continued.expirationHandler = {
                work.cancel()
                Task { @MainActor in PulseCloudBackupCoordinator.shared.noteBackgroundExpired() }
                completion.finish(success: false)
            }
        }
        guard registered else {
            NSLog("pulse cloud backup: continued processing did not register")
            return false
        }
        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier,
            title: String(localized: "Backing up Pulse"),
            subtitle: String(localized: "Opening your Pulse history"))
        request.strategy = .fail
        // submitTaskRequest asserts if it is called for an unregistered identifier, and iOS 27
        // asks that the call not run on the main thread. A rejection comes back as an error.
        let accepted: Bool = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                if #available(iOS 27, *) {
                    BGTaskScheduler.shared.submitTaskRequest(request) { error in
                        if let error {
                            NSLog("pulse cloud backup: continued processing was not accepted (%@)", error.localizedDescription)
                            continuation.resume(returning: false)
                        } else {
                            continuation.resume(returning: true)
                        }
                    }
                } else {
                    do {
                        try BGTaskScheduler.shared.submit(request)
                        continuation.resume(returning: true)
                    } catch {
                        NSLog("pulse cloud backup: continued processing was not accepted (%@)", error.localizedDescription)
                        continuation.resume(returning: false)
                    }
                }
            }
        }
        return accepted
    }

    private static func concreteIdentifier(wildcard: String) -> String {
        let prefix = wildcard.hasSuffix(".*") ? String(wildcard.dropLast()) : wildcard + "."
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        return prefix + suffix
    }

    static func schedule(after date: Date) {
        let request = BGProcessingTaskRequest(identifier: taskIdentifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = date
        cancel()
        try? BGTaskScheduler.shared.submit(request)
    }

    static func cancel() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: taskIdentifier)
    }

    private final class TaskCompletion: @unchecked Sendable {
        private let task: BGTask
        private let lock = NSLock()
        private var finished = false

        init(_ task: BGTask) { self.task = task }

        func finish(success: Bool) {
            lock.lock()
            defer { lock.unlock() }
            guard !finished else { return }
            finished = true
            task.setTaskCompleted(success: success)
        }
    }
}
