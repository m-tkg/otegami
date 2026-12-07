import Foundation
import SwiftUI
import GRDB
import OtegamiCore
import OtegamiStore
import SyncEngine

// MARK: - 新画面構成 (3): スレッド操作 ("…" メニュー)
//
// `MessageListView`'s equivalent row actions (`toggleRead`/
// `archiveThread`/`junkThread`/`togglePin`/`deleteThread`) are tightly
// coupled to that view's own undo-toast/search-results state
// (`scheduleUndo`, `searchResults`), which this screen doesn't have —
// rather than force this view to depend on that state just to reuse
// the logic, these are independent, standalone implementations that
// read `ThreadQuery`/write through `OpQueue` the exact same way, the
// same "can't drift in behavior even though the code isn't literally
// shared" tradeoff `RootView.deleteSelectedThread()` (macOS ⌘⌫) already
// makes for the identical reason. 「元に戻す」トーストだけは自前で持たず、
// `removalUndoRelay` (`RemovalUndoRelay`) 経由で一覧側の `scheduleUndo` に
// 載せる: archive/junk/delete で確定したスナップショットを渡し、
// 一覧 (iPhone は pop 後の一覧、iPad/macOS は一覧+詳細の並び) が同じ
// トースト・5 秒窓・opQueue リプレイ遅延を担う。橋渡し先が無い文脈
// (通知タップ・検索結果など) ではトーストなしで即時リプレイする。

extension ThreadDetailView {
    func toggleMute() {
        let muted = !isThreadMuted
        isThreadMuted = muted
        Task {
            try? await environment.database.dbWriter.write { db in
                try ThreadQuery.setMuted(threadId: threadId, muted: muted, db: db)
            }
        }
    }

    func togglePin() {
        let pinning = !isThreadPinned
        isThreadPinned = pinning
        Task { await applyPinState(pinning: pinning) }
    }

    private func applyPinState(pinning: Bool) async {
        guard let accountId else { return }
        do {
            try await environment.database.dbWriter.write { db in
                let messages = try Self.targetMessageRecords(threadId: threadId, singleMessageId: singleMessageId, db: db)
                try MessagePinReadState.applyPinState(
                    pinning: pinning, messages: messages, threadId: threadId, accountId: accountId, db: db
                )
            }
            await replaySoon()
        } catch {
            // Best-effort — the toolbar's pin state just doesn't flip.
        }
    }

    func markUnread() {
        Task { await applyReadState(markingRead: false) }
    }

    private func applyReadState(markingRead: Bool) async {
        guard let accountId else { return }
        do {
            try await environment.database.dbWriter.write { db in
                let messages = try Self.targetMessageRecords(threadId: threadId, singleMessageId: singleMessageId, db: db)
                try MessagePinReadState.applyReadState(
                    markingRead: markingRead, messages: messages, threadId: threadId, accountId: accountId, db: db
                )
            }
            await replaySoon()
        } catch {
            // Best-effort, matching every other opQueue-enqueuing path.
        }
    }

