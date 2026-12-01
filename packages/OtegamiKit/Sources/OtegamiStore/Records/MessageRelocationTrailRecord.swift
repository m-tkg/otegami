import Foundation
import GRDB

/// `MessageRemoval.commit` が INBOX から別メールボックスへ移した/削除した
/// メールの**移動元 `(sourceMailboxId, sourceUid)`** の記録 (migration v52)。
///
/// push 通知は INBOX 内の UID でしかメールを指せない。アプリ内でアーカイブ
/// すると行は同じ `id` のまま別メールボックスへ移り (uid は仮値)、または
/// Gmail では All Mail 側に既にあるコピーを残して INBOX 行が消えるため、
/// 元の `(mailboxId, uid)` 鍵が失われる。この表から行 id / ヘッダ
/// Message-ID を引いて `PushNotificationActionExecutor.resolveOpenTarget` が
/// 追跡する。Notification Service Extension の 5 秒表示予算内に同期が終わらず
/// userInfo への刻印が間に合わない (実機報告、Gmail) ので、Extension に依存
/// しない形で持つ。30 日より古い行は `MessageRemoval.commit` が掃除する。
public struct MessageRelocationTrailRecord: Codable, Equatable, Sendable, FetchableRecord, MutablePersistableRecord, Identifiable {
    public static let databaseTableName = "messageRelocationTrail"

    /// この期間より古い行は次の `MessageRemoval.commit` で削除される。
    public static let retention: TimeInterval = 30 * 24 * 60 * 60

    public var id: Int64?
    public var accountId: String
    public var sourceMailboxId: Int64
    public var sourceUid: Int64
    /// 移動時点のローカル行 id (Gmail で INBOX 行が消えた場合、その行はもう無い)。
    public var messageRowId: Int64?
    public var headerMessageId: String?
    public var createdAt: Date

    public init(
        id: Int64? = nil, accountId: String, sourceMailboxId: Int64, sourceUid: Int64,
        messageRowId: Int64? = nil, headerMessageId: String? = nil, createdAt: Date = Date()
    ) {
        self.id = id
        self.accountId = accountId
        self.sourceMailboxId = sourceMailboxId
        self.sourceUid = sourceUid
        self.messageRowId = messageRowId
        self.headerMessageId = headerMessageId
        self.createdAt = createdAt
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}
