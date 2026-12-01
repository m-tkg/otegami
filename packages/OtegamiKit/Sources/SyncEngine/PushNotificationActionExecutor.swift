import Foundation
import GRDB
import MailTransport
import OtegamiStore

/// An action a push notification's action buttons ("既読にする"/
/// "アーカイブ") can request. The app target's `AppDelegate` maps
/// `UNNotificationResponse.actionIdentifier` to one of these and hands it,
/// along with the triggering `PushNotificationPayload`, to
/// `PushNotificationActionExecutor.execute(action:accountId:uidNext:
/// database:auth:sessionFactory:)`.
public enum PushNotificationAction: Sendable {
    case markRead
    case archive
}

/// Executes a push notification action against the local database (and,
/// best-effort, the server), entirely outside the app process — a Notification
/// Service Extension or the app's own background handler calls this with no
/// UI in scope and no chance to show an error, so every step here is designed
/// to degrade to "leave it for the next normal sync" rather than surface a
/// failure anywhere.
///
/// The push payload carries no message id
/// (`OtegamiRelayAPI.PushNotificationPayload`) — the target message is
/// identified by `(INBOX, targetUID(uidNext:latestUid:))`: the relay's
/// `latestUid` when the push carried one, otherwise the
/// `uid = max(uidNext - 1, 1)` heuristic. See `targetUID(uidNext:latestUid:)`'s
/// own doc comment for why the heuristic alone was not enough (実機バグ:
/// Gmail で通知タップからメールが開けない).
///
/// Deliberately has no dependency on `MailTransportMailCore`, Keychain, or
/// any OAuth client: IMAP session construction (`sessionFactory`) and
/// credential resolution (`auth`) are both injected by the caller, mirroring
/// `OpQueueProcessor`'s own `sessionFactory` injection
/// (`OpQueueProcessor.swift`) — this keeps `SyncEngine` independent of any
/// specific transport/credential backend, letting the app wire the real
/// ones while tests inject fakes.
public enum PushNotificationActionExecutor {
    /// push ペイロードが指す対象メッセージの UID — `execute`/
    /// `resolveOpenTarget` と `PushTriggeredInboxSync` (push 通知起点
    /// バックグラウンド受信 Phase 1 — 同じペイロード、同じ「この push が
    /// 指す1通」) が同じ判断を各々複製しないよう1箇所に集約したもの。
    ///
    /// `latestUid` (`OtegamiRelayAPI.PushNotificationPayload.latestUid` —
    /// リレーの `RELAY_CONTENT_PREVIEW` が実際に UID FETCH して**返ってきた**
    /// UID の最大値) があればそれを使い、無い場合だけ
    /// `uid = max(uidNext - 1, 1)` という従来の推測に落ちる。
    ///
    /// **実機バグ (Gmail アカウントで「通知をタップしてもメールが開けない」)**:
    /// 以前はこの関数が `uidNext` しか見ておらず、常に推測していた。IMAP の
    /// UIDNEXT は「次に割り当てる UID」であって「現存する最大 UID + 1」では
    /// ない — UIDNEXT が飛ぶサーバー (実機報告は Gmail) では `uidNext - 1` に
    /// 該当するメッセージがそもそも存在せず、ローカル DB にも当然その行は
    /// 無い。結果、通知タップの解決 (`fetchAndResolveOpenTarget`) が何度
    /// 再試行しても `nil` を返して「メールを読み込めませんでした」で固定
    /// される一方、そのメール自体は一覧に普通に並ぶ (通常の差分同期は UID を
    /// 推測せず範囲で取り込むため) という症状になっていた。リレー側は
    /// `latestUid` を `previousUIDNext ... newUIDNext - 1` の UID FETCH が
    /// **実際に返した** UID の最大値として送っている
    /// (`server/otegami-relay-go/internal/watcher/pool.go` の
    /// `fireForNewMail`) ので、こちらは実在が保証されている。
    ///
    /// `latestUid` が `UInt32` に収まらない値だった場合も推測へ落ちる —
    /// IMAP の UID は 32bit だが、ペイロード上の型は `Int64` (JSON 由来の
    /// 想定外の値をそのまま `UInt32(_:)` に渡すとクラッシュする)。
    /// `RELAY_CONTENT_PREVIEW` が off のリレー・旧リレーからの push には
    /// このフィールド自体が無く、その場合も従来どおり推測で動く。
    ///
    /// `public`: `NotificationService` Extension の `legacyEnrich` も同じ
    /// 判断で対象1通を `FETCH` するため — 今回のバグは「同じ判断の複製の
    /// 片側だけが更新された」ことそのものなので (`PushTokenCenter
    /// .parsePayload` の doc comment 参照)、式を複製せずここを共有する。
    public static func targetUID(uidNext: Int, latestUid: Int64?) -> UInt32 {
        if let latestUid, latestUid >= 1, latestUid <= Int64(UInt32.max) {
            return UInt32(latestUid)
        }
        return UInt32(max(uidNext - 1, 1))
    }

