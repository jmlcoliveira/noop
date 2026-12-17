import BackgroundTasks
import CryptoKit
import Foundation
import Network
import SwiftUI
import UIKit
import WhoopStore

@MainActor
final class PulseCloudBackupCoordinator: ObservableObject {
    static let shared = PulseCloudBackupCoordinator()
    static var localWorkInProgress: () -> Bool = { false }

    struct PrepareStatus: Equatable {
        var headline: String
        var fraction: Double
        var bytesWritten: Int64

        var percent: Int { Int((min(1, max(0, fraction)) * 100).rounded(.down)) }
    }

    enum Activity: Equatable {
        case account
        case checking
        case preparing(PrepareStatus)
        case uploading(Int?)
        case downloading
        case deleting

        var headline: String {
            switch self {
            case .account: String(localized: "Updating account…")
            case .checking: String(localized: "Checking backups…")
            case .preparing(let status): status.headline
            case .uploading(nil): String(localized: "Waiting to upload…")
            case .uploading: String(localized: "Uploading backup…")
            case .downloading: String(localized: "Downloading and verifying backup…")
            case .deleting: String(localized: "Deleting cloud data…")
            }
        }

        /// 0...1 when this activity has a real amount of work, so the screen can show a bar.
        var progressFraction: Double? {
            switch self {
            case .preparing(let status): return status.fraction
            case .uploading(let percent?): return Double(percent) / 100
            default: return nil
            }
        }

        var progressPercent: Int? {
            switch self {
            case .preparing(let status): return status.percent
            case .uploading(let percent?): return percent
            default: return nil
            }
        }
    }

    private struct Preferences: Codable {
        var accountID: String?
        var verifiedEmail: Bool?
        var generation: Int?
        var automatic = false
        var wifiOnly = true
        var lastSuccess: Date?
        var fingerprint: String?
        var nextAttempt: Date?
        var failures = 0
        var pending: PulseCloudPendingUpload?
        var protection: CloudBackupProtection?
        var abandonedUpload: AbandonedUpload?
        var deletingBackupsFromGeneration: Int?
        var deletionStarted = false
    }

    private struct AbandonedUpload: Codable, Equatable {
        let id: String
        let accountID: String
        let generation: Int
    }

    private static let preferencesKey = "pulse.cloud.preferences.v1"
    private static let installationIDKey = "pulse.cloud.installation.v1"
    private static let daily: TimeInterval = 24 * 60 * 60

    @Published private(set) var email: String?
    @Published private(set) var emailVerified = false
    @Published private(set) var signInMethods: Set<PulseCloudSignInMethod> = []
    @Published private var googleLink: PulseGoogleLink?
    @Published private(set) var state: PulseCloudState?
    @Published private(set) var activity: Activity?
    @Published private(set) var errorMessage: String?
    @Published private(set) var message: String?
    @Published private var preferences = Preferences()
    @Published private(set) var hasPendingRestore = false
    @Published private(set) var restoreOutcome: CloudBackupSnapshot.RestoreOutcome?
    @Published private(set) var hasRecoveryCode = false

    var configured: Bool { PulseCloudAuth.apiKey != nil }
    var automatic: Bool { preferences.automatic }
    var protection: CloudBackupProtection { preferences.protection ?? .recoveryKey }
    var canBackUp: Bool {
        (!protection.requiresRecoveryKey || hasRecoveryCode) && (state?.supports(protection) ?? true)
    }
    var wifiOnly: Bool { preferences.wifiOnly }
    var lastSuccess: Date? { preferences.lastSuccess }
    var pendingRetry: Date? { preferences.failures > 0 ? preferences.nextAttempt : nil }
    var deletionStarted: Bool { preferences.deletionStarted }
    var googleLinkEmail: String? { googleLink?.email }
    var backupsDeletionPending: Bool { preferences.deletingBackupsFromGeneration != nil }
    var canCancelUpload: Bool {
        if case .uploading = activity { return true }
        return false
    }
    var activeHere: Bool {
        guard let generation = preferences.generation else { return false }
        guard let state else { return true }
        return state.activeDeviceId == installationID && state.generation == generation
    }

    private let defaults = UserDefaults.standard
    private let auth = PulseCloudAuth()
    private let googleSignIn = PulseGoogleSignIn()
    private let api = PulseCloudAPI()
    private let wifiMonitor = NWPathMonitor(requiredInterfaceType: .wifi)
    private var wifiAvailable: Bool?
    private var account: PulseCloudAccount?
    private var cachedCredential: PulseCloudCredential?
    private var installationID: String?
    private var sessionLoaded = false
    private var partProgress: [Int: Double] = [:]
    private var failedUploadID: String?
    private var backupClaimed = false
    private var backgroundEndedBackup = false
    private var continuedTaskBox: AnyObject?

    private init() {
        installationID = defaults.string(forKey: Self.installationIDKey)
        if let bytes = defaults.data(forKey: Self.preferencesKey),
           let saved = try? JSONDecoder().decode(Preferences.self, from: bytes) {
            preferences = saved
        }
        hasPendingRestore = CloudBackupSnapshot.hasPendingRestore
        PulseCloudPendingUpload.cleanOrphans(keeping: preferences.pending?.id)
    }

    func appBecameActive() {
        #if DEBUG
        if CommandLine.arguments.contains("--backup-now") {
            Task { await backupNow() }
        }
        #endif
        guard configured else { return }
        loadSession()
        refreshRestoreStatus()
        guard shouldRunAutomatically else { return }
        if wifiOnly { monitorWiFi() }
        Task { await runAutomaticBackupIfDue() }
    }

    func refreshRestoreStatus() {
        hasPendingRestore = CloudBackupSnapshot.hasPendingRestore
        restoreOutcome = CloudBackupSnapshot.lastRestoreOutcome
    }

    func updateBackgroundSchedule() {
        loadSession()
        guard shouldRunAutomatically else {
            PulseCloudBackupScheduler.cancel()
            return
        }
        // Allow the OS-owned upload to finish before asking for another processing wake.
        let fallback = preferences.pending == nil ? Date() : Date().addingTimeInterval(60 * 60)
        PulseCloudBackupScheduler.schedule(after: max(preferences.nextAttempt ?? fallback, fallback))
    }

