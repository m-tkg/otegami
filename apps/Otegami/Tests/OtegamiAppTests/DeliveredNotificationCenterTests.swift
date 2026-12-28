import Foundation
import GRDB
import OtegamiCore
import OtegamiStore
import SyncEngine
import Testing
@testable import Otegami

private final class FakeDeliveredNotificationCenter: DeliveredNotificationManaging, @unchecked Sendable {
    private let lock = NSLock()
    private var delivered: [DeliveredPushNotification]
    private(set) var removedBatches: [[String]] = []

    init(delivered: [DeliveredPushNotification]) {
        self.delivered = delivered
    }

    func deliveredPushNotifications() async -> [DeliveredPushNotification] {
        lock.withLock { delivered }
    }

    func removeDeliveredNotifications(withIdentifiers identifiers: [String]) {
        lock.withLock {
            removedBatches.append(identifiers)
            let removedSet = Set(identifiers)
            delivered.removeAll { removedSet.contains($0.identifier) }
        }
    }
}

@Suite("DeliveredNotificationCenter")
struct DeliveredNotificationCenterTests {
    @Test("makeDeliveredPushNotification parses payload and stamped identity")
    func parsesPayloadAndIdentity() {
        let userInfo: [AnyHashable: Any] = [
            "accountId": "acct-1",
            "uidNext": 43,
            "latestUid": 42,
            PushNotificationMessageIdentity.rowIdKey: NSNumber(value: 7),
            PushNotificationMessageIdentity.headerMessageIdKey: "<id@otegami.test>",
        ]

        let parsed = DeliveredNotificationCenter.makeDeliveredPushNotification(
            identifier: "notif-1",
            userInfo: userInfo
        )

        #expect(parsed == DeliveredPushNotification(
            identifier: "notif-1",
            accountId: "acct-1",
            uidNext: 43,
            latestUid: 42,
            identity: PushNotificationMessageIdentity(rowId: 7, headerMessageId: "<id@otegami.test>")
        ))
    }

    @Test("makeDeliveredPushNotification ignores non-push notifications without accountId/uidNext")
    func ignoresNonPushNotifications() {
        #expect(DeliveredNotificationCenter.makeDeliveredPushNotification(identifier: "other", userInfo: [:]) == nil)
        #expect(DeliveredNotificationCenter.makeDeliveredPushNotification(identifier: "other", userInfo: ["accountId": "acct-1"]) == nil)
    }

    @Test("reconcile removes only handled notifications and leaves unread ones intact")
    func reconcileRemovesOnlyHandledNotifications() async throws {
        let database = try AppDatabase.makeInMemory()
        let account = AccountRecord(
            displayName: "Test",
            email: "user@otegami.test",
            authType: .password,
            kind: .generic,
            imapHost: "localhost",
            imapPort: 1143,
            imapSecurity: .plain,
            imapUsername: "user@otegami.test"
        )
        try await database.dbWriter.write { db in
            try account.insert(db)
            var inbox = MailboxRecord(
                accountId: account.id, path: "INBOX", displayPath: "INBOX", role: .inbox, uidValidity: 1, uidNext: 50
            )
            try inbox.insert(db)
            let date = Date(timeIntervalSince1970: 1_700_000_000)
            var unread = MessageRecord(
                mailboxId: inbox.id!, uid: 41, messageId: "<u@otegami.test>",
                date: date, internalDate: date, flagsRaw: MessageFlags([]).rawValue
            )
            try unread.insert(db)
            var read = MessageRecord(
                mailboxId: inbox.id!, uid: 42, messageId: "<r@otegami.test>",
                date: date, internalDate: date, flagsRaw: MessageFlags([.seen]).rawValue
            )
            try read.insert(db)
        }

        let fakeCenter = FakeDeliveredNotificationCenter(delivered: [
            DeliveredPushNotification(identifier: "keep-unread", accountId: account.id, uidNext: 42, latestUid: 41),
            DeliveredPushNotification(identifier: "remove-read", accountId: account.id, uidNext: 43, latestUid: 42),
            DeliveredPushNotification(identifier: "remove-archived-remotely", accountId: account.id, uidNext: 45, latestUid: 44),
        ])

        await DeliveredNotificationCenter.reconcile(database: database, notificationCenter: fakeCenter)

        #expect(fakeCenter.removedBatches == [["remove-read", "remove-archived-remotely"]])
        #expect(await fakeCenter.deliveredPushNotifications().map(\.identifier) == ["keep-unread"])
    }

    @Test("reconcile is a no-op when there are no delivered notifications")
    func reconcileNoOpWhenEmpty() async throws {
        let database = try AppDatabase.makeInMemory()
        let fakeCenter = FakeDeliveredNotificationCenter(delivered: [])

        await DeliveredNotificationCenter.reconcile(database: database, notificationCenter: fakeCenter)

        #expect(fakeCenter.removedBatches.isEmpty)
    }
}