    /// The local `(mailboxId, uid)` lookup `apply`/`resolveOpenTarget` below
    /// both do, factored out for the same reason as `targetUID(uidNext:
    /// latestUid:)` above — also reused by `PushTriggeredInboxSync`, which
    /// needs the full `MessageRecord` (not just its `threadId`/`id`, the way
    /// `resolveOpenTarget` narrows it) to report back to its caller.
    static func fetchMessage(mailboxId: Int64, uid: UInt32, db: Database) throws -> MessageRecord? {
        try MessageRecord
            .filter(Column("mailboxId") == mailboxId)
            .filter(Column("uid") == Int64(uid))
            .fetchOne(db)
    }

    /// Applies `action` for the message a push notification identifies
    /// (`accountId`/`uidNext`) to the local database — updating a
    /// already-synced local copy directly (`MessagePinReadState`/
    /// `MessageRemoval`, the same local-DB logic swipe actions use) or, if
    /// no local copy exists yet, enqueuing the equivalent `OpQueue`
    /// operation directly against `(mailboxId, uid)` — then makes one
    /// best-effort attempt to replay the opQueue immediately so the change
    /// reaches the server without waiting for the next foreground sync or
    /// IDLE wake.
    ///
    /// Every failure mode here (unknown account, no INBOX known yet, no
    /// local message row, credential resolution failure, the replay attempt
    /// itself failing) is handled by doing nothing further and returning —
    /// there is no UI to report an error to, and the local DB write (when
    /// it succeeds) is durable, so a normal sync later reconciles anything
    /// this best-effort replay didn't manage to push through.
    /// - Parameter markSeenOnArchive: 設定「アーカイブ時に既読にする」
    ///   (app 層の`ArchiveActionSettingsStore`) — `action == .archive`の
    ///   ときだけ意味を持つ。`SyncEngine`は package 層で`UserDefaults`を
    ///   直接読まない方針のため、呼び出し元 (`PushNotificationActionHandler
    ///   .handle`) が app 層の設定値をここに渡す形にしている。デフォルト
    ///   `false`。
    /// - Parameter latestUid: push ペイロードの `latestUid` — 対象 UID の
    ///   決定に使う (`targetUID(uidNext:latestUid:)` の doc comment 参照)。
    ///   デフォルト `nil` は「ペイロードにこのフィールドが無かった」場合と
    ///   同じ従来の推測に落ちる扱いだが、**実 push を処理する呼び出し元は
    ///   必ず渡すこと** — 渡し忘れると UIDNEXT が飛ぶサーバー (Gmail) で
    ///   存在しない UID を操作対象にしてしまう。
    public static func execute(
        action: PushNotificationAction,
        accountId: String,
        uidNext: Int,
        latestUid: Int64? = nil,
        database: AppDatabase,
        markSeenOnArchive: Bool = false,
        auth: @Sendable (AccountRecord) async -> MailAuth?,
        sessionFactory: @escaping @Sendable (IMAPConfig) -> any IMAPSessionProtocol
    ) async {
        guard let account = try? await database.dbWriter.read({ db in
            try AccountRecord.fetchOne(db, key: accountId)
        }) else { return }

        guard let mailbox = try? await MailboxRoleResolver.mailbox(role: .inbox, accountId: accountId, database: database) else {
            return
        }

        let uid = targetUID(uidNext: uidNext, latestUid: latestUid)

        let applied: Bool
        do {
            applied = try await Self.applyWithSuspensionRetry(database: database) { db in
                try Self.apply(
                    action: action, accountId: accountId, mailbox: mailbox, uid: uid,
                    markSeenOnArchive: markSeenOnArchive, db: db
                )
            }
        } catch {
            return
        }
        guard applied else { return }

        guard let resolvedAuth = await auth(account) else { return }
        let processor = OpQueueProcessor(database: database, sessionFactory: sessionFactory)
        _ = try? await processor.replay(account: account, auth: resolvedAuth)
    }