    func runAutomaticBackupIfDue(survivesLock: Bool = true) async {
        loadSession()
        guard shouldRunAutomatically, activity == nil, !backupClaimed,
              preferences.nextAttempt.map({ $0 <= Date() }) ?? true else {
            updateBackgroundSchedule()
            return
        }
        if survivesLock {
            backupClaimed = true
            activity = .checking
            errorMessage = nil
            message = nil
            if await PulseCloudBackupScheduler.submitUserContinuation(force: false) { return }
            await performUserBackup(force: false, claimed: true)
            return
        }
        await performUserBackup(force: false)
    }

    func screenOpened() async {
        loadSession()
        #if DEBUG
        if CommandLine.arguments.contains("--backup-now") {
            Task { await backupNow() }
        }
        #endif
        if account != nil && wifiOnly { monitorWiFi() }
        if account != nil && !deletionStarted { await refresh() }
        refreshRestoreStatus()
        if activity == nil, let pending = preferences.pending,
           await PulseCloudTransfers.shared.contains(id: pending.id),
           activity == nil, preferences.pending?.id == pending.id {
            activity = .uploading(nil)
        }
    }

    func signIn(email: String, password: String, create: Bool) async {
        await withActivity(.account) {
            let credential = try await self.auth.authenticate(email: email, password: password, create: create)
            try await self.adoptSignIn(credential)
            if create && !self.deletionStarted {
                try await self.auth.sendVerification(idToken: credential.idToken)
                self.message = String(localized: "Verification email sent.")
            }
        }
    }

    func continueWithGoogle() async {
        await withActivity(.account) {
            self.googleLink = nil
            switch try await self.googleAuthentication() {
            case .signedIn(let credential):
                try await self.adoptSignIn(credential)
            case .confirmPassword(let link):
                self.googleLink = link
            }
        }
    }

    func completeGoogleLink(password: String) async {
        await withActivity(.account) {
            guard let link = self.googleLink else { return }
            let existing = try await self.auth.authenticate(email: link.email, password: password, create: false)
            let linked: PulseCloudCredential
            do {
                linked = try await self.auth.linkGoogle(link, to: existing)
            } catch {
                self.googleLink = nil
                throw error
            }
            self.googleLink = nil
            try await self.adoptSignIn(linked)
        }
    }

    func cancelGoogleLink() {
        guard activity == nil else { return }
        googleLink = nil
        errorMessage = nil
    }

    func addPassword(_ password: String) async -> Bool {
        await withActivity(.account) {
            guard let account = self.account, !self.deletionStarted,
                  self.signInMethods == [.google] else { throw LocalActionError.signInRequired }
            let fresh = try await self.reauthenticateWithGoogle(account)
            let current = try await self.auth.resolveAccountMethods(fresh)
            guard current.account.signInMethods?.contains(.password) == false else {
                try self.use(current, installationID: self.ensureInstallationID())
                throw LocalActionError.passwordAlreadySet
            }
            let linked = try await self.auth.addPassword(password, to: current)
            try self.use(linked, installationID: self.ensureInstallationID())
            self.message = String(localized: "Password sign-in added. Your email is already verified with Google.")
        }
    }

    func sendVerification() async {
        await withActivity(.account) {
            let credential = try await self.credential()
            try await self.auth.sendVerification(idToken: credential.idToken)
            self.message = String(localized: "Verification email sent.")
        }
    }

    func resetPassword(email: String) async {
        await withActivity(.account) {
            try await self.auth.sendPasswordReset(email: email)
            self.message = String(localized: "If that email has a Pulse account, a password reset link has been sent.")
        }
    }

    func refresh() async {
        await withActivity(.checking) {
            let credential = try await self.credential(force: !self.emailVerified)
            if let resolved = try? await self.auth.resolveAccountMethods(credential), let installationID = self.installationID {
                try self.use(resolved, installationID: installationID)
            }
            guard credential.emailVerified else { return }
            try await self.loadRemoteState(token: credential.idToken)
        }
    }

    func setWifiOnly(_ value: Bool) {
        guard activity == nil else { return }
        preferences.wifiOnly = value
        persist()
        if value { monitorWiFi() }
        updateBackgroundSchedule()
    }

    func setAutomatic(_ value: Bool) {
        guard activity == nil, activeHere, !hasPendingRestore else { return }
        guard !value || (canBackUp && !backupsDeletionPending) else { return }
        preferences.automatic = value
        if value { preferences.nextAttempt = nil }
        persist()
        updateBackgroundSchedule()
        if value { Task { await runAutomaticBackupIfDue() } }
    }

    func storedRecoveryCode() throws -> String? {
        guard let account else { return nil }
        return try CloudBackupKeychain.load(accountID: account.id)?.code
    }

    func enableBackup(
        protection: CloudBackupProtection, using recoveryKey: CloudBackupRecoveryKey?, reviewed: PulseCloudState
    ) async -> Bool {
        await withActivity(.checking) {
            guard !self.hasPendingRestore, !self.deletionStarted else { return }
            let credential = try await self.credential()
            let current = try await self.api.state(token: credential.idToken)
            self.accept(current)
            guard current.supports(protection) else { throw PulseCloudAPIError.protectionUnavailable }
            guard current.generation == reviewed.generation,
                  current.activeDeviceId == reviewed.activeDeviceId,
                  current.backups.first?.id == reviewed.backups.first?.id else {
                throw LocalActionError.backupsChanged
            }
            let device = try self.deviceIdentity()
            // Save the code before claiming so a Keychain failure cannot move the active device.
            try self.saveRecoveryKeyIfRequired(recoveryKey, protection: protection, accountID: credential.account.id)
            let claimed = try await self.api.claim(device: device, generation: current.generation, token: credential.idToken)
            self.preferences.generation = claimed.generation
            self.preferences.protection = protection
            self.preferences.automatic = true
            self.preferences.nextAttempt = nil
            self.preferences.failures = 0
            self.preferences.fingerprint = nil
            self.persist()
            self.accept(claimed)
            self.updateBackgroundSchedule()
        }
    }

