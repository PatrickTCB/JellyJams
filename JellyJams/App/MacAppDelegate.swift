#if os(macOS)
import AppKit

/// AppKit application-lifecycle plumbing for SwiftUI. Observes Handoff
/// continuations at the AppKit layer so a continuation that never reaches
/// SwiftUI's `onContinueUserActivity` still leaves a trace. It only logs:
/// returning false leaves the activity for SwiftUI to handle.
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, willContinueUserActivityWithType userActivityType: String) -> Bool {
        handoverLogger.notice("[Handoff] AppKit willContinue type=\(userActivityType, privacy: .public)")
        return false
    }

    func application(
        _ application: NSApplication,
        continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        handoverLogger.notice("[Handoff] AppKit continue type=\(userActivity.activityType, privacy: .public) userInfo=\(String(describing: userActivity.userInfo), privacy: .public)")
        return false
    }

    func application(_ application: NSApplication, didFailToContinueUserActivityWithType userActivityType: String, error: any Error) {
        handoverLogger.error("[Handoff] AppKit didFailToContinue type=\(userActivityType, privacy: .public) error=\(String(describing: error), privacy: .public)")
    }
}
#endif
