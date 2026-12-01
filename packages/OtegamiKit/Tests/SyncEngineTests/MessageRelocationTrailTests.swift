import Foundation
import GRDB
import Testing
import OtegamiCore
import OtegamiStore
@testable import SyncEngine

/// 実機報告「アプリ内でアーカイブしたメールの通知をタップすると表示できない」
/// (Gmail) の回帰: `MessageRemoval.commit` が残す移動元の記録
/// (`messageRelocationTrail`) だけで、Notification Service Extension の刻印
/// (`identity`) なしに `resolveOpenTarget` が行を追えること。
@Suite("MessageRelocationTrail")
struct MessageRelocationTrailTests {
    private struct Fixture {
        let database: AppDatabase
        let accountId: String
        let inboxId: Int64
        let allMailId: Int64?
        let archiveId: Int64?
    }

    private func makeFixture(gmail: Bool, withAllMail: Bool = true) throws -> Fixture {
        let database = try AppDatabase.makeInMemory()
        let account = AccountRecord(
            displayName: "Trail Test", email: "t@trail.test", authType: .password,
            kind: gmail ? .gmail : .generic,
            imapHost: "localhost", imapPort: 1143, imapSecurity: .plain, imapUsername: "t@trail.test"
        )
        let ids = try database.dbWriter.write { db -> (Int64, Int64?, Int64?) in
            try account.insert(db)
            var inbox = MailboxRecord(accountId: account.id, path: "INBOX", displayPath: "INBOX", role: .inbox, uidValidity: 1)
            try inbox.insert(db)
            if gmail {
                guard withAllMail else { return (inbox.id!, nil, nil) }
                var all = MailboxRecord(accountId: account.id, path: "[Gmail]/All Mail", displayPath: "All Mail", role: .all, uidValidity: 1)
                try all.insert(db)
                return (inbox.id!, all.id!, nil)
            }
            var archive = MailboxRecord(accountId: account.id, path: "Archive", displayPath: "Archive", role: .archive, uidValidity: 1)
            try archive.insert(db)
            return (inbox.id!, nil, archive.id!)
        }
        return Fixture(database: database, accountId: account.id, inboxId: ids.0, allMailId: ids.1, archiveId: ids.2)
    }

    @discardableResult
    private func insertMessage(
        _ f: Fixture, mailboxId: Int64, uid: Int64, threadId: Int64? = nil, db: Database
    ) throws -> (threadId: Int64, messageId: Int64) {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        var resolved = threadId
        if resolved == nil {
            var thread = ThreadRecord(accountId: f.accountId, lastMessageDate: date, messageCount: 1)
            try thread.insert(db)
            resolved = thread.id
        }
        var message = MessageRecord(
            mailboxId: mailboxId, uid: uid, messageId: "<trail1@otegami.test>",
            date: date, internalDate: date, threadId: resolved
        )
        message.gmailMessageId = 77
        try message.insert(db)
        try ThreadAssigner.recomputeAggregates(threadId: resolved!, db: db)
        return (resolved!, message.id!)
    }

    private func archive(_ f: Fixture, threadId: Int64, messageId: Int64) throws {
        try f.database.dbWriter.write { db in
            let summary = ThreadSummary(
                thread: try ThreadRecord.fetchOne(db, key: threadId)!,
                latestMessage: try MessageRecord.fetchOne(db, key: messageId)
            )
            _ = try MessageRemoval.commit(.archive, summary: summary, accountId: f.accountId, db: db)
        }
    }

    private func resolve(_ f: Fixture, uid: Int64) async -> (threadId: Int64, messageId: Int64)? {
        await PushNotificationActionExecutor.resolveOpenTarget(
            accountId: f.accountId, uidNext: Int(uid) + 1, latestUid: uid, identity: nil, database: f.database
        )
    }

