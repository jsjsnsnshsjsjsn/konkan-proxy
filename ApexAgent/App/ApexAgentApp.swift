//
//  ApexAgentApp.swift
//  ApexAgent
//
//  Entry point. Handles:
//    • SwiftData container injection
//    • deep links from the Share Extension / widget
//    • background upload session hand-off
//    • notification permission + foreground presentation
//

import SwiftUI
import SwiftData
import UserNotifications
import BackgroundTasks
// WidgetKit is kept for WidgetCenter.reloadAllTimelines(). The unsigned .ipa
// embeds no widget extension, so the calls are guarded — see reloadWidgets().
import WidgetKit

@main
struct ApexAgentApp: App {

    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var container = AppContainer.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(container)
                .environment(container.settings)
                .environment(container.transcriber)
                .environment(container.engine)
                .modelContainer(Persistence.container)
                .preferredColorScheme(.dark)
                .tint(Theme.Palette.brass)
                .onOpenURL { url in
                    container.handleDeepLink(url)
                }
                .task {
                    container.attachMemory()
                    await NotificationScheduler.requestAuthorizationIfNeeded()
                    await container.importer.importPending()
                }
        }
        .onChange(of: scenePhase) { _, phase in
            // The extension may have staged files while we were backgrounded.
            if phase == .active {
                Task { await container.importer.importPending() }
            }
        }
    }
}

// MARK: - Widget refresh

enum WidgetRefresh {

    /// Refreshes widget timelines, but only when a widget extension is actually
    /// bundled with the app.
    ///
    /// `WidgetCenter.shared.reloadAllTimelines()` with no widget extension is a
    /// no-op rather than a crash, but it is still a request for a surface that
    /// does not exist. Checking first keeps the app honest about what it ships:
    /// the unsigned .ipa deliberately carries no extensions, because each one
    /// needs its own registered App ID and a free-ID re-sign cannot cover them.
    static func reloadIfBundled() {
        guard let plugins = Bundle.main.builtInPlugInsURL,
              let contents = try? FileManager.default.contentsOfDirectory(atPath: plugins.path),
              !contents.isEmpty
        else { return }
        WidgetCenter.shared.reloadAllTimelines()
    }
}

// MARK: - App delegate

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        // Must happen before launch completes, or the identifier is never
        // registered and every scheduled request silently fails.
        BackgroundTaskRegistrar.register()
        NotificationCenter.default.addObserver(
            forName: .apexRunFinished,
            object: nil,
            queue: .main
        ) { _ in
            WidgetRefresh.reloadIfBundled()
        }
        return true
    }

    /// Background URLSession events (Gemini File API / E2B artifact downloads).
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        BackgroundUploadCoordinator.shared.storeCompletionHandler(completionHandler, for: identifier)
    }

    /// A long agent run (a 15-video batch, an `.ipa` build poll) may be
    /// suspended mid-flight. Schedule a processing task so the run can be
    /// resumed opportunistically while the app is in the background.
    func applicationDidEnterBackground(_ application: UIApplication) {
        scheduleResumeTask()
    }

    func application(_ application: UIApplication,
                     performFetchWithCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        Task {
            let before = AppContainer.shared.importer.pendingCount
            await AppContainer.shared.importer.importPending()
            completionHandler(before > 0 ? .newData : .noData)
        }
    }

    private func scheduleResumeTask() {
        let request = BGProcessingTaskRequest(identifier: BackgroundTaskID.resumeRun)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    func application(_ application: UIApplication,
                     configurationForConnecting connectingSceneSession: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
    }

    // Present banners even in the foreground: long agent runs finish while the
    // user is watching.
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound, .list]
    }
}

// MARK: - Run lifecycle notifications

extension Notification.Name {
    /// Posted on the main queue when an agent run reaches a terminal state.
    /// Widgets and the background scheduler both listen for it.
    static let apexRunFinished = Notification.Name("com.apexagent.app.runFinished")
}

// MARK: - Background task plumbing

enum BackgroundTaskID {
    /// Must also appear under `BGTaskSchedulerPermittedIdentifiers`
    /// in ApexAgent/Resources/Info.plist.
    static let resumeRun = "com.apexagent.app.resume-run"
}

enum BackgroundTaskRegistrar {

    /// Call from `didFinishLaunching` — before the app finishes launching,
    /// which is a hard requirement from BackgroundTasks.
    static func register() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: BackgroundTaskID.resumeRun,
            using: nil
        ) { task in
            guard let processing = task as? BGProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            handleResume(processing)
        }
    }

    private static func handleResume(_ task: BGProcessingTask) {
        // If the system gives us another window, we will be re-launched.
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: BackgroundTaskID.resumeRun)

        let work = Task { @MainActor in
            let container = AppContainer.shared
            await container.importer.importPending()
            await container.engine.resumeIfInterrupted()
            WidgetRefresh.reloadIfBundled()
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = { work.cancel() }
    }
}

// MARK: - Notifications

enum NotificationScheduler {

    static func requestAuthorizationIfNeeded() async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
    }

    /// Called when a long run finishes so the user knows even if backgrounded.
    static func notifyCompletion(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = String(body.prefix(180))
        content.sound = .default
        content.interruptionLevel = .timeSensitive

        let request = UNNotificationRequest(
            identifier: "run-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    static func notifyApprovalNeeded(tool: String, summary: String) {
        let content = UNMutableNotificationContent()
        content.title = "ApexAgent needs approval"
        content.body = "\(tool): \(summary)"
        content.sound = .default
        content.interruptionLevel = .timeSensitive
        content.categoryIdentifier = "approval"

        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: "approval-\(UUID().uuidString)",
                                  content: content, trigger: nil)
        )
    }
}
