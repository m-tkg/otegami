import Foundation
import GRDB
import OtegamiCore
import OtegamiStore

/// An already-delivered iOS push notification extracted from
/// `UNUserNotificationCenter.deliveredNotifications()`, reduced to the plain
/// `Sendable` fields `DeliveredNotificationReconciler` needs so reconciliation
/// logic stays in `SyncEngine` and is exercisable by `swift test` without
/// constructing `UNNotification` instances.
public struct DeliveredPushNotification: Equatable, Hashable, Sendable {
    public var identifier: String
    public var accountId: String
    public var uidNext: Int
    public var latestUid: Int64?
    public var identity: PushNotificationMessageIdentity?

    public init(
        identifier: String,
        accountId: String,
        uidNext: Int,
        latestUid: Int64? = nil,
        identity: PushNotificationMessageIdentity? = nil
    ) {
        self.identifier = identifier
        self.accountId = accountId
        self.uidNext = uidNext
        self.latestUid = latestUid
        self.identity = identity
    }
}

/// Decides which delivered push notifications in iOS Notification Center
/// correspond to messages that are already read, deleted, or moved/archived
/// out of INBOX, so the app can clear only handled notifications while
/// keeping notifications for messages that are still unread in INBOX (or not
/// yet locally synced).
public enum DeliveredNotificationReconciler {
    /// Returns the identifiers of delivered notifications that should be
    /// removed from Notification Center. Returns `[]` on any database read
    /// failure (including `0xDEAD10CC` suspension errors) so reconciliation
    /// degrades silently and retries on the next active pass.
    public static func identifiersToRemove(
        from notifications: [DeliveredPushNotification],
        database: AppDatabase
    ) async -> [String] {
        guard !notifications.isEmpty else { return [] }
        return (try? await database.dbWriter.read { db in
            try identifiersToRemove(from: notifications, db: db)
        }) ?? []
    }

    public static func identifiersToRemove(
        from notifications: [DeliveredPushNotification],
        db: Database
    ) throws -> [String] {
        var removable: [String] = []
        removable.reserveCapacity(notifications.count)
        for notification in notifications {
            if try shouldRemove(notification, db: db) {
                removable.append(notification.identifier)
            }
        }
        return removable
    }

    private enum IdentityMatch {
        case inInbox(MessageRecord)
        case outsideInbox(role: MailboxRoleRecord, message: MessageRecord)
        case notFound
    }

    private static func shouldRemove(_ notification: DeliveredPushNotification, db: Database) throws -> Bool {
        // 1. Deleted account — no reason to keep stale notifications around.
        guard try AccountRecord.exists(db, key: notification.accountId) else {
            return true
        }

        // 2. Locate the account's INBOX. If initial mailbox discovery hasn't
        // finished yet, keep the notification rather than guessing.
        guard let inbox = try MailboxRecord
            .filter(Column("accountId") == notification.accountId)
            .filter(Column("role") == MailboxRoleRecord.inbox.rawValue)
            .fetchOne(db),
            let inboxId = inbox.id
        else {
            return false
        }

        // 3. Direct `(INBOX, targetUID)` lookup. Runs before any relocation
        // trail lookup so a message restored to INBOX by `MessageRemoval.undo`
        // is evaluated by its live INBOX flags.
        let targetUid = PushNotificationActionExecutor.targetUID(
            uidNext: notification.uidNext,
            latestUid: notification.latestUid
        )
        if let message = try PushNotificationActionExecutor.fetchMessage(
            mailboxId: inboxId, uid: targetUid, db: db
        ) {
            return isHandledInInbox(message)
        }

        let targetUidInt64 = Int64(targetUid)
        let hasSyncedPastTargetUid = inbox.uidNext > targetUidInt64
            && (inbox.backfillLowerBound <= 1 || targetUidInt64 >= inbox.backfillLowerBound)

        // 4. Local relocation trail (`MessageRemoval.commit` moved/deleted the
        // message out of INBOX). If it was later unarchived back to INBOX
        // (with a synthetic negative UID), evaluate its live INBOX flags.
        if let trail = try MessageRelocationTrailRecord
            .filter(Column("accountId") == notification.accountId)
            .filter(Column("sourceMailboxId") == inboxId)
            .filter(Column("sourceUid") == targetUidInt64)
            .order(Column("id").desc)
            .fetchOne(db) {
            let trailIdentity = PushNotificationMessageIdentity(
                rowId: trail.messageRowId,
                headerMessageId: trail.headerMessageId
            )
            switch try lookupByIdentity(trailIdentity, accountId: notification.accountId, db: db) {
            case .inInbox(let message):
                return isHandledInInbox(message)
            case .outsideInbox, .notFound:
                return true
            }
        }

        // 5. Mailbox-independent identity stamped into `userInfo` by
        // `NotificationService` (`rowId` / `headerMessageId`).
        if let identity = notification.identity {
            switch try lookupByIdentity(identity, accountId: notification.accountId, db: db) {
            case .inInbox(let message):
                return isHandledInInbox(message)
            case .outsideInbox(let role, let message):
                if isHandledInInbox(message) {
                    return true
                }
                // Gmail's All Mail (`.all`) holds a copy of INBOX messages
                // too. If All Mail happened to sync this message before INBOX
                // synced past `targetUid` (and `rowId` wasn't the relocated
                // INBOX row), don't treat the `.all` copy alone as archived.
                if role == .all {
                    let matchedByRowId = identity.rowId != nil && message.id == identity.rowId
                    return matchedByRowId || hasSyncedPastTargetUid
                }
                return true
            case .notFound:
                // `rowId` is only stamped once `NotificationService` actually
                // synced the row into the shared DB; if that row (and any
                // INBOX copy with the same Message-ID) is gone, it was deleted.
                if identity.rowId != nil {
                    return true
                }
            }
        }

        // 6. Not found in INBOX, no trail, no resolved identity: if INBOX has
        // already synced past `targetUid` (within the locally synced window),
        // the message was archived/moved/deleted on another device and
        // reconciled out of local INBOX. Otherwise it hasn't been synced yet.
        return hasSyncedPastTargetUid
    }