    /// 実クラッシュ調査 (TestFlight v1.14.1, 0xDEAD10CC 対策の副作用): unlike
    /// the best-effort IMAP replay a few lines above `execute` (already
    /// tolerant of any failure — a later normal sync reconciles it), the
    /// local-DB write above is this whole flow's *only* durable record that
    /// the button tap happened at all. The app now posts GRDB's suspend
    /// notification eagerly and synchronously as soon as it observes
    /// `.background`/`.inactive` (`OtegamiApp.swift`'s doc comment on its
    /// `onChange(of: scenePhase)` handler) — including right at the start of
    /// a notification-action-triggered background cold launch, which is
    /// exactly the launch this write itself runs during. If that suspend
    /// post wins the race against this write, the write throws
    /// `SQLITE_INTERRUPT`/`SQLITE_ABORT` (`DatabaseSuspensionSupport
    /// .isSuspensionError(_:)`) and, before this retry existed, `execute`
    /// simply gave up — silently dropping the user's tap with no future
    /// correction (unlike a *replay* failure, there's no already-durable
    /// `opQueue` row left behind for anything to pick up later).
    ///
    /// Retries a bounded few times with a short delay rather than giving up
    /// on the first suspension error: `PushTokenCenter`'s
    /// `beginBackgroundTask` wrapping around this whole call
    /// (`withPushActionBackgroundTask(name:_:)`'s doc comment) means this
    /// process very likely isn't actually about to be OS-suspended, so a
    /// premature/overlapping suspend flag has a real chance of clearing
    /// (`Database.resumeNotification`) again shortly after — worth a few
    /// quick retries at effectively no cost (a suspended `dbWriter.write`
    /// fails fast, it doesn't block).
    ///
    /// **Known residual limitation** (documented in
    /// `docs/push-notification-actions.md`「既知の制限」): a purely
    /// background-launched process whose `scenePhase` never becomes
    /// `.active` during this launch (the ordinary case for a notification
    /// action — the app was never brought to the foreground) has no future
    /// `resumeNotification` coming *during this same launch* either, so a
    /// suspension that's still in effect after every retry here genuinely
    /// can't be recovered from this side — this app has no durable
    /// side-channel other than this same (suspended) database to record
    /// "retry this action later" in.
    ///
    /// `private` → package-internal (no modifier), mirroring
    /// `NotificationService.parsePayload(_:)`'s own "private → internal for
    /// tests" precedent — `PushNotificationActionExecutorTests
    /// +Suspension.swift` exercises this directly (real
    /// `Database.suspendNotification`/`.resumeNotification`, a suspendable
    /// file-backed database) rather than only through `execute(...)`'s full
    /// account/mailbox-resolution path, which would itself also observe an
    /// already-suspended database and never reach this call at all.
    static func applyWithSuspensionRetry<T: Sendable>(
        database: AppDatabase,
        maxAttempts: Int = 3,
        retryDelayNanoseconds: UInt64 = 200_000_000,
        _ updates: @escaping @Sendable (Database) throws -> T
    ) async throws -> T {
        var lastError: Error = CancellationError()
        for attempt in 0..<maxAttempts {
            do {
                return try await database.dbWriter.write(updates)
            } catch {
                lastError = error
                guard DatabaseSuspensionSupport.isSuspensionError(error), attempt < maxAttempts - 1 else {
                    throw error
                }
                try? await Task.sleep(nanoseconds: retryDelayNanoseconds)
            }
        }
        throw lastError
    }