    func changeBackupProtection(
        to protection: CloudBackupProtection, using recoveryKey: CloudBackupRecoveryKey?, reviewed: PulseCloudState
    ) async -> Bool {
        await withActivity(.checking) {
            guard self.activeHere, !self.hasPendingRestore, !self.deletionStarted,
                  !self.backupsDeletionPending else { throw LocalActionError.backupsChanged }
            guard !protection.requiresRecoveryKey || recoveryKey != nil else {
                throw PulseCloudAPIError.recoveryKeyMissing
            }
            let credential = try await self.credential()
            let current = try await self.api.state(token: credential.idToken)
            self.accept(current)
            guard current.supports(protection) else { throw PulseCloudAPIError.protectionUnavailable }
            guard self.activeHere, current.generation == reviewed.generation,
                  current.activeDeviceId == reviewed.activeDeviceId else { throw LocalActionError.backupsChanged }
            if let pending = self.preferences.pending, await PulseCloudTransfers.shared.contains(id: pending.id) {
                throw PulseCloudAPIError.service(status: 409, code: "upload_in_progress")
            }
            if let pending = self.preferences.pending,
               let committed = current.backups.first(where: pending.matches) {
                self.finishUpload(committed, pending: pending)
            }
            let device = try self.deviceIdentity()
            await self.stopPendingUpload()
            try await self.abortAbandonedUpload(device: device, credential: credential)
            try self.saveRecoveryKeyIfRequired(recoveryKey, protection: protection, accountID: credential.account.id)
            self.preferences.protection = protection
            self.preferences.fingerprint = nil
            self.preferences.failures = 0
            self.preferences.nextAttempt = nil
            self.persist()
            self.updateBackgroundSchedule()
        }
    }

    private func saveRecoveryKeyIfRequired(
        _ key: CloudBackupRecoveryKey?, protection: CloudBackupProtection, accountID: String
    ) throws {
        guard protection.requiresRecoveryKey else { return }
        guard let key else { throw PulseCloudAPIError.recoveryKeyMissing }
        try CloudBackupKeychain.save(key, accountID: accountID)
        hasRecoveryCode = true
    }

    func backupNow() async {
        guard activity == nil, !backupClaimed else { return }
        backupClaimed = true
        activity = .checking
        errorMessage = nil
        message = nil
        if await PulseCloudBackupScheduler.submitUserContinuation(force: true) { return }
        await performUserBackup(force: true, claimed: true)
    }

    /// Runs the backup on this process. A started backup also takes a background assertion so a
    /// brief lock does not suspend it immediately. On iOS 26 and later, Back up now prefers a
    /// continued-processing task, which is what keeps the work alive after the phone locks.
    func performUserBackup(force: Bool, claimed: Bool = false) async -> Bool {
        if !claimed {
            guard activity == nil, !backupClaimed else { return false }
        }
        backupClaimed = true
        let assertion = PulseCloudBackgroundAssertion()
        assertion.begin()
        defer { assertion.end() }
        let ok = await withActivity(.checking, reportRetry: true, alreadyActive: true) {
            try await self.performBackup(force: force)
        }
        backupClaimed = false
        updateBackgroundSchedule()
        return ok
    }

    @available(iOS 26, *)
    func attachContinuedTask(_ task: BGContinuedProcessingTask?) {
        continuedTaskBox = task
    }

    func noteBackgroundExpired() {
        guard backupClaimed else { return }
        backgroundEndedBackup = true
    }

    func uploadByteCount(for percent: Int) -> Int64? {
        guard let size = preferences.pending?.size else { return nil }
        return Int64((Double(size) * Double(percent) / 100).rounded())
    }

    func prepareByteCount() -> Int64? {
        if case .preparing(let status) = activity { return status.bytesWritten }
        return nil
    }

    private func applyBuildProgress(_ update: CloudBackupBuildProgress) {
        guard backupClaimed || activity != nil else { return }
        let status = PrepareStatus(
            headline: Self.headline(for: update.step),
            fraction: update.fraction,
            bytesWritten: update.bytesWritten)
        activity = .preparing(status)
        publishContinued(status)
    }

    private func publishContinued(_ status: PrepareStatus) {
        guard #available(iOS 26, *), let task = continuedTaskBox as? BGContinuedProcessingTask else { return }
        task.progress.totalUnitCount = 1000
        task.progress.completedUnitCount = Int64((status.fraction * 1000).rounded())
        let size = status.bytesWritten > 0
            ? ByteCountFormatter.string(fromByteCount: status.bytesWritten, countStyle: .file) : ""
        let subtitle = size.isEmpty ? "\(status.percent)%" : "\(status.percent)% · \(size)"
        task.updateTitle(status.headline, subtitle: subtitle)
    }

    private static func headline(for step: CloudBackupBuildStep) -> String {
        switch step {
        case .opening: String(localized: "Opening your Pulse history")
        case .heartRate: String(localized: "Copying workout heart rate")
        case .estimatedHeartRate: String(localized: "Copying estimated heart rate")
        case .sleepIntervals: String(localized: "Copying sleep heart-rate intervals")
        case .scores: String(localized: "Copying scores and sessions")
        case .measurements: String(localized: "Copying measurements")
        case .history: String(localized: "Copying other history")
        case .checking: String(localized: "Checking the backup")
        case .packing: String(localized: "Packing the backup")
        case .compressing: String(localized: "Compressing the backup")
        case .finishing: String(localized: "Finishing the backup")
        }
    }

    func cancelUpload() async {
        guard case .uploading = activity else { return }
        activity = .checking
        await stopPendingUpload()
        preferences.nextAttempt = Date().addingTimeInterval(Self.daily)
        persist()
        activity = nil
        message = String(localized: "Upload stopped on this iPhone. Refresh to check which backups were saved.")
        updateBackgroundSchedule()
    }

