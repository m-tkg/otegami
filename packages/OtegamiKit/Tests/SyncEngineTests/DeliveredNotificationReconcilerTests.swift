import Foundation
import GRDB
import OtegamiCore
import OtegamiStore
import Testing
@testable import SyncEngine

@Suite("DeliveredNotificationReconciler")
struct DeliveredNotificationReconcilerTests {
    private struct Fixture {
        let database: AppDatabase
        let accountId: String
        let inboxId: Int64
        let archiveId: Int64?
        let allMailId: Int64?
        let trashId: Int64
        let junkId: Int64
    }

    private func makeFixture(
        gmail: Bool = false,
        inboxUidNext: Int64 = 100,
        backfillLowerBound: Int64 = 1
    ) throws -> Fixture {
        let database = try AppDatabase.makeInMemory()
        let account = AccountRecord(
            displayName: "Reconciler Test",
            email: "user@otegami.test",
            authType: .password,
            kind: gmail ? .gmail : .generic,
            imapHost: "localhost",
            imapPort: 1143,
            imapSecurity: .plain,
            imapUsername: "user@otegami.test"
        )
        let ids = try database.dbWriter.write { db -> (Int64, Int64?, Int64?, Int64, Int64) in
            try account.insert(db)
            var inbox = MailboxRecord(
                accountId: account.id,
                path: "INBOX",
                displayPath: "INBOX",
                role: .inbox,
                uidValidity: 1,
                uidNext: inboxUidNext,
                backfillLowerBound: backfillLowerBound
            )
            try inbox.insert(db)
            var trash = MailboxRecord(
                accountId: account.id, path: "Trash", displayPath: "Trash", role: .trash, uidValidity: 1
            )
            try trash.insert(db)
            var junk = MailboxRecord(
                accountId: account.id, path: "Junk", displayPath: "Junk", role: .junk, uidValidity: 1
            )
            try junk.insert(db)
            if gmail {
                var all = MailboxRecord(
                    accountId: account.id, path: "[Gmail]/All Mail", displayPath: "All Mail", role: .all, uidValidity: 1
                )
                try all.insert(db)
                return (inbox.id!, nil, all.id!, trash.id!, junk.id!)
            } else {
                var archive = MailboxRecord(
                    accountId: account.id, path: "Archive", displayPath: "Archive", role: .archive, uidValidity: 1
                )
                try archive.insert(db)
                return (inbox.id!, archive.id!, nil, trash.id!, junk.id!)
            }
        }
        return Fixture(
            database: database,
            accountId: account.id,
            inboxId: ids.0,
            archiveId: ids.1,
            allMailId: ids.2,
            trashId: ids.3,
            junkId: ids.4
        )
    }

    @discardableResult
    private func insertMessage(
        _ f: Fixture,
        mailboxId: Int64,
        uid: Int64,
        flags: MessageFlags = [],
        headerMessageId: String? = "<msg@otegami.test>",
        gmailMessageId: Int64? = 77,
        threadId: Int64? = nil,
        db: Database
    ) throws -> (threadId: Int64, messageId: Int64) {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        var resolvedThreadId = threadId
        if resolvedThreadId == nil {
            var thread = ThreadRecord(accountId: f.accountId, lastMessageDate: date, messageCount: 1)
            try thread.insert(db)
            resolvedThreadId = thread.id
        }
        var message = MessageRecord(
            mailboxId: mailboxId,
            uid: uid,
            messageId: headerMessageId,
            date: date,
            internalDate: date,
            flagsRaw: flags.rawValue,
            gmailMessageId: gmailMessageId,
            threadId: resolvedThreadId
        )
        try message.insert(db)
        try ThreadAssigner.recomputeAggregates(threadId: resolvedThreadId!, db: db)
        return (resolvedThreadId!, message.id!)
    }

    private func commitRemoval(
        _ kind: MessageRemoval.Kind,
        _ f: Fixture,
        threadId: Int64,
        messageId: Int64,
        markSeenOnArchive: Bool = false
    ) throws -> MessageRemoval.Snapshot? {
        try f.database.dbWriter.write { db in
            let summary = ThreadSummary(
                thread: try ThreadRecord.fetchOne(db, key: threadId)!,
                latestMessage: try MessageRecord.fetchOne(db, key: messageId)
            )
            return try MessageRemoval.commit(
                kind, summary: summary, accountId: f.accountId, db: db, markSeenOnArchive: markSeenOnArchive
            )
        }
    }

    // MARK: - Basic INBOX flag states