    /// `resolveOpenTarget`のローカル読み取りが `nil`(対象メッセージが
    /// まだ未同期)を返した場合、まず対象UID 1通だけを狙い撃ちで取得する
    /// 高速経路 (`fetchTargetEnvelopeDirectly`) を試み、それでも解決でき
    /// なければそのアカウントのINBOXだけを対象にした優先的な差分同期を
    /// 1回試みてから再度 `resolveOpenTarget` を呼び直す。
    /// 「通知をタップしたら他の通信より先に対象メールを読み込んで開く」
    /// ための経路 — 全アカウント・全メールボックスを回す通常の起動時同期
    /// (`OtegamiApp.syncAllAccountsOnce()`)を待たず、この呼び出し自身が
    /// 対象メールだけを狙って取得する。
    ///
    /// 高速経路が先なのは実機報告「通知からメールを開くと表示まで数十秒
    /// かかる」への対処: INBOX全体の差分同期は未同期の新着が溜まっている
    /// ほど (数日ぶりの起動など) envelope 取得だけで数十秒かかりうるが、
    /// 通知タップが今すぐ必要なのは対象の1通だけ。残りの新着はこの解決と
    /// 無関係に走る通常の起動時同期が取り込む。
    ///
    /// 資格情報が解決できない、同期そのものが失敗する、同期後も対象UIDが
    /// 見つからない、のいずれも `nil` — 呼び出し側は通常どおり遷移を諦め、
    /// 統合受信トレイへフォールバックする（`resolveOpenTarget`と同じ
    /// 「表示できるものだけ表示する」設計）。
    /// - Parameter latestUid: push ペイロードの `latestUid`。
    ///   `targetUID(uidNext:latestUid:)`の doc comment 参照 — これを渡さない
    ///   と、UIDNEXT が飛ぶサーバー (実機報告は Gmail) では存在しない UID を
    ///   探し続け、何度再試行しても `nil` になる。
    /// - Parameter identity: 通知に刻まれたメールボックス非依存の識別子。
    ///   アーカイブ済みメールの照合に使う (`resolveOpenTarget`参照)。ローカル
    ///   照合なので、ネットワークを使う高速経路より先に自然と試される。
    public static func fetchAndResolveOpenTarget(
        accountId: String,
        uidNext: Int,
        latestUid: Int64? = nil,
        identity: PushNotificationMessageIdentity? = nil,
        database: AppDatabase,
        auth: @Sendable (AccountRecord) async -> MailAuth?,
        sessionFactory: @escaping @Sendable (IMAPConfig) -> any IMAPSessionProtocol
    ) async -> (threadId: Int64, messageId: Int64)? {
        if let target = await resolveOpenTarget(
            accountId: accountId, uidNext: uidNext, latestUid: latestUid, identity: identity, database: database
        ) {
            return target
        }

        guard let account = try? await database.dbWriter.read({ db in
            try AccountRecord.fetchOne(db, key: accountId)
        }), let resolvedAuth = await auth(account) else { return nil }

        if await fetchTargetEnvelopeDirectly(
            account: account, uidNext: uidNext, latestUid: latestUid, database: database,
            auth: resolvedAuth, sessionFactory: sessionFactory
        ), let target = await resolveOpenTarget(
            accountId: accountId, uidNext: uidNext, latestUid: latestUid, identity: identity, database: database
        ) {
            return target
        }

        let coordinator = SyncCoordinator(database: database, sessionFactory: sessionFactory)
        _ = try? await coordinator.syncAccountIncrementally(
            account, auth: resolvedAuth, scope: .inboxOnly, autoRetry: false
        )

        return await resolveOpenTarget(
            accountId: accountId, uidNext: uidNext, latestUid: latestUid, identity: identity, database: database
        )
    }