    /// Task #127 (実機報告フォローアップ、Task #120の follow-up):
    /// archive/junk/delete used to be an independent,
    /// hand-rolled enqueue-then-delete implementation here — unlike
    /// `MessageListView`/`AccountDigestView`'s row actions, it never called
    /// `SyncEngine.MessageRemoval.commit(_:summary:accountId:db:)`, so it
    /// never got that method's Task #120 "pending relocation" behavior
    /// (relocate the row into the already-known-locally destination mailbox
    /// immediately, with a negative placeholder UID, instead of just
    /// deleting it and waiting for that mailbox's own next sync to discover
    /// the move) — archiving/deleting/junking straight from the message
    /// body screen wouldn't show up in Archive/Trash/Junk until the next
    /// pull-to-refresh, even though the exact same action from the list
    /// (swipe) or the account digest already relocated instantly. Routing
    /// through `MessageRemoval.commit` here closes that gap by construction
    /// — any future change to that shared commit logic (relocation,
    /// Gmail's no-Archive-mailbox special case, etc.) now automatically
    /// applies to this screen too, instead of needing to be duplicated a
    /// third time.
    ///
    /// Builds the same `ThreadSummary` shape `OtegamiStore.ThreadQuery
    /// .actionTargets(for:db:)` expects: `ThreadSummary(flatMessage:
    /// accountId:)` when `singleMessageId` is set (mirrors
    /// `targetMessageRecords(threadId:singleMessageId:db:)`'s existing
    /// single-message branch, used by `applyPinState`/`applyReadState`
    /// above), or a plain `ThreadSummary(thread:latestMessage:)` for a
    /// grouped-mode thread (`latestMessage` is `nil` here rather than
    /// re-fetching it — `commit`/`actionTargets` only ever read
    /// `summary.thread.id`/`summary.singleMessageId` for a `nil`-
    /// `flatMessageId` summary, never `latestMessage` itself).
    /// Task #165: relaxed from `private` to internal (same module, no
    /// behavior change) so `RootView`'s new ⌘E/⇧⌘U menu-command handlers
    /// (`archiveSelectedThread()`/`toggleReadSelectedThread()`) can build the
    /// same `ThreadSummary` adapter this view's own `commitRemoval(_:)`/
    /// `applyReadState(markingRead:)`-equivalent logic needs, instead of
    /// duplicating this construction a third time.
    nonisolated static func threadSummary(threadId: Int64, singleMessageId: Int64?, accountId: String, db: Database) throws -> ThreadSummary? {
        guard let thread = try ThreadRecord.fetchOne(db, key: threadId) else { return nil }
        if let singleMessageId {
            guard let message = try MessageRecord.fetchOne(db, key: singleMessageId) else { return nil }
            var summary = ThreadSummary(flatMessage: message, accountId: accountId)
            // Task #151: not read by `MessageRemoval.commit`/`actionTargets`
            // itself, but read by `RootView.archiveSelectedThread()` (macOS
            // ⌘E) to pick `.archive` vs `.unarchive`, so it has to carry the
            // same answer this screen's own footer slot shows.
            summary.isArchived = try ThreadQuery.isMessageArchived(messageId: singleMessageId, db: db)
            return summary
        }
        var summary = ThreadSummary(thread: thread, latestMessage: nil)
        // 実機報告 (2026-08-27): `isThreadArchived` (OR 集約) ではなく AND
        // 集約を使う — 理由は `ThreadDetailView.isThreadArchived` の doc
        // comment。この summary の `isArchived` は
        // `RootView.archiveSelectedThread()` が `.archive`/`.unarchive` の
        // 選択にそのまま使うので、OR のままだと ⌘E だけが古い判定で
        // 「アーカイブ解除」に化け、フッターのスロットと食い違う。
        summary.isArchived = try ThreadQuery.isThreadFullyArchived(threadId: threadId, db: db)
        return summary
    }