    private static func isHandledInInbox(_ message: MessageRecord) -> Bool {
        message.flags.contains(.seen) || message.flags.contains(.deleted)
    }

    private static func lookupByIdentity(
        _ identity: PushNotificationMessageIdentity,
        accountId: String,
        db: Database
    ) throws -> IdentityMatch {
        let header = identity.headerMessageId?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        if let rowId = identity.rowId,
           let match = try fetchMessageWithRole(
               sql: """
                   SELECT message.*, mailbox.role AS mailboxRole
                   FROM message
                   JOIN mailbox ON mailbox.id = message.mailboxId
                   WHERE message.id = ? AND mailbox.accountId = ?
                   LIMIT 1
                   """,
               arguments: [rowId, accountId],
               db: db
           ) {
            if match.role == .inbox {
                return .inInbox(match.message)
            }
            // If another INBOX copy exists with the same header Message-ID
            // (e.g. Gmail unarchive created a new INBOX row), prefer it.
            if !header.isEmpty,
               let inboxCopy = try fetchInboxMessage(accountId: accountId, headerMessageId: header, db: db) {
                return .inInbox(inboxCopy)
            }
            return .outsideInbox(role: match.role, message: match.message)
        }

        guard !header.isEmpty else { return .notFound }

        if let match = try fetchMessageWithRole(
            sql: """
                SELECT message.*, mailbox.role AS mailboxRole
                FROM message
                JOIN mailbox ON mailbox.id = message.mailboxId
                WHERE mailbox.accountId = ?
                  AND message.messageId = ?
                ORDER BY CASE mailbox.role WHEN ? THEN 0 ELSE 1 END, message.id ASC
                LIMIT 1
                """,
            arguments: [accountId, header, MailboxRoleRecord.inbox.rawValue],
            db: db
        ) {
            if match.role == .inbox {
                return .inInbox(match.message)
            }
            return .outsideInbox(role: match.role, message: match.message)
        }

        return .notFound
    }

    private static func fetchInboxMessage(
        accountId: String,
        headerMessageId: String,
        db: Database
    ) throws -> MessageRecord? {
        try MessageRecord.fetchOne(
            db,
            sql: """
                SELECT message.*
                FROM message
                JOIN mailbox ON mailbox.id = message.mailboxId
                WHERE mailbox.accountId = ?
                  AND mailbox.role = ?
                  AND message.messageId = ?
                ORDER BY message.id ASC
                LIMIT 1
                """,
            arguments: [accountId, MailboxRoleRecord.inbox.rawValue, headerMessageId]
        )
    }

    private static func fetchMessageWithRole(
        sql: String,
        arguments: StatementArguments,
        db: Database
    ) throws -> (message: MessageRecord, role: MailboxRoleRecord)? {
        guard let row = try Row.fetchOne(db, sql: sql, arguments: arguments) else {
            return nil
        }
        let message = try MessageRecord(row: row)
        let roleRaw: String = row["mailboxRole"]
        let role = MailboxRoleRecord(rawValue: roleRaw) ?? .none
        return (message, role)
    }
}