    /// 高速経路: ローカル既知のINBOXに対して `connect → select → 対象UID
    /// 1通の envelope fetch → upsert` だけを行う。INBOX全体の差分同期
    /// (listMailboxes・溜まった新着全件の取得・Drafts 同期) を一切伴わない
    /// ので、新着が何百通溜まっていても所要時間は接続確立+1往復のまま。
    ///
    /// `false` を返して全体同期へフォールバックするのは:
    /// - INBOXのメールボックス行がまだローカルに無い (初回同期前) —
    ///   listMailboxes からやり直す必要がある。
    /// - `SELECT` が返した uidValidity がローカル記録と不一致 — UIDが全て
    ///   振り直されており、`(mailboxId, uid)` キーでの単発 upsert は別の
    ///   メールを上書きしうるため、uidValidity 変化を正しく処理する
    ///   `MailboxSyncer.incrementalSync` に任せる。
    /// - 対象UIDの envelope がサーバーに無い (既に移動/削除、または
    ///   `latestUid` の無い push で `uidNext - 1` 推測が外れた) — 全体同期後
    ///   の再照合に望みを残す。
    /// - 接続・fetch・DB書き込みのいずれかが失敗。
    private static func fetchTargetEnvelopeDirectly(
        account: AccountRecord,
        uidNext: Int,
        latestUid: Int64?,
        database: AppDatabase,
        auth: MailAuth,
        sessionFactory: @Sendable (IMAPConfig) -> any IMAPSessionProtocol
    ) async -> Bool {
        guard let mailbox = try? await MailboxRoleResolver.mailbox(role: .inbox, accountId: account.id, database: database),
              let mailboxId = mailbox.id
        else { return false }

        let uid = targetUID(uidNext: uidNext, latestUid: latestUid)
        let session = sessionFactory(account.imapConfig)
        do {
            try await session.connect(auth: auth)
        } catch {
            return false
        }
        defer {
            let session = session
            Task { await session.disconnect() }
        }

        guard let status = try? await session.select(mailbox.path),
              Int64(status.uidValidity) == mailbox.uidValidity
        else { return false }

        guard let envelope = try? await session.fetchEnvelopes(
            mailboxPath: mailbox.path, uids: UIDRange(lowerBound: uid, upperBound: uid), batchSize: 1
        ).first(where: { $0.uid == uid }) else { return false }

        let accountId = account.id
        do {
            try await database.dbWriter.write { db in
                // 通知で届いた新着メールなので通常この集合とは重ならない
                // が、他の同期経路と同じガードを通す
                // (`PendingOpTargets`の doc comment)。
                let pendingTargets = try PendingOpTargets.forMailbox(mailboxId: mailboxId, accountId: accountId, db: db)
                try EnvelopePersister.upsert(envelope: envelope, mailboxId: mailboxId, accountId: accountId, pendingTargets: pendingTargets, db: db)
            }
        } catch {
            return false
        }
        return true
    }