    /// Shared body for `archiveThread()`/`junkThread()`/`deleteThread()` —
    /// see `threadSummary(threadId:singleMessageId:accountId:db:)`'s doc
    /// comment for why this now delegates the actual removal to
    /// `MessageRemoval.commit` instead of a hand-rolled per-`kind`
    /// enqueue-then-delete. `commit` returns `nil` when nothing was
    /// actually removed (e.g. re-archiving an already-archived message) —
    /// `notifyThreadRemoved()`/`replaySoon()` are skipped entirely in that
    /// case, matching `archiveThread()`'s pre-existing `didArchiveAny`
    /// guard (junk/delete previously had no such guard; unifying on
    /// `commit`'s own nil-check gives them the same, arguably more correct,
    /// behavior for free). 実機報告 (2026-08-27) 以降、その `nil` は黙って
    /// 捨てずに `showActionNotice(_:)` へ回す — 画面に何も起きないまま
    /// 終わるのがこの報告の実態だったため (`actionNotice` の doc comment)。
    private func commitRemoval(_ kind: MessageRemoval.Kind) async {
        guard let accountId else { return }
        do {
            let snapshot = try await environment.database.dbWriter.write { db -> MessageRemoval.Snapshot? in
                guard let summary = try Self.threadSummary(threadId: threadId, singleMessageId: singleMessageId, accountId: accountId, db: db) else {
                    return nil
                }
                return try MessageRemoval.commit(
                    kind, summary: summary, accountId: accountId, db: db,
                    markSeenOnArchive: ArchiveActionSettingsStore.markAsReadOnArchive
                )
            }
            guard let snapshot else {
                // 実機報告「iCloud のメールをアーカイブしたのに受信箱に残る」
                // の根本原因: Archive メールボックスの差分同期が
                // vanished-UID 検知 (サーバー側で消えたメッセージをローカル
                // からも消す処理) を取りこぼすことがあり、サーバーには存在
                // しないメッセージ行がローカル DB に残る (実機調査でユーザー
                // が iCloud.com 上のメールを直接確認: サーバー上は INBOX に
                // しか無かった)。この状態だと `ThreadQuery.deduplicate` の
                // 重複排除ロジックがゴースト行 (uid の大きい方) を代表に
                // 選んでしまい「既にアーカイブ済み」と誤判定する一方、受信箱
                // 一覧の SQL は重複排除を経由せず INBOX 側の実在行を直接見る
                // ため、いつまでも受信箱に残り続ける。
                //
                // 恒久修正 (Archive メールボックスの差分同期側) は別途行う
                // 前提の自己修復: 同じ `messageId` (RFC 822 Message-ID) を
                // 持つ行が role=inbox とそれ以外の両方に実在 UID
                // (`isPendingRelocation == false`) で存在する場合、inbox
                // 以外の側をゴーストとみなして削除する。
                _ = try? await environment.database.dbWriter.write { db in
                    let rawMessages = try MessageRecord.filter(Column("threadId") == threadId).fetchAll(db)
                    guard rawMessages.count > 1 else { return }
                    let mailboxById = try MailboxRecord.filter(Column("accountId") == accountId).fetchAll(db)
                        .reduce(into: [Int64: MailboxRecord]()) { dict, mb in if let id = mb.id { dict[id] = mb } }
                    var byMessageId: [String: [MessageRecord]] = [:]
                    for message in rawMessages where !message.isPendingRelocation {
                        guard let key = message.messageId else { continue }
                        byMessageId[key, default: []].append(message)
                    }
                    var didDeleteGhost = false
                    for group in byMessageId.values {
                        guard group.count > 1 else { continue }
                        let inboxRows = group.filter { mailboxById[$0.mailboxId]?.role == .inbox }
                        let nonInboxRows = group.filter { mailboxById[$0.mailboxId]?.role != .inbox }
                        guard !inboxRows.isEmpty, !nonInboxRows.isEmpty else { continue }
                        for ghost in nonInboxRows {
                            guard let ghostId = ghost.id else { continue }
                            try FTSIndexer.delete(messageId: ghostId, db: db)
                            try MessageRecord.deleteOne(db, key: ghostId)
                            didDeleteGhost = true
                        }
                    }
                    if didDeleteGhost {
                        try ThreadAssigner.recomputeAggregates(threadId: threadId, db: db)
                    }
                }
                showActionNotice(noOpNoticeMessage(for: kind))
                return
            }
            // 実機報告 (数秒「メッセージが見つかりません」が見えてから一覧に
            // 戻る): ここが元は `await replaySoon()` の**後**に
            // `notifyThreadRemoved()` を呼んでいた。ローカル DB からの削除
            // (今は `MessageRemoval.commit`) は `dbWriter.write` が返った
            // 時点で確定済みで、その瞬間 `messages` を購読している
            // `ThreadQuery.messagesObservation`/単一メッセージ observation
            // が空を配信し、`body` の `ContentUnavailableView` (空状態
            // placeholder) がすぐさま描画される。`notifyThreadRemoved()`
            // (→ `MailScreenView.handleThreadRemoved` が次のスレッドを開く
            // か pop する) が `replaySoon()` というネットワーク I/O
            // (opQueue の replay) の完了を待ってからでないと呼ばれなかった
            // ため、その間の数秒間だけ placeholder が見え続けていた。
            // `notifyThreadRemoved()` はローカル DB の反映だけで完結する
            // 処理で `replaySoon()` の結果に依存しないので、先に呼んで
            // 即座に遷移させ、`replaySoon()` はその後 (同じ `Task` の続き
            // として、遷移をブロックせずに) 実行する — 空状態 placeholder
            // は自分の操作では実質見えなくなり、他クライアントでの削除
            // などローカル操作を経由しない消滅のフォールバックとしてのみ
            // 残る。Task #127: この順序 (`notifyThreadRemoved()` →
            // `replaySoon()`) は archive/junk/delete の3操作全てで共有する
            // このヘルパー1箇所にしか存在しないので、以後崩れようがない。
            let deferredToUndo = scheduleRemovalUndo(snapshot, kind: kind, accountId: accountId)
            notifyThreadRemoved()
            // 一覧の「元に戻す」窓に載せた場合、リプレイは窓の満了/
            // トーストの消去/バックグラウンド遷移のときに一覧側が行う。
            if !deferredToUndo {
                await replaySoon()
            }
        } catch is MessageRemoval.ArchiveGuardError {
            // Task #163: pinned — refused by `MessageRemoval.commit` itself
            // (the shared guard every archive path routes through), so
            // nothing was removed and there's nothing to notify/replay for.
            showActionNotice("ピン留め中のためアーカイブできません")
        } catch {
            // TEMP DEBUG (iCloud アーカイブ無反応バグ調査用、後で削除):
            // 通常は "Best-effort — the thread just stays if this fails."
            // として無音で握りつぶしていたが、無音失敗そのものが今回の
            // 調査対象なので、原因特定までの間だけ画面に出す。
            showActionNotice("[DEBUG] commitRemoval error: \(error)")
        }
    }