    func restore(
        _ backup: PulseCloudBackup, using recoveryKey: CloudBackupRecoveryKey?
    ) async -> Bool {
        await withActivity(.downloading) {
            guard !self.hasPendingRestore, let state = self.state, !self.deletionStarted else { return }
            guard !backup.protection.requiresRecoveryKey || recoveryKey != nil else {
                throw PulseCloudAPIError.recoveryKeyMissing
            }
            try self.requireTransferNetwork()
            let credential = try await self.credential()
            let directory = try CloudBackupFiles.makeWorkingDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let file = try await self.api.download(backup, into: directory, maxBytes: state.maxBackupBytes,
                                                   token: credential.idToken, wifiOnly: self.wifiOnly)
            let stage = Task.detached(priority: .utility) {
                try CloudBackupSnapshot.stageRestore(from: file, sha256: backup.sha256, using: recoveryKey,
                                                     protection: backup.protection)
            }
            try await withTaskCancellationHandler(operation: { try await stage.value }, onCancel: {
                stage.cancel()
            })
            self.refreshRestoreStatus()
            // An older backup might have used an earlier recovery code. Preserve the active key.
            if let recoveryKey, backup.protection.requiresRecoveryKey, !self.activeHere || !self.hasRecoveryCode {
                try CloudBackupKeychain.save(recoveryKey, accountID: credential.account.id)
                self.hasRecoveryCode = true
            }
            self.preferences.nextAttempt = Date().addingTimeInterval(Self.daily)
            self.persist()
            self.updateBackgroundSchedule()
        }
    }

    func deleteBackups() async {
        await withActivity(.deleting, stopsUpload: true) {
            guard !self.hasPendingRestore, !self.deletionStarted else { return }
            guard let generation = self.preferences.generation else { throw PulseCloudAPIError.deviceConflict }
            self.preferences.automatic = false
            self.preferences.deletingBackupsFromGeneration = generation
            self.persist()
            self.updateBackgroundSchedule()
            await self.stopPendingUpload()
            let credential = try await self.credential()
            let newGeneration = try await self.api.deleteBackups(
                device: self.deviceIdentity(), generation: generation, token: credential.idToken)
            self.completeBackupDeletion(generation: newGeneration)
            if let current = self.state {
                self.state = PulseCloudState(activeDeviceId: current.activeDeviceId, generation: newGeneration,
                                             backups: [], maxBackupBytes: current.maxBackupBytes,
                                             supportedBackupProtections: current.supportedBackupProtections)
            }
        }
    }

    func deleteAccount(using method: PulseCloudSignInMethod, password: String = "") async -> Bool {
        let deleted = await withActivity(.deleting, stopsUpload: true) {
            guard let account = self.account, !self.hasPendingRestore else { return }
            guard let fresh = try await self.reauthenticateForDeletion(account, method: method, password: password) else {
                try self.clearSession()
                self.message = String(localized: "Cloud backups were deleted. Your local data is still on this iPhone.")
                return
            }
            try self.auth.requireSameAccount(fresh, as: account)
            self.preferences.automatic = false
            self.persist()
            self.updateBackgroundSchedule()
            await self.stopPendingUpload()
            if !self.deletionStarted {
                // Delete encrypted data before deleting the only credential that can authorize it.
                try await self.api.deleteAccount(token: fresh.idToken)
                self.preferences.deletionStarted = true
                self.persist()
                self.state = nil
            }
            try await self.auth.deleteAccount(idToken: fresh.idToken)
            try self.clearSession()
            self.message = String(localized: "Pulse account deleted. Your local data is still on this iPhone.")
        }
        if !deleted, activity == nil, let pending = preferences.pending,
           await PulseCloudTransfers.shared.contains(id: pending.id),
           activity == nil, preferences.pending?.id == pending.id {
            activity = .uploading(nil)
        }
        return deleted
    }

    func signOut() async {
        await withActivity(.account, stopsUpload: true) {
            self.preferences.automatic = false
            self.persist()
            self.updateBackgroundSchedule()
            await self.stopPendingUpload()
            try self.clearSession(preservePendingDeletion: self.deletionStarted)
            self.message = String(localized: "Signed out. Your local data is still on this iPhone.")
        }
    }

    func uploadProgress(_ upload: PulseCloudUploadTask, fraction: Double) {
        guard let pending = preferences.pending, pending.id == upload.backupID,
              pending.protection == protection,
              failedUploadID != upload.backupID, fraction.isFinite,
              activity == nil || canCancelUpload else { return }
        let clipped = min(1, max(0, fraction))
        let overall: Double
        if case .part(let number) = upload.kind, let parts = pending.parts {
            partProgress[number] = clipped
            let uploaded = parts.reduce(0.0) { total, part in
                let fraction = pending.receivedParts?.contains(part.number) == true ? 1 : partProgress[part.number] ?? 0
                return total + Double(part.size) * fraction
            }
            overall = min(0.99, uploaded / Double(pending.size))
        } else {
            overall = clipped
        }
        let progress = Activity.uploading(Int(overall * 20) * 5)
        if progress != activity { activity = progress }
    }

    func uploadCompleted(
        _ upload: PulseCloudUploadTask, result: Result<PulseCloudUploadReceipt, any Error>
    ) -> (() async -> Void)? {
        guard var pending = preferences.pending, pending.id == upload.backupID,
              pending.generation == preferences.generation, pending.protection == protection else { return nil }
        switch result {
        case .success(.backup(let backup)) where pending.matches(backup):
            if canCancelUpload { activity = nil }
            finishUpload(backup, pending: pending)
            updateBackgroundSchedule()
        case .success(.part):
            guard case .part(let number) = upload.kind, pending.parts?.contains(where: { $0.number == number }) == true
            else { return nil }
            guard pending.receivedParts?.insert(number).inserted == true else { return nil }
            preferences.pending = pending
            persist()
            partProgress.removeValue(forKey: number)
            if pending.allPartsReceived, failedUploadID != pending.id {
                return { await self.completeMultipartAfterParts(id: pending.id) }
            }
        case .success(.backup):
            return uploadFailed(PulseCloudAPIError.invalidResponse, pending: pending)
        case .failure(let error):
            return uploadFailed(error, pending: pending)
        }
        return nil
    }

