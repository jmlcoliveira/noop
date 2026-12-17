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
        registerContinuedProcessing()
    }

    /// Ask iOS to keep a backup the person just started running after the phone locks.
    /// Returns false when this iOS cannot do that, and the caller runs the backup in-process instead.
    static func submitUserContinuation(force: Bool) async -> Bool {
        guard #available(iOS 26, *) else { return false }
        pendingForce = force
        let request = BGContinuedProcessingTaskRequest(
            identifier: continuedSubmitIdentifier(),
            title: String(localized: "Backing up Pulse"),
            subtitle: String(localized: "Opening your Pulse history"))
        request.strategy = .fail
        do {
            if #available(iOS 27, *) {
                try await BGTaskScheduler.shared.submitTaskRequest(request)
            } else {
                try BGTaskScheduler.shared.submit(request)
            }
            return true
        } catch {
            NSLog("pulse cloud backup: continued processing was not accepted (%@)", error.localizedDescription)
            return false
        }
    }

    private static func registerContinuedProcessing() {
        guard #available(iOS 26, *) else { return }
        let identifier = BackgroundTaskIdentifier.identifier("pulsecloudbackup.continued.*")
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) { task in
            guard let continued = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            let completion = TaskCompletion(continued)
            let force = pendingForce
            let work = Task { @MainActor in
                PulseCloudBackupCoordinator.shared.attachContinuedTask(continued)
                let ok = await PulseCloudBackupCoordinator.shared.performUserBackup(force: force, claimed: true)
                PulseCloudBackupCoordinator.shared.attachContinuedTask(nil)
                completion.finish(success: ok)
            }
            continued.expirationHandler = {
                work.cancel()
                Task { @MainActor in PulseCloudBackupCoordinator.shared.noteBackgroundExpired() }
                completion.finish(success: false)
            }
        }
        if !registered {
            NSLog("pulse cloud backup: continued processing did not register")
        }
    }

    private static func continuedSubmitIdentifier() -> String {
        let registered = BackgroundTaskIdentifier.identifier("pulsecloudbackup.continued.*")
        let prefix = registered.hasSuffix(".*") ? String(registered.dropLast()) : registered + "."
        return prefix + UUID().uuidString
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