    /// 確定済みの削除系操作を `removalUndoRelay` 経由で一覧の「元に戻す」
    /// トーストに載せる。橋渡し先が無ければ `false` (呼び出し側が即時
    /// リプレイする)。
    private func scheduleRemovalUndo(_ snapshot: MessageRemoval.Snapshot, kind: MessageRemoval.Kind, accountId: String) -> Bool {
        guard let schedule = removalUndoRelay?.schedule else { return false }
        schedule(snapshot, removalUndoMessage(for: kind), threadId, accountId)
        return true
    }

    private func removalUndoMessage(for kind: MessageRemoval.Kind) -> String {
        let noun = singleMessageId != nil ? "メール" : "スレッド"
        switch kind {
        case .archive: return "\(noun)をアーカイブしました"
        case .unarchive: return "\(noun)のアーカイブを解除しました"
        case .junk: return "\(noun)を迷惑メールにしました"
        case .unjunk: return "\(noun)の迷惑メール指定を解除しました"
        case .delete: return "\(noun)を削除しました"
        }
    }

    /// Task #163: auto-dismissing, undo-less notice — see `actionNotice`'s
    /// doc comment for why this screen needs one at all when every other
    /// action here has none.
    private func showActionNotice(_ message: String) {
        actionNoticeTask?.cancel()
        actionNotice = message
        actionNoticeTask = Task {
            try? await Task.sleep(for: Self.actionNoticeWindow)
            guard !Task.isCancelled else { return }
            actionNotice = nil
        }
    }

    /// トーストのタップで閉じる — タイマー満了と同じ扱い。
    func dismissActionNotice() {
        actionNoticeTask?.cancel()
        actionNotice = nil
    }

    /// 実機報告 (2026-08-27): `MessageRemoval.commit` が `nil` を返した
    /// (対象が全てスキップされた) ときの文言。`actionNotice` の doc comment
    /// 参照 — 無音で終わらせないためだけのもので、正常な操作では出ない。
    private func noOpNoticeMessage(for kind: MessageRemoval.Kind) -> String {
        switch kind {
        case .archive: "アーカイブできるメールがありません"
        case .unarchive: "アーカイブ解除できるメールがありません"
        case .junk: "迷惑メールにできるメールがありません"
        case .unjunk: "迷惑メールを解除できるメールがありません"
        case .delete: "削除できるメールがありません"
        }
    }

    /// Task #184: routes to `.unarchive` instead of `.archive` whenever
    /// `isThreadArchived` — the same single entry point `footerToolbar`'s
    /// archive slot and every per-row macOS context menu already call, so
    /// neither surface needs its own branch (`archiveButton`'s/
    /// `contextMenuContent`'s doc comments only need to swap the *label/
    /// icon*, not duplicate this decision).
    func archiveThread() {
        Task { await commitRemoval(isThreadArchived ? .unarchive : .archive) }
    }

    /// 「迷惑メール解除」: `archiveThread()` と同じ形で、`isThreadJunk` の
    /// ときだけ `.junk` の代わりに `.unjunk` へ振り分ける — フッター
    /// ツールバーの迷惑メールスロットも macOS の行コンテキストメニューも
    /// この 1 箇所を呼ぶので、ラベル/アイコンを差し替える側は判断を
    /// 持たなくてよい。
    func junkThread() {
        Task { await commitRemoval(isThreadJunk ? .unjunk : .junk) }
    }