    @Test("non-Gmail: an in-app archived INBOX message resolves via the trail without any identity")
    func nonGmailArchiveResolvesByTrail() async throws {
        let f = try makeFixture(gmail: false)
        let (threadId, messageId) = try await f.database.dbWriter.write { db in
            try insertMessage(f, mailboxId: f.inboxId, uid: 42, db: db)
        }
        #expect(await resolve(f, uid: 42)?.messageId == messageId)
        try archive(f, threadId: threadId, messageId: messageId)

        let row = try await f.database.dbWriter.read { db in try MessageRecord.fetchOne(db, key: messageId) }
        #expect(row?.mailboxId == f.archiveId)
        #expect(row?.uid ?? 0 < 0)
        let target = await resolve(f, uid: 42)
        #expect(target?.threadId == threadId)
        #expect(target?.messageId == messageId)
    }

    @Test("Gmail without an All Mail copy: the relocated row resolves via the trail")
    func gmailRelocatedResolvesByTrail() async throws {
        let f = try makeFixture(gmail: true)
        let (threadId, messageId) = try await f.database.dbWriter.write { db in
            try insertMessage(f, mailboxId: f.inboxId, uid: 9, db: db)
        }
        try archive(f, threadId: threadId, messageId: messageId)

        let row = try await f.database.dbWriter.read { db in try MessageRecord.fetchOne(db, key: messageId) }
        #expect(row?.mailboxId == f.allMailId)
        let target = await resolve(f, uid: 9)
        #expect(target?.messageId == messageId)
    }

    @Test("Gmail with an existing All Mail copy: the deleted INBOX row resolves to the copy via the header Message-ID")
    func gmailDeletedResolvesToAllMailCopy() async throws {
        let f = try makeFixture(gmail: true)
        let (threadId, messageId, copyId) = try await f.database.dbWriter.write { db -> (Int64, Int64, Int64) in
            let ids = try insertMessage(f, mailboxId: f.inboxId, uid: 9, db: db)
            let copy = try insertMessage(f, mailboxId: f.allMailId!, uid: 900, threadId: ids.threadId, db: db)
            return (ids.threadId, ids.messageId, copy.messageId)
        }
        try archive(f, threadId: threadId, messageId: messageId)

        let gone = try await f.database.dbWriter.read { db in try MessageRecord.fetchOne(db, key: messageId) }
        #expect(gone == nil)
        let target = await resolve(f, uid: 9)
        #expect(target?.messageId == copyId)
    }

    @Test("still resolves after the relocation is reconciled to a real archive UID")
    func resolvesAfterReconciliation() async throws {
        let f = try makeFixture(gmail: false)
        let (threadId, messageId) = try await f.database.dbWriter.write { db in
            try insertMessage(f, mailboxId: f.inboxId, uid: 42, db: db)
        }
        try archive(f, threadId: threadId, messageId: messageId)
        try await f.database.dbWriter.write { db in
            try db.execute(sql: "UPDATE message SET uid = 555 WHERE id = ?", arguments: [messageId])
        }
        #expect(await resolve(f, uid: 42)?.messageId == messageId)
    }

    @Test("trail rows older than 30 days are pruned on the next commit")
    func oldTrailRowsArePruned() async throws {
        let f = try makeFixture(gmail: false)
        let (threadId, messageId) = try await f.database.dbWriter.write { db -> (Int64, Int64) in
            var stale = MessageRelocationTrailRecord(
                accountId: f.accountId, sourceMailboxId: f.inboxId, sourceUid: 1,
                createdAt: Date().addingTimeInterval(-31 * 24 * 60 * 60)
            )
            try stale.insert(db)
            return try insertMessage(f, mailboxId: f.inboxId, uid: 42, db: db)
        }
        try archive(f, threadId: threadId, messageId: messageId)

        let uids = try await f.database.dbWriter.read { db in
            try Int64.fetchAll(db, sql: "SELECT sourceUid FROM messageRelocationTrail")
        }
        #expect(uids == [42])
    }
}