    private func uploadFailed(_ error: any Error, pending: PulseCloudPendingUpload) -> (() async -> Void)? {
        let cloudError = error as? PulseCloudAPIError
        let discard = cloudError?.shouldDiscardUpload == true
        if failedUploadID == pending.id, !discard && cloudError?.needsDeviceReview != true { return nil }
        failedUploadID = pending.id
        if discard {
            rememberAbandonedUpload(pending)
            preferences.pending = nil
        }
        recordFailure(error, retry: true)
        updateBackgroundSchedule()
        if !pending.isMultipart {
            if discard { pending.discard() }
            if canCancelUpload { activity = nil }
            return nil
        }
        return {
            await PulseCloudTransfers.shared.cancel(id: pending.id)
            if discard { pending.discard() }
            if self.failedUploadID == pending.id, self.canCancelUpload { self.activity = nil }
        }
    }

    private var shouldRunAutomatically: Bool {
        configured && account != nil && preferences.automatic && preferences.generation != nil
            && !hasPendingRestore && !deletionStarted && !backupsDeletionPending
            && defaults.string(forKey: "noop.acceptedTermsVersion") == Terms.currentVersion
    }

    @discardableResult
    private func withActivity(
        _ operation: Activity, reportRetry: Bool = false, stopsUpload: Bool = false,
        alreadyActive: Bool = false, run: () async throws -> Void
    ) async -> Bool {
        guard activity == nil || alreadyActive || (stopsUpload && canCancelUpload) else { return false }
        activity = operation
        errorMessage = nil
        message = nil
        defer { if !canCancelUpload { activity = nil } }
        do {
            try await run()
            return true
        } catch is CancellationError {
            if backgroundEndedBackup {
                backgroundEndedBackup = false
                errorMessage = String(localized: "iOS stopped the backup before it finished. Start it again.")
            }
            return false
        } catch {
            recordFailure(error, retry: reportRetry)
            return false
        }
    }

    private func performBackup(force: Bool) async throws {
        guard defaults.string(forKey: "noop.acceptedTermsVersion") == Terms.currentVersion else { return }
        guard activeHere, !hasPendingRestore, !deletionStarted else { throw PulseCloudAPIError.deviceConflict }
        guard !backupsDeletionPending else { return }
        guard let generation = preferences.generation else { throw PulseCloudAPIError.deviceConflict }
        if let pending = preferences.pending, pending.protection == protection,
           await PulseCloudTransfers.shared.contains(id: pending.id),
           preferences.pending?.id == pending.id {
            activity = .uploading(nil)
            return
        }
        if deferAutomaticBackupIfNeeded(force: force) { return }
        guard ProcessInfo.processInfo.thermalState != .critical else { throw LocalActionError.thermalLimit }
        try requireTransferNetwork()
        let initialCredential = try await credential()
        let current = try await api.state(token: initialCredential.idToken)
        accept(current)
        guard current.supports(protection) else { throw PulseCloudAPIError.protectionUnavailable }
        let device = try deviceIdentity()
        guard current.activeDeviceId == device.id, current.generation == generation else {
            throw PulseCloudAPIError.deviceConflict
        }
        try await abortAbandonedUpload(device: device, credential: initialCredential)
        if let pending = preferences.pending {
            if let backup = current.backups.first(where: pending.matches) {
                finishUpload(backup, pending: pending)
                if !force { return }
            } else if (!force || pending.isMultipart), pending.generation == generation,
                      pending.protection == protection, pending.retainedFilesExist {
                try await enqueue(pending, device: device)
                return
            } else {
                await stopPendingUpload()
                try await abortAbandonedUpload(device: device, credential: initialCredential)
            }
        }
        if deferAutomaticBackupIfNeeded(force: force) { return }
        guard ProcessInfo.processInfo.thermalState != .critical else { throw LocalActionError.thermalLimit }
        let protection = self.protection
        let key: CloudBackupRecoveryKey?
        if protection.requiresRecoveryKey {
            guard let savedKey = try CloudBackupKeychain.load(accountID: initialCredential.account.id) else {
                throw PulseCloudAPIError.recoveryKeyMissing
            }
            key = savedKey
        } else {
            key = nil
        }
        let priorFingerprint = preferences.fingerprint
        let maxBytes = current.maxBackupBytes
        let cancel = CloudBackupCancelFlag()
        let preparation = Task.detached(priority: .utility) { () throws -> PulseCloudPendingUpload? in
            let directory = try CloudBackupFiles.makeWorkingDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            guard let prepared = try CloudBackupSnapshot.prepareIfChanged(
                in: directory, using: key, protection: protection,
                previousFingerprint: force ? nil : priorFingerprint,
                progress: { update in
                    Task { @MainActor in
                        PulseCloudBackupCoordinator.shared.applyBuildProgress(update)
                    }
                },
                isCancelled: { cancel.isCancelled }
            ) else { return nil }
            guard prepared.byteCount > 0, prepared.byteCount <= maxBytes else { throw PulseCloudAPIError.tooLarge }
            var pending = PulseCloudPendingUpload(
                id: UUID().uuidString.lowercased(), generation: generation,
                size: prepared.byteCount, sha256: prepared.sha256, fingerprint: prepared.fingerprint,
                storedProtection: protection)
            try pending.retain(file: prepared.fileURL)
            return pending
        }
        let pending = try await withTaskCancellationHandler(operation: { try await preparation.value }, onCancel: {
            cancel.cancel()
            preparation.cancel()
        })
        if Task.isCancelled {
            pending?.discard()
            throw CancellationError()
        }
        guard let pending else {
            preferences.nextAttempt = Date().addingTimeInterval(Self.daily)
            preferences.failures = 0
            persist()
            return
        }
        preferences.pending = pending
        preferences.nextAttempt = nil
        persist()
        try await enqueue(pending, device: device)
    }

    /// Automatic backup still defers for Low Power Mode, serious/critical thermal pressure, and
    /// in-progress local work. It no longer waits for external power / charging.
    private func deferAutomaticBackupIfNeeded(force: Bool) -> Bool {
        guard !force else { return false }
        let process = ProcessInfo.processInfo
        guard process.isLowPowerModeEnabled || process.thermalState == .serious
                || process.thermalState == .critical || Self.localWorkInProgress() else {
            return false
        }
        preferences.nextAttempt = Date().addingTimeInterval(60 * 60)
        persist()
        return true
    }