    func deleteThread() {
        Task { await commitRemoval(.delete) }
    }

    /// 実機フィードバック第3弾 (A): what "…" menu's archive/junk/delete
    /// operations should actually touch — every message in `threadId` for
    /// a grouped-mode open (unchanged), or just `singleMessageId` for a
    /// flat-mode one. Mirrors `OtegamiStore.ThreadQuery.actionTargets(for:
    /// db:)`'s exact same narrowing for `MessageListView`'s row actions —
    /// see that method's doc comment for the real-device report both fix.
    ///
    /// `nonisolated static`, taking `threadId`/`singleMessageId` as plain
    /// `Int64`/`Int64?` parameters rather than reading `self` — an
    /// *instance* method called from inside a `dbWriter.write { db in ... }`
    /// closure implicitly captures `self` (a non-`Sendable` `View`) to
    /// resolve the call, which Swift 6 strict concurrency flags as "sending
    /// 'db' risks causing data races". Plain `static` alone isn't enough
    /// either — every member of a `View`-conforming type, `static` methods
    /// included, is implicitly `@MainActor`-isolated (confirmed by `make
    /// mac`'s error switching from blaming `self` to blaming a `static`
    /// method call once this was first made `static`, then finally
    /// compiling once `nonisolated` was added), while the closure passed to
    /// `dbWriter.write` runs task-isolated, not main-actor-isolated — the
    /// exact mismatch "sending 'db' risks causing data races" describes.
    private nonisolated static func targetMessageRecords(threadId: Int64, singleMessageId: Int64?, db: Database) throws -> [MessageRecord] {
        if let singleMessageId {
            return try MessageRecord.fetchOne(db, key: singleMessageId).map { [$0] } ?? []
        }
        return try ThreadQuery.messages(threadId: threadId, db: db)
    }

    /// See `onThreadRemoved`'s doc comment: reports the removal upward when
    /// wired, falling back to this screen's own pre-existing `dismiss()`
    /// otherwise.
    ///
    /// 実機フィードバック第3弾 (A): always just `dismiss()`s for a flat-mode
    /// open (`isFlatModeEntry`), never calling `onThreadRemoved` even when
    /// it's wired — `MessagePostActionSettingsStore.nextThreadId`'s「次の
    /// メールを開く」resolves against `currentThreadOrder`, an ordered list
    /// of *real* thread ids (`MessageListView.onSummariesChanged`), not
    /// per-message ids; the caller has no way to know *which* message within
    /// the resolved next thread id should open in single-message mode, so
    /// honoring 「次のメールを開く」 here would silently reopen the right
    /// thread but in the wrong (full accordion) mode. Falling back to "戻る"
    /// unconditionally for this entry point is a deliberate, documented
    /// scope limit rather than an attempt to thread per-message ordering
    /// through every caller for a setting whose default is already
    /// "メール一覧に戻る".
    ///
    /// Checks `isFlatModeEntry`, not `singleMessageId == nil` — see that
    /// property's doc comment: the two are functionally equivalent again
    /// today (Task #136 reverted the brief `ThreadSelectionView`-era window
    /// where they could disagree), but this still names the actual
    /// distinction that matters here rather than relying on that equivalence
    /// holding. A grouped-mode entry (a 1-message thread, or this view's own
    /// multi-message accordion) still very much wants 「次のメールを開く」
    /// to keep working — only a truly flat-mode (or flat search-result)
    /// entry has the "which message within the next thread" ambiguity this
    /// scope limit exists for.
    private func notifyThreadRemoved() {
        if let onThreadRemoved, !isFlatModeEntry {
            onThreadRemoved(threadId)
        } else {
            dismiss()
        }
    }

    private func replaySoon() async {
        await BackgroundGrace.run(name: "otegami.replayOpQueue") {
            await replayNow()
        }
    }

    private func replayNow() async {
        guard let accountId, let account = environment.accounts.first(where: { $0.id == accountId }) else { return }
        guard let auth = try? await environment.auth(for: account) else { return }
        _ = try? await environment.syncCoordinator.replayOpQueue(for: account, auth: auth)
    }
}