    @Test("unread message still in INBOX keeps its notification")
    func unreadInInboxIsKept() async throws {
        let f = try makeFixture(inboxUidNext: 50)
        try await f.database.dbWriter.write { db in
            _ = try insertMessage(f, mailboxId: f.inboxId, uid: 42, flags: [], db: db)
        }

        let removable = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [DeliveredPushNotification(identifier: "n-1", accountId: f.accountId, uidNext: 43, latestUid: 42)],
            database: f.database
        )
        #expect(removable.isEmpty)
    }

    @Test("read (\\Seen) message in INBOX removes its notification")
    func seenInInboxIsRemoved() async throws {
        let f = try makeFixture(inboxUidNext: 50)
        try await f.database.dbWriter.write { db in
            _ = try insertMessage(f, mailboxId: f.inboxId, uid: 42, flags: [.seen], db: db)
        }

        let removable = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [DeliveredPushNotification(identifier: "n-1", accountId: f.accountId, uidNext: 43, latestUid: 42)],
            database: f.database
        )
        #expect(removable == ["n-1"])
    }

    @Test("deleted-flagged (\\Deleted) message in INBOX removes its notification")
    func deletedFlagInInboxIsRemoved() async throws {
        let f = try makeFixture(inboxUidNext: 50)
        try await f.database.dbWriter.write { db in
            _ = try insertMessage(f, mailboxId: f.inboxId, uid: 42, flags: [.deleted], db: db)
        }

        let removable = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [DeliveredPushNotification(identifier: "n-1", accountId: f.accountId, uidNext: 43, latestUid: 42)],
            database: f.database
        )
        #expect(removable == ["n-1"])
    }

    @Test("legacy payload without latestUid falls back to uidNext - 1")
    func legacyPayloadWithoutLatestUidUsesUidNextMinusOne() async throws {
        let f = try makeFixture(inboxUidNext: 50)
        try await f.database.dbWriter.write { db in
            try insertMessage(f, mailboxId: f.inboxId, uid: 41, flags: [], db: db)
            try insertMessage(f, mailboxId: f.inboxId, uid: 42, flags: [.seen], db: db)
        }

        let removable = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [
                DeliveredPushNotification(identifier: "unread", accountId: f.accountId, uidNext: 42, latestUid: nil),
                DeliveredPushNotification(identifier: "seen", accountId: f.accountId, uidNext: 43, latestUid: nil),
            ],
            database: f.database
        )
        #expect(removable == ["seen"])
    }

    // MARK: - Account & sync-boundary guards

    @Test("notification for a deleted account is removed")
    func deletedAccountNotificationIsRemoved() async throws {
        let f = try makeFixture()
        let removable = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [DeliveredPushNotification(identifier: "stale", accountId: "non-existent", uidNext: 10, latestUid: 9)],
            database: f.database
        )
        #expect(removable == ["stale"])
    }

    @Test("notification for an account whose INBOX has not synced yet is kept")
    func missingInboxMailboxIsKept() async throws {
        let database = try AppDatabase.makeInMemory()
        let account = AccountRecord(
            displayName: "Fresh", email: "fresh@otegami.test", authType: .password, kind: .generic,
            imapHost: "localhost", imapPort: 1143, imapSecurity: .plain, imapUsername: "fresh@otegami.test"
        )
        try await database.dbWriter.write { db in try account.insert(db) }

        let removable = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [DeliveredPushNotification(identifier: "n-1", accountId: account.id, uidNext: 10, latestUid: 9)],
            database: database
        )
        #expect(removable.isEmpty)
    }

    @Test("unsynced message (inbox.uidNext <= targetUid) is kept until local sync catches up")
    func unsyncedMessageIsKept() async throws {
        let f = try makeFixture(inboxUidNext: 42)
        let removable = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [DeliveredPushNotification(identifier: "n-1", accountId: f.accountId, uidNext: 43, latestUid: 42)],
            database: f.database
        )
        #expect(removable.isEmpty)
    }

    @Test("message missing from INBOX after inbox.uidNext advanced past targetUid (remote archive/delete) is removed")
    func vanishedAfterSyncIsRemoved() async throws {
        let f = try makeFixture(inboxUidNext: 43)
        let removable = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [DeliveredPushNotification(identifier: "n-1", accountId: f.accountId, uidNext: 43, latestUid: 42)],
            database: f.database
        )
        #expect(removable == ["n-1"])
    }

    @Test("message below backfillLowerBound is outside locally-synced window and is kept")
    func belowBackfillLowerBoundIsKept() async throws {
        let f = try makeFixture(inboxUidNext: 500, backfillLowerBound: 100)
        let removable = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [DeliveredPushNotification(identifier: "old", accountId: f.accountId, uidNext: 51, latestUid: 50)],
            database: f.database
        )
        #expect(removable.isEmpty)
    }

    // MARK: - Local archive / delete / junk / undo / unarchive

    @Test("non-Gmail local archive removes the notification even when unread")
    func nonGmailLocalArchiveIsRemoved() async throws {
        let f = try makeFixture(gmail: false, inboxUidNext: 42)
        let (threadId, messageId) = try await f.database.dbWriter.write { db in
            try insertMessage(f, mailboxId: f.inboxId, uid: 42, flags: [], db: db)
        }
        _ = try commitRemoval(.archive, f, threadId: threadId, messageId: messageId, markSeenOnArchive: false)

        let removable = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [DeliveredPushNotification(identifier: "n-1", accountId: f.accountId, uidNext: 43, latestUid: 42)],
            database: f.database
        )
        #expect(removable == ["n-1"])
    }

    @Test("Gmail local archive (relocated to All Mail or INBOX row deleted alongside All Mail copy) removes the notification")
    func gmailLocalArchiveIsRemoved() async throws {
        let f = try makeFixture(gmail: true, inboxUidNext: 42)
        let (t1, m1) = try await f.database.dbWriter.write { db in
            try insertMessage(f, mailboxId: f.inboxId, uid: 42, headerMessageId: "<g1@otegami.test>", gmailMessageId: 101, db: db)
        }
        let (t2, m2) = try await f.database.dbWriter.write { db -> (Int64, Int64) in
            let inbox = try insertMessage(f, mailboxId: f.inboxId, uid: 43, headerMessageId: "<g2@otegami.test>", gmailMessageId: 102, db: db)
            _ = try insertMessage(f, mailboxId: f.allMailId!, uid: 900, headerMessageId: "<g2@otegami.test>", gmailMessageId: 102, threadId: inbox.threadId, db: db)
            return inbox
        }
        _ = try commitRemoval(.archive, f, threadId: t1, messageId: m1, markSeenOnArchive: false)
        _ = try commitRemoval(.archive, f, threadId: t2, messageId: m2, markSeenOnArchive: false)

        let removable = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [
                DeliveredPushNotification(identifier: "relocated", accountId: f.accountId, uidNext: 43, latestUid: 42),
                DeliveredPushNotification(identifier: "allmail-dup", accountId: f.accountId, uidNext: 44, latestUid: 43),
            ],
            database: f.database
        )
        #expect(removable == ["relocated", "allmail-dup"])
    }

    @Test("local delete and junk remove the notification")
    func localDeleteAndJunkAreRemoved() async throws {
        let f = try makeFixture(gmail: false, inboxUidNext: 42)
        let (t1, m1) = try await f.database.dbWriter.write { db in
            try insertMessage(f, mailboxId: f.inboxId, uid: 42, headerMessageId: "<d1@otegami.test>", db: db)
        }
        let (t2, m2) = try await f.database.dbWriter.write { db in
            try insertMessage(f, mailboxId: f.inboxId, uid: 43, headerMessageId: "<j1@otegami.test>", db: db)
        }
        _ = try commitRemoval(.delete, f, threadId: t1, messageId: m1)
        _ = try commitRemoval(.junk, f, threadId: t2, messageId: m2)

        let removable = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [
                DeliveredPushNotification(identifier: "deleted", accountId: f.accountId, uidNext: 43, latestUid: 42),
                DeliveredPushNotification(identifier: "junked", accountId: f.accountId, uidNext: 44, latestUid: 43),
            ],
            database: f.database
        )
        #expect(removable == ["deleted", "junked"])
    }

    @Test("archiving and immediately undoing restores the unread INBOX row so its notification is kept")
    func archiveThenUndoKeepsUnreadNotification() async throws {
        let f = try makeFixture(gmail: false, inboxUidNext: 50)
        let (threadId, messageId) = try await f.database.dbWriter.write { db in
            try insertMessage(f, mailboxId: f.inboxId, uid: 42, flags: [], db: db)
        }
        let snapshot = try #require(try commitRemoval(.archive, f, threadId: threadId, messageId: messageId))
        try await f.database.dbWriter.write { db in
            try MessageRemoval.undo(snapshot, db: db)
        }

        let removable = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [DeliveredPushNotification(identifier: "n-1", accountId: f.accountId, uidNext: 43, latestUid: 42)],
            database: f.database
        )
        #expect(removable.isEmpty)
    }

    @Test("unarchiving back into INBOX with a synthetic placeholder UID evaluates live INBOX read state")
    func unarchiveBackToInboxEvaluatesLiveReadState() async throws {
        let f = try makeFixture(gmail: false, inboxUidNext: 50)
        let (threadId, messageId) = try await f.database.dbWriter.write { db in
            try insertMessage(f, mailboxId: f.inboxId, uid: 42, flags: [], db: db)
        }
        _ = try commitRemoval(.archive, f, threadId: threadId, messageId: messageId, markSeenOnArchive: false)
        _ = try commitRemoval(.unarchive, f, threadId: threadId, messageId: messageId)

        // Back in INBOX with negative placeholder UID and still unread -> keep.
        let whileUnread = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [DeliveredPushNotification(identifier: "n-1", accountId: f.accountId, uidNext: 43, latestUid: 42)],
            database: f.database
        )
        #expect(whileUnread.isEmpty)

        // Mark seen -> remove.
        try await f.database.dbWriter.write { db in
            var row = try #require(try MessageRecord.fetchOne(db, key: messageId))
            row.flags.insert(.seen)
            try row.update(db)
        }
        let afterRead = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [DeliveredPushNotification(identifier: "n-1", accountId: f.accountId, uidNext: 43, latestUid: 42)],
            database: f.database
        )
        #expect(afterRead == ["n-1"])
    }

    // MARK: - Stamped identity edge cases

    @Test("stamped rowId whose row was deleted from DB removes the notification even if inbox.uidNext lags")
    func stampedRowIdDeletedRemovesNotification() async throws {
        let f = try makeFixture(inboxUidNext: 40)
        let removable = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [
                DeliveredPushNotification(
                    identifier: "n-1",
                    accountId: f.accountId,
                    uidNext: 43,
                    latestUid: 42,
                    identity: PushNotificationMessageIdentity(rowId: 999, headerMessageId: "<gone@otegami.test>")
                ),
            ],
            database: f.database
        )
        #expect(removable == ["n-1"])
    }

    @Test("Gmail All Mail copy synced before INBOX does not falsely remove an unread notification when only headerMessageId was stamped")
    func gmailAllMailCopyBeforeInboxSyncIsNotFalselyRemoved() async throws {
        let f = try makeFixture(gmail: true, inboxUidNext: 40)
        let (_, allMailRowId) = try await f.database.dbWriter.write { db in
            try insertMessage(
                f, mailboxId: f.allMailId!, uid: 900, flags: [], headerMessageId: "<race@otegami.test>", db: db
            )
        }

        let notification = DeliveredPushNotification(
            identifier: "n-1",
            accountId: f.accountId,
            uidNext: 43,
            latestUid: 42,
            identity: PushNotificationMessageIdentity(rowId: nil, headerMessageId: "<race@otegami.test>")
        )

        // INBOX hasn't synced past 42 yet and All Mail copy is unread -> keep.
        let beforeSync = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [notification], database: f.database
        )
        #expect(beforeSync.isEmpty)

        // Once the All Mail copy itself is marked seen -> remove.
        try await f.database.dbWriter.write { db in
            var row = try #require(try MessageRecord.fetchOne(db, key: allMailRowId))
            row.flags.insert(.seen)
            try row.update(db)
        }
        let afterSeen = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [notification], database: f.database
        )
        #expect(afterSeen == ["n-1"])
    }

    @Test("mixed batch removes only handled notifications and preserves order")
    func mixedBatchFiltersAccurately() async throws {
        let f = try makeFixture(inboxUidNext: 60)
        try await f.database.dbWriter.write { db in
            try insertMessage(f, mailboxId: f.inboxId, uid: 51, flags: [], headerMessageId: "<u@otegami.test>", db: db)
            try insertMessage(f, mailboxId: f.inboxId, uid: 52, flags: [.seen], headerMessageId: "<s@otegami.test>", db: db)
        }

        let removable = await DeliveredNotificationReconciler.identifiersToRemove(
            from: [
                DeliveredPushNotification(identifier: "keep-unread", accountId: f.accountId, uidNext: 52, latestUid: 51),
                DeliveredPushNotification(identifier: "remove-seen", accountId: f.accountId, uidNext: 53, latestUid: 52),
                DeliveredPushNotification(identifier: "remove-vanished", accountId: f.accountId, uidNext: 55, latestUid: 54),
                DeliveredPushNotification(identifier: "keep-unsynced", accountId: f.accountId, uidNext: 62, latestUid: 61),
                DeliveredPushNotification(identifier: "remove-deleted-acct", accountId: "gone", uidNext: 2, latestUid: 1),
            ],
            database: f.database
        )
        #expect(removable == ["remove-seen", "remove-vanished", "remove-deleted-acct"])
    }
}
