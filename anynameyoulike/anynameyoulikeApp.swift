import SwiftUI
import UserNotifications

final class NotificationPresenter: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    /// Routes a tap on a notification.
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        // Called off from the lock screen, without opening the app.
        if response.actionIdentifier == ArrivalAlert.cancelAction {
            await MainActor.run { Shared.arrival.cancel() }
        }
    }
}

@main
struct anynameyoulikeApp: App {
    @Environment(\.scenePhase) private var phase

    private let presenter = NotificationPresenter()

    init() {
        UNUserNotificationCenter.current().delegate = presenter
        UNUserNotificationCenter.current().setNotificationCategories(
            [ArrivalAlert.notificationCategory]
        )
        // Touched here on purpose: a region crossing can launch the app
        // straight into the background, and the alert has to be listening
        // before that launch finishes, not when a screen first appears.
        _ = Shared.arrival
        // Has to happen before launch finishes, or the scheduler rejects the
        // identifier for the rest of the process.
        CanvasBackground.register()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .onChange(of: phase) { _, now in
                    // Booked on the way out, since that is the only moment
                    // the system will actually run it from.
                    if now == .background { CanvasBackground.schedule() }
                }
        }
    }
}