    private func enqueue(_ pending: PulseCloudPendingUpload, device: PulseCloudDevice) async throws {
        let uploadCredential = try await credential(force: true)
        try await requireAccountProtectionSupport(for: pending, token: uploadCredential.idToken)
        try Task.checkCancellation()
        failedUploadID = nil
        partProgress.removeAll()
        if let parts = pending.parts {
            let status: PulseCloudMultipartStatus
            do {
                status = try await api.startMultipart(pending, device: device, token: uploadCredential.idToken)
            } catch let error as PulseCloudAPIError where error.shouldDiscardUpload {
                rememberAbandonedUpload(pending)
                preferences.pending = nil
                persist()
                pending.discard()
                throw error
            }
            try Task.checkCancellation()
            if let completed = status.backup {
                guard pending.matches(completed) else { throw PulseCloudAPIError.invalidResponse }
                finishUpload(completed, pending: pending)
                return
            }
            var current = pending
            try current.accept(status)
            preferences.pending = current
            preferences.nextAttempt = nil
            persist()
            if current.allPartsReceived {
                enqueueMultipartCompletion(current, device: device, token: uploadCredential.idToken)
            } else {
                activity = .uploading(nil)
                for part in parts where current.receivedParts?.contains(part.number) == false {
                    let request = api.partRequest(part, upload: current, device: device, token: uploadCredential.idToken)
                    PulseCloudTransfers.shared.enqueue(request, file: current.file(for: part.number),
                        upload: PulseCloudUploadTask(backupID: current.id, kind: .part(part.number)), wifiOnly: wifiOnly)
                }
            }
        } else {
            let request = api.uploadRequest(pending, device: device, token: uploadCredential.idToken)
            activity = .uploading(nil)
            PulseCloudTransfers.shared.enqueue(request, file: pending.fileURL,
                upload: PulseCloudUploadTask(backupID: pending.id, kind: .direct), wifiOnly: wifiOnly)
        }
    }

    private func enqueueMultipartCompletion(_ pending: PulseCloudPendingUpload, device: PulseCloudDevice, token: String) {
        let request = api.completeMultipartRequest(pending, device: device, token: token)
        activity = .uploading(100)
        PulseCloudTransfers.shared.enqueue(request, file: pending.completionFile,
            upload: PulseCloudUploadTask(backupID: pending.id, kind: .complete), wifiOnly: wifiOnly)
    }

    private func completionReady(id: String) -> Bool {
        preferences.pending?.id == id && preferences.pending?.allPartsReceived == true && failedUploadID != id
            && preferences.pending?.protection == protection
            && (activity == nil || canCancelUpload) && activeHere && !hasPendingRestore
            && !deletionStarted && !backupsDeletionPending
            && defaults.string(forKey: "noop.acceptedTermsVersion") == Terms.currentVersion
    }

    private func completeMultipartAfterParts(id: String) async {
        guard completionReady(id: id), let pending = preferences.pending else { return }
        activity = .uploading(100)
        do {
            let credential = try await credential()
            try await requireAccountProtectionSupport(for: pending, token: credential.idToken)
            guard completionReady(id: id) else { return }
            enqueueMultipartCompletion(pending, device: try deviceIdentity(), token: credential.idToken)
        } catch {
            guard completionReady(id: id) else { return }
            await uploadFailed(error, pending: pending)?()
        }
    }

    private func requireAccountProtectionSupport(for pending: PulseCloudPendingUpload, token: String) async throws {
        guard pending.protection == .account else { return }
        let current = try await api.state(token: token)
        guard preferences.pending?.id == pending.id, protection == pending.protection else { throw CancellationError() }
        accept(current)
        guard current.supports(.account) else { throw PulseCloudAPIError.protectionUnavailable }
        guard activeHere, pending.generation == current.generation else { throw PulseCloudAPIError.deviceConflict }
    }

    private func finishUpload(_ backup: PulseCloudBackup, pending: PulseCloudPendingUpload) {
        preferences.pending = nil
        preferences.lastSuccess = backup.createdAt
        preferences.fingerprint = pending.fingerprint
        preferences.failures = 0
        preferences.nextAttempt = Date().addingTimeInterval(Self.daily)
        persist()
        partProgress.removeAll()
        failedUploadID = nil
        pending.discard()
        errorMessage = nil
        if let state {
            // The service owns retention. Refresh the list on the next visit to the screen.
            self.state = PulseCloudState(activeDeviceId: state.activeDeviceId, generation: state.generation,
                backups: PulseCloudBackupPolicy.history(afterSaving: backup, previous: state.backups),
                maxBackupBytes: state.maxBackupBytes, supportedBackupProtections: state.supportedBackupProtections)
        }
    }

    private func stopPendingUpload() async {
        guard let pending = preferences.pending else { return }
        rememberAbandonedUpload(pending)
        preferences.pending = nil
        persist()
        partProgress.removeAll()
        failedUploadID = nil
        await PulseCloudTransfers.shared.cancel(id: pending.id)
        pending.discard()
        if let current = try? await credential(), let device = try? deviceIdentity() {
            try? await abortAbandonedUpload(device: device, credential: current)
        }
    }

    private func rememberAbandonedUpload(_ pending: PulseCloudPendingUpload) {
        guard let accountID = preferences.accountID else { return }
        preferences.abandonedUpload = AbandonedUpload(id: pending.id, accountID: accountID,
                                                       generation: pending.generation)
    }

    private func abortAbandonedUpload(device: PulseCloudDevice, credential: PulseCloudCredential) async throws {
        guard let abandoned = preferences.abandonedUpload, abandoned.accountID == credential.account.id else { return }
        if abandoned.generation == preferences.generation {
            try await api.abortUpload(id: abandoned.id, generation: abandoned.generation,
                                      device: device, token: credential.idToken)
        }
        guard preferences.abandonedUpload == abandoned else { return }
        preferences.abandonedUpload = nil
        persist()
    }

