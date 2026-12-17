import Foundation
import WhoopStore

/// Runs on-device history retention at most once a day, off the launch path.
enum LocalHistoryMaintenance {
    private static let lastAtKey = "pulse.historyRetention.lastAt"
    private static let interval: TimeInterval = 20 * 60 * 60
    private static let lock = NSLock()
    private static var scheduled = false

    static func scheduleIfDue(store: WhoopStore) {
        let now = Date().timeIntervalSince1970
        let last = UserDefaults.standard.double(forKey: lastAtKey)
        guard now - last >= interval else { return }
        lock.lock()
        if scheduled {
            lock.unlock()
            return
        }
        scheduled = true
        lock.unlock()
        Task.detached(priority: .utility) {
            do {
                try await store.retainLocalHistory(now: Int(now))
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastAtKey)
            } catch {
                lock.lock()
                scheduled = false
                lock.unlock()
                NSLog("Pulse history retention failed: \(error.localizedDescription)")
            }
        }
    }
}
