import Foundation

/// Keeps background task registration aligned with the installed app's permitted identifiers.
/// Sideloaders can rewrite CFBundleIdentifier while retaining this Info.plist list unchanged.
enum BackgroundTaskIdentifier {
    static func identifier(_ task: String, bundle: Bundle = .main) -> String {
        resolve(task, permitted: bundle.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String] ?? [],
                bundleIdentifier: bundle.bundleIdentifier)
    }

    static func resolve(_ task: String, permitted: [String], bundleIdentifier: String?) -> String {
        let expected = (bundleIdentifier ?? "com.noopapp.noop") + "." + task
        if permitted.contains(expected) { return expected }
        let matching = permitted.filter { $0.hasSuffix("." + task) }.sorted()
        return matching.first ?? expected
    }

    /// The continued-processing identifier this process may register, or nil when it must not submit one.
    ///
    /// AltStore rewrites the bundle id and leaves the baked permitted list behind. Registering the old
    /// id fails, and submitting anyway is an assertion inside BackgroundTasks
    /// (`_handleSubmissionWithoutRegistrationForTaskRequest`), which aborts the process. A missing result
    /// means the backup runs in the foreground instead.
    static func continuedProcessingTask(task: String, permitted: [String], bundleIdentifier: String?) -> String? {
        guard let bundleIdentifier, !bundleIdentifier.isEmpty else { return nil }
        let suffix = "." + task
        return permitted.first { $0.hasPrefix(bundleIdentifier + ".") && $0.hasSuffix(suffix) }
    }
}
