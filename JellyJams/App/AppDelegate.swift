#if os(iOS) || os(tvOS)
import Intents
import UIKit

/// UIKit application-lifecycle plumbing for SwiftUI: answers in-app classic
/// Siri intent routing (``MediaIntentHandler``) on both iOS and tvOS, and on
/// iOS receives system wakeups for background download event delivery
/// (``DownloadSession``).
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        switch intent {
        case is INPlayMediaIntent:
            MediaIntentHandler()
        default:
            nil
        }
    }

    #if os(iOS)
    /// The system waking the app to deliver background download events. The
    /// handler is held until ``DownloadSession``'s delegate reports event
    /// delivery is finished — calling it early lets the system suspend the
    /// app mid-delivery.
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard identifier == DownloadSession.backgroundIdentifier else {
            completionHandler()
            return
        }
        DownloadSession.storeBackgroundEventsCompletionHandler(completionHandler)
    }
    #endif
}
#endif