    /// 通知の default action (本体タップ) 向け: `execute`と同じ
    /// `targetUID(uidNext:latestUid:)` でINBOXの対象メッセージを特定し、
    /// 既にローカル同期済みならその `threadId`/`id` を返す (書き込みなし、
    /// `OpQueue`への enqueue もしない)。未同期の場合は `nil` — 呼び出し側は
    /// `fetchAndResolveOpenTarget`経由なら優先同期後に再試行、そうでなけ
    /// れば遷移を諦めて通常の起動画面 (統合受信トレイ) にフォールバックする。
    ///
    /// INBOX/UID で見つからず `identity` があれば、メールボックス非依存で探す
    /// (実機報告「アーカイブ済みのメールを通知から開くと表示できない」):
    /// アーカイブは同じ行 `id` のまま別メールボックスへ移す (uid は仮値)、
    /// または Gmail で All Mail 側にコピーがあれば INBOX 行を消すため、
    /// INBOX/UID 照合では見つからなくなる。(a) `rowId` — 同じアカウントの
    /// メールボックスに属し threadId を持つ行ならそれ。(b) ヘッダ
    /// `Message-ID` — アカウント内の任意のメールボックスから Archive →
    /// All Mail → その他の順で優先。Trash/Junk に移った行も同じメールなので
    /// 開いてよい。
    public static func resolveOpenTarget(
        accountId: String,
        uidNext: Int,
        latestUid: Int64? = nil,
        identity: PushNotificationMessageIdentity? = nil,
        database: AppDatabase
    ) async -> (threadId: Int64, messageId: Int64)? {
        if let found = await resolveInboxTarget(
            accountId: accountId, uidNext: uidNext, latestUid: latestUid, database: database
        ) {
            return found
        }
        return try? await database.dbWriter.read { db in
            if let trail = try resolveTrailIdentity(
                accountId: accountId, uidNext: uidNext, latestUid: latestUid, db: db
            ), let found = try resolveByIdentity(trail, accountId: accountId, db: db) {
                return found
            }
            guard let identity else { return nil }
            return try resolveByIdentity(identity, accountId: accountId, db: db)
        }
    }

    /// `(INBOX, targetUID)` から `messageRelocationTrail` (アーカイブ時に
    /// `MessageRemoval.commit` が残す移動元記録) の最新行を引き、識別子に
    /// 直す。Notification Service Extension の刻印は 5 秒表示予算内に同期が
    /// 終わらないと (Gmail) 間に合わないので、こちらを先に試す。
    private static func resolveTrailIdentity(
        accountId: String, uidNext: Int, latestUid: Int64?, db: Database
    ) throws -> PushNotificationMessageIdentity? {
        guard let inbox = try MailboxRecord
            .filter(Column("accountId") == accountId)
            .filter(Column("role") == MailboxRoleRecord.inbox.rawValue)
            .fetchOne(db),
            let mailboxId = inbox.id
        else { return nil }
        let uid = targetUID(uidNext: uidNext, latestUid: latestUid)
        guard let trail = try MessageRelocationTrailRecord
            .filter(Column("accountId") == accountId)
            .filter(Column("sourceMailboxId") == mailboxId)
            .filter(Column("sourceUid") == Int64(uid))
            .order(Column("id").desc)
            .fetchOne(db)
        else { return nil }
        return PushNotificationMessageIdentity(rowId: trail.messageRowId, headerMessageId: trail.headerMessageId)
    }

    private static func resolveInboxTarget(
        accountId: String, uidNext: Int, latestUid: Int64?, database: AppDatabase
    ) async -> (threadId: Int64, messageId: Int64)? {
        guard let mailbox = try? await MailboxRoleResolver.mailbox(role: .inbox, accountId: accountId, database: database),
              let mailboxId = mailbox.id
        else { return nil }

        let uid = targetUID(uidNext: uidNext, latestUid: latestUid)
        return try? await database.dbWriter.read { db in
            guard let message = try Self.fetchMessage(mailboxId: mailboxId, uid: uid, db: db),
                let threadId = message.threadId,
                let messageId = message.id
            else { return nil }
            return (threadId, messageId)
        }
    }

    private static func resolveByIdentity(
        _ identity: PushNotificationMessageIdentity, accountId: String, db: Database
    ) throws -> (threadId: Int64, messageId: Int64)? {
        if let rowId = identity.rowId,
           let message = try MessageRecord.fetchOne(
               db,
               sql: """
                   SELECT message.* FROM message
                   JOIN mailbox ON mailbox.id = message.mailboxId
                   WHERE message.id = ? AND mailbox.accountId = ?
                   """,
               arguments: [rowId, accountId]
           ),
           let threadId = message.threadId, let id = message.id {
            return (threadId, id)
        }
        let header = identity.headerMessageId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !header.isEmpty,
              let message = try MessageRecord.fetchOne(
                  db,
                  sql: """
                      SELECT message.* FROM message
                      JOIN mailbox ON mailbox.id = message.mailboxId
                      WHERE mailbox.accountId = ?
                        AND message.messageId = ?
                        AND message.threadId IS NOT NULL
                      ORDER BY CASE mailbox.role WHEN ? THEN 0 WHEN ? THEN 1 ELSE 2 END, message.id ASC
                      LIMIT 1
                      """,
                  arguments: [accountId, header, MailboxRoleRecord.archive.rawValue, MailboxRoleRecord.all.rawValue]
              ),
              let threadId = message.threadId, let id = message.id
        else { return nil }
        return (threadId, id)
    }

