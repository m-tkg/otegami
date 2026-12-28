#if os(iOS)
import Foundation
import GRDB
import OtegamiStore
import SyncEngine
import UserNotifications

/// Abstracts the two `UNUserNotificationCenter` calls
/// `DeliveredNotificationCenter` needs so unit tests in `OtegamiAppTests` can
/// exercise payload parsing, reconciliation, and selective removal without
/// touching the real OS notification center.
protocol DeliveredNotificationManaging: Sendable {
    func deliveredPushNotifications() async -> [DeliveredPushNotification]
    func removeDeliveredNotifications(withIdentifiers identifiers: [String])
}

extension UNUserNotificationCenter: DeliveredNotificationManaging {
    func deliveredPushNotifications() async -> [DeliveredPushNotification] {
        let delivered = await deliveredNotifications()
        return delivered.compactMap { notification in
            DeliveredNotificationCenter.makeDeliveredPushNotification(
                identifier: notification.request.identifier,
                userInfo: notification.request.content.userInfo
            )
        }
    }
}

/// Clears already-delivered iOS push notifications whose underlying messages
/// have been read, deleted, or archived/moved out of INBOX — while leaving
/// notifications for still-unread (or not-yet-synced) INBOX messages intact.
enum DeliveredNotificationCenter {
    /// Extracts a `DeliveredPushNotification` from a `UNNotification`'s
    /// identifier and `userInfo`, reusing `AppDelegate.parsePayload(_:)` so
    /// payload parsing never drifts from tap/action handling. Returns `nil`
    /// for non-push notifications (which are left untouched).
    nonisolated static func makeDeliveredPushNotification(
        identifier: String,
        userInfo: [AnyHashable: Any]
    ) -> DeliveredPushNotification? {
        guard let payload = AppDelegate.parsePayload(userInfo) else { return nil }
        let identity = PushNotificationMessageIdentity(userInfo: userInfo)
        return DeliveredPushNotification(
            identifier: identifier,
            accountId: payload.accountId,
            uidNext: payload.uidNext,
            latestUid: payload.latestUid,
            identity: identity
        )
    }

    /// Queries delivered notifications, resolves which ones are now handled
    /// against `database`, and removes only those identifiers.
    ///
    /// Short-circuits before touching SQLite when Notification Center has no
    /// delivered push notifications, so observing DB writes while active adds
    /// no database read cost in the common case.
    static func reconcile(
        database: AppDatabase,
        notificationCenter: any DeliveredNotificationManaging = UNUserNotificationCenter.current()
    ) async {
        let delivered = await notificationCenter.deliveredPushNotifications()
        guard !delivered.isEmpty else { return }
        guard !Task.isCancelled else { return }

        let identifiersToRemove = await DeliveredNotificationReconciler.identifiersToRemove(
            from: delivered,
            database: database
        )
        guard !identifiersToRemove.isEmpty, !Task.isCancelled else { return }
        notificationCenter.removeDeliveredNotifications(withIdentifiers: identifiersToRemove)
    }

    /// Zero-row `ValueObservation` that triggers on initial subscription and
    /// on every commit touching the four tables `DeliveredNotificationReconciler`
    /// inspects (`account`, `mailbox`, `message`, `messageRelocationTrail`).
    /// Consumed with `.bufferingNewest(1)` so rapid sync batches coalesce into
    /// a single follow-up reconcile pass.
    static func makeObservation() -> ValueObservation<ValueReducers.Fetch<Void>> {
        ValueObservation.tracking(
            regions: [
                AccountRecord.all(),
                MailboxRecord.all(),
                MessageRecord.all(),
                MessageRelocationTrailRecord.all(),
            ],
            fetch: { _ in () }
        )
    }
}
#endif
