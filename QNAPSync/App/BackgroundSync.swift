import BackgroundTasks
import OSLog
import UIKit

@MainActor
enum BackgroundSync {
    nonisolated static let identifier = "com.esven.nas-sync.processing"
    private static let log = Logger(subsystem: "com.esven.nas-sync", category: "BackgroundSync")

    static func register() {
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            Task { @MainActor in process(task) }
        }
        if !registered { log.error("Could not register background processing.") }
    }

    static func schedule() {
        guard AppModel.shared.account != nil else { return }
        let request = BGProcessingTaskRequest(identifier: identifier)
        request.requiresNetworkConnectivity = true
        request.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        do { try BGTaskScheduler.shared.submit(request) }
        catch { log.error("Background scheduling failed: \(error.localizedDescription, privacy: .public)") }
    }

    static func ensureScheduled() {
        BGTaskScheduler.shared.getPendingTaskRequests { requests in
            let hasRequest = requests.contains { $0.identifier == identifier }
            if !hasRequest { Task { @MainActor in schedule() } }
        }
    }

    static func cancel() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
    }

    private static func process(_ task: BGTask) {
        schedule()
        let operation = Task { @MainActor in
            let success = await AppModel.shared.execute()
            task.setTaskCompleted(success: success && !Task.isCancelled)
        }
        task.expirationHandler = { operation.cancel() }
    }
}

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        BackgroundSync.register()
        return true
    }
}