    /// The local-DB half of `execute`, run inside a single write
    /// transaction: locates a local `MessageRecord` at `(mailbox.id, uid)`
    /// and, if found, applies `action` through the same shared logic swipe
    /// actions use (`MessagePinReadState`/`MessageRemoval`); otherwise
    /// enqueues the equivalent absolute `OpQueue` operation directly against
    /// the `(mailboxId, uid)` pair, since there's no local row to update.
    /// Returns whether anything was actually applied/enqueued — `false`
    /// lets `execute` skip the best-effort replay attempt entirely when
    /// there was nothing to replay (e.g. an `.archive` on a pinned thread
    /// that `MessageRemoval.ArchiveGuardError.pinned` silently rejected).
    private static func apply(
        action: PushNotificationAction,
        accountId: String,
        mailbox: MailboxRecord,
        uid: UInt32,
        markSeenOnArchive: Bool,
        db: Database
    ) throws -> Bool {
        guard let mailboxId = mailbox.id else { return false }

        if let message = try Self.fetchMessage(mailboxId: mailboxId, uid: uid, db: db) {
            guard let threadId = message.threadId else { return false }
            switch action {
            case .markRead:
                try MessagePinReadState.applyReadState(
                    markingRead: true, messages: [message], threadId: threadId, accountId: accountId, db: db
                )
                return true
            case .archive:
                guard let thread = try ThreadRecord.fetchOne(db, key: threadId) else { return false }
                let summary = try ThreadQuery.summaries(forThreads: [thread], db: db).first
                guard let summary else { return false }
                do {
                    let snapshot = try MessageRemoval.commit(
                        .archive, summary: summary, accountId: accountId, db: db, markSeenOnArchive: markSeenOnArchive
                    )
                    return snapshot != nil
                } catch is MessageRemoval.ArchiveGuardError {
                    // Pinned — silently do nothing (`MessageRemoval
                    // .ArchiveGuardError`'s doc comment: no UI here to
                    // surface "can't archive a pinned thread" to).
                    return false
                }
            }
        }

        // No local copy synced yet: enqueue the equivalent absolute op
        // directly against `(mailboxId, uid)` — the next normal sync
        // discovers the message row itself.
        switch action {
        case .markRead:
            // `op: .add` (IMAP `+FLAGS`), not the default `.replace` — there
            // is no local message row here to know the message's *other*
            // flags from, so a `.replace` would clobber server-side state
            // (e.g. `\Answered`/`\Flagged`) this app never learned about.
            // See `SetFlagsOpPayload`'s doc comment.
            try OpQueue.enqueueSetFlags(
                accountId: accountId, mailboxId: mailboxId, uidValidity: mailbox.uidValidity,
                uids: [uid], flags: .seen, op: .add, db: db
            )
        case .archive:
            // 設定「アーカイブ時に既読にする」: ローカル行が無い場合も
            // `MessageRemoval.commit`と同じ順序 (flag STORE op を archive
            // (move) op より先に enqueue) を守る — `OpQueueProcessor`は
            // opQueue を id 順に実行するため、逆順だと移動済み UID への
            // STORE になり失敗する。
            if markSeenOnArchive {
                try OpQueue.enqueueSetFlags(
                    accountId: accountId, mailboxId: mailboxId, uidValidity: mailbox.uidValidity,
                    uids: [uid], flags: .seen, op: .add, db: db
                )
            }
            try OpQueue.enqueueArchive(
                accountId: accountId, sourceMailboxId: mailboxId, uidValidity: mailbox.uidValidity,
                uids: [uid], db: db
            )
        }
        return true
    }
}
