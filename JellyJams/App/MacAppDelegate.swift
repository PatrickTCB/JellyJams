#if os(macOS)
import AppKit
import CoreSpotlight

/// AppKit application-lifecycle plumbing for SwiftUI. Activity continuations
/// are handled here rather than by SwiftUI's `onContinueUserActivity`, which
/// on macOS receives nothing: AppKit delivers the activity to the delegate
/// and SwiftUI drops it.
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, willContinueUserActivityWithType userActivityType: String) -> Bool {
        if userActivityType == CSSearchableItemActionType { return true }
        handoverLogger.notice("[Handoff] AppKit willContinue type=\(userActivityType, privacy: .public)")
        return userActivityType == PlaybackHandoff.activityType
    }

    func application(
        _ application: NSApplication,
        continue userActivity: NSUserActivity,
        restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void
    ) -> Bool {
        if userActivity.activityType == CSSearchableItemActionType {
            let services = AppServices.shared
            return services.linkRouter.handleSpotlight(userActivity, downloads: services.downloads)
        }
        handoverLogger.notice("[Handoff] AppKit continue type=\(userActivity.activityType, privacy: .public) userInfo=\(String(describing: userActivity.userInfo), privacy: .public)")
        guard userActivity.activityType == PlaybackHandoff.activityType else { return false }
        guard let payload = PlaybackHandoff.handoverPayload(from: userActivity) else {
            handoverLogger.error("[Handoff] Activity carries no handover payload; ignoring")
            return true
        }
        AppServices.shared.handover.receiveHandoff(payload)
        return true
    }

    func application(_ application: NSApplication, didFailToContinueUserActivityWithType userActivityType: String, error: any Error) {
        handoverLogger.error("[Handoff] AppKit didFailToContinue type=\(userActivityType, privacy: .public) error=\(String(describing: error), privacy: .public)")
    }
}
#endif