    private func loadSession() {
        guard !sessionLoaded, let installationID, configured else { return }
        do {
            let loaded = try PulseCloudSecureStore.load(PulseCloudAccount.self, name: installationID)
            // A restored preferences domain alone is insufficient to resume a backup session.
            if loaded?.id == preferences.accountID {
                account = loaded
                email = loaded?.email
                if let loaded {
                    emailVerified = preferences.verifiedEmail == true
                    signInMethods = loaded.signInMethods ?? []
                    hasRecoveryCode = (try? CloudBackupKeychain.load(accountID: loaded.id)) != nil
                }
            }
            sessionLoaded = true
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func credential(force: Bool = false) async throws -> PulseCloudCredential {
        loadSession()
        guard let account, let installationID else { throw LocalActionError.signInRequired }
        if !force, let cachedCredential, cachedCredential.expiresAt.timeIntervalSinceNow > 5 * 60 {
            return cachedCredential
        }
        let credential = try await auth.refresh(account)
        try use(credential, installationID: installationID)
        return credential
    }

    private func googleAuthentication(existingOnly: Bool = false) async throws -> PulseGoogleResult {
        let authorization = try await auth.googleAuthorization()
        let requestURI = try await googleSignIn.authorize(authorization)
        return try await auth.authenticateGoogle(requestURI: requestURI, sessionID: authorization.sessionID,
                                                 existingOnly: existingOnly)
    }

    private func reauthenticateWithGoogle(_ account: PulseCloudAccount) async throws -> PulseCloudCredential {
        guard case .signedIn(let fresh) = try await googleAuthentication(existingOnly: true) else {
            throw PulseCloudAuthError.differentAccount
        }
        try auth.requireSameAccount(fresh, as: account)
        return fresh
    }

    private func adoptSignIn(_ credential: PulseCloudCredential) async throws {
        let deviceWasRestored = try needsNewInstallationID()
        if deviceWasRestored { installationID = nil }
        if deviceWasRestored || preferences.accountID != credential.account.id {
            let oldPending = preferences.pending
            let pendingDeletion = preferences.accountID == credential.account.id && deletionStarted
            let abandoned = preferences.abandonedUpload.flatMap { $0.accountID == credential.account.id ? $0 : nil }
            preferences = Preferences(accountID: credential.account.id, abandonedUpload: abandoned,
                                      deletionStarted: pendingDeletion)
            persist()
            if let oldPending {
                await PulseCloudTransfers.shared.cancel(id: oldPending.id)
                oldPending.discard()
            }
            state = nil
        }
        try use(credential, installationID: ensureInstallationID())
        guard !deletionStarted, credential.emailVerified else { return }
        try await loadRemoteState(token: credential.idToken)
        if let resolved = try? await auth.resolveAccountMethods(credential) {
            try use(resolved, installationID: ensureInstallationID())
        }
        appBecameActive()
    }

    private func reauthenticateForDeletion(
        _ account: PulseCloudAccount, method: PulseCloudSignInMethod, password: String
    ) async throws -> PulseCloudCredential? {
        if method == .google {
            // Firebase may have completed the prior deletion after Pulse lost the response.
            if deletionStarted, try await confirmDeletedAccount(account) { return nil }
            return try await reauthenticateWithGoogle(account)
        }
        do {
            return try await auth.authenticate(email: account.email, password: password, create: false)
        } catch let signInError as PulseCloudAuthError where PulseCloudBackupPolicy.shouldProbeAccount(
            deletionStarted: deletionStarted, rejectedSignInCode: signInError.firebaseCode
        ) {
            // Firebase can commit deletion before its response reaches Pulse. A rejected password
            // alone is ambiguous, so confirm account status using the existing refresh credential.
            if try await confirmDeletedAccount(account) { return nil }
            throw signInError
        }
    }

    private func confirmDeletedAccount(_ account: PulseCloudAccount) async throws -> Bool {
        do {
            let refreshed = try await auth.refresh(account)
            if let installationID { try use(refreshed, installationID: installationID) }
            return false
        } catch let error as PulseCloudAuthError where
            PulseCloudBackupPolicy.accountUnavailableAfterDeletion(refreshFailureCode: error.firebaseCode) {
            return true
        }
    }

    private func use(_ incoming: PulseCloudCredential, installationID: String) throws {
        var credential = incoming
        credential.account.signInMethods = credential.signInMethods
        if account != credential.account {
            try PulseCloudSecureStore.save(credential.account, name: installationID)
        }
        if account?.id != credential.account.id {
            hasRecoveryCode = (try? CloudBackupKeychain.load(accountID: credential.account.id)) != nil
        }
        sessionLoaded = true
        account = credential.account
        cachedCredential = credential
        email = credential.account.email
        emailVerified = credential.emailVerified
        signInMethods = credential.signInMethods
        if preferences.verifiedEmail != emailVerified {
            preferences.verifiedEmail = emailVerified
            persist()
        }
    }

    private func loadRemoteState(token: String) async throws {
        let current = try await api.state(token: token)
        accept(current)
    }

    private func accept(_ current: PulseCloudState) {
        state = current
        if let requested = preferences.deletingBackupsFromGeneration {
            switch PulseCloudBackupPolicy.reconcileDeletion(
                requestedGeneration: requested, installationID: installationID,
                serverGeneration: current.generation, activeDeviceID: current.activeDeviceId
            ) {
            case .completed:
                // The Worker advances this device's generation when it commits the wipe.
                // Adopt the receipt even if the original DELETE response never arrived.
                completeBackupDeletion(generation: current.generation)
            case .superseded:
                preferences.deletingBackupsFromGeneration = nil
                persist()
            case .awaitingReceipt:
                break
            }
        }
        if preferences.generation != nil && !activeHere {
            preferences.automatic = false
            preferences.nextAttempt = nil
            preferences.abandonedUpload = nil
            invalidateStagedUpload()
            persist()
            updateBackgroundSchedule()
        }
    }

    private func completeBackupDeletion(generation: Int) {
        preferences.generation = generation
        preferences.deletingBackupsFromGeneration = nil
        preferences.abandonedUpload = nil
        preferences.fingerprint = nil
        preferences.lastSuccess = nil
        preferences.nextAttempt = nil
        preferences.failures = 0
        persist()
        message = String(localized: "Cloud backups deleted.")
    }

    private func clearSession(preservePendingDeletion: Bool = false) throws {
        let pendingDeletionAccount = preservePendingDeletion ? account?.id : nil
        let abandoned = preferences.abandonedUpload
        if let installationID { try PulseCloudSecureStore.remove(name: installationID) }
        if let account { try? CloudBackupKeychain.remove(accountID: account.id) }
        account = nil
        cachedCredential = nil
        email = nil
        emailVerified = false
        signInMethods = []
        hasRecoveryCode = false
        state = nil
        preferences = Preferences(accountID: pendingDeletionAccount, abandonedUpload: abandoned,
                                  deletionStarted: pendingDeletionAccount != nil)
        persist()
    }

    private func ensureInstallationID() -> String {
        if let installationID { return installationID }
        let id = UUID().uuidString.lowercased()
        defaults.set(id, forKey: Self.installationIDKey)
        installationID = id
        return id
    }

    private func deviceIdentity() throws -> PulseCloudDevice {
        let id = ensureInstallationID()
        let entry = "device." + id
        let existing = try PulseCloudSecureStore.load(PulseCloudDevice.self, name: entry)
        if let existing { return existing }
        let randomBytes = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        let key = randomBytes.map { String(format: "%02x", $0) }.joined()
        let device = PulseCloudDevice(id: id, key: key)
        try PulseCloudSecureStore.save(device, name: entry)
        return device
    }

    private func needsNewInstallationID() throws -> Bool {
        // iPhone migration can restore UserDefaults without restoring ThisDeviceOnly Keychain items.
        let keychainDevice = try installationID.flatMap {
            try PulseCloudSecureStore.load(PulseCloudDevice.self, name: "device." + $0)
        }
        return PulseCloudBackupPolicy.requiresReplacementInstallation(
            savedInstallationID: installationID, keychainDeviceID: keychainDevice?.id)
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(preferences) {
            defaults.set(data, forKey: Self.preferencesKey)
        }
    }

    private func recordFailure(_ error: any Error, retry: Bool) {
        errorMessage = error.localizedDescription
        if (error as? PulseCloudAPIError)?.needsDeviceReview == true {
            preferences.automatic = false
            preferences.generation = nil
            preferences.deletingBackupsFromGeneration = nil
            preferences.abandonedUpload = nil
            invalidateStagedUpload()
            preferences.nextAttempt = nil
            state = nil
        } else if (error as? PulseCloudAuthError)?.sessionExpired == true {
            preferences.automatic = false
            account = nil
            cachedCredential = nil
            email = nil
            emailVerified = false
            signInMethods = []
            hasRecoveryCode = false
            state = nil
            if let installationID { try? PulseCloudSecureStore.remove(name: installationID) }
        } else if let cloudError = error as? PulseCloudAPIError, cloudError.shouldPauseAutomatic {
            preferences.automatic = false
            preferences.nextAttempt = nil
            if case .service(410, "account_deleted") = cloudError {
                preferences.abandonedUpload = nil
                invalidateStagedUpload()
            }
        } else if retry {
            let delays: [TimeInterval] = [15 * 60, 60 * 60, 6 * 60 * 60, Self.daily]
            let delay = delays[min(preferences.failures, delays.count - 1)]
            preferences.failures = min(preferences.failures + 1, delays.count)
            preferences.nextAttempt = Date().addingTimeInterval(delay)
        }
        persist()
        if !preferences.automatic { updateBackgroundSchedule() }
    }

    private func invalidateStagedUpload() {
        guard let pending = preferences.pending else { return }
        preferences.pending = nil
        partProgress.removeAll()
        if canCancelUpload { activity = nil }
        Task {
            await PulseCloudTransfers.shared.cancel(id: pending.id)
            pending.discard()
        }
    }

    private func monitorWiFi() {
        guard wifiMonitor.pathUpdateHandler == nil else { return }
        wifiMonitor.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied
            Task { @MainActor in self?.wifiAvailable = available }
        }
        wifiMonitor.start(queue: DispatchQueue(label: "pulse.cloud.wifi"))
    }

    private func requireTransferNetwork() throws {
        guard wifiOnly else { return }
        monitorWiFi()
        if wifiAvailable == false { throw PulseCloudAPIError.wifiUnavailable }
        // If the monitor is still starting, URLSession independently enforces the link policy.
    }

    private enum LocalActionError: LocalizedError {
        case backupsChanged
        case passwordAlreadySet
        case signInRequired
        case thermalLimit

        var errorDescription: String? {
            switch self {
            case .backupsChanged: String(localized: "Your cloud backups changed. Review the updated list before continuing.")
            case .passwordAlreadySet: String(localized: "Your Pulse account already has a password.")
            case .signInRequired: String(localized: "Sign in to your Pulse account to continue.")
            case .thermalLimit: String(localized: "Wait for your iPhone to cool down before backing up.")
            }
        }
    }
}

/// Shared by the archive build and the task that is awaiting it. The SQLite progress handler
/// runs off the task, so cancellation has to be a flag the handler can see.
private final class CloudBackupCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func cancel() {
        lock.lock()
        value = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// Keeps a backup that is already running from being suspended the moment the phone locks.
/// The expiration handler only ends the assertion. Ending it does not throw away the partial archive;
/// a continued-processing task is what covers a long build after the screen turns off.
@MainActor
private final class PulseCloudBackgroundAssertion {
    private var id: UIBackgroundTaskIdentifier = .invalid

    func begin() {
        let task = UIApplication.shared.beginBackgroundTask(withName: "pulse.cloud.backup") { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
        let previous = id
        id = task
        if previous != .invalid { UIApplication.shared.endBackgroundTask(previous) }
    }

    func end() {
        let task = id
        id = .invalid
        guard task != .invalid else { return }
        UIApplication.shared.endBackgroundTask(task)
    }
}
