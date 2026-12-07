import Foundation
import SyncEngine

/// 詳細画面 (`ThreadDetailView`) のアーカイブ/迷惑メール/削除を、一覧
/// (`MessageListView`) のスワイプ操作と同じ「元に戻す」トーストに載せる
/// ための橋渡し。
///
/// 詳細画面は一覧とは別の View 階層 (push 先) にあるため `scheduleUndo`
/// を直接呼べない。そこで一覧側が `onAppear` で `schedule` を登録し、
/// 詳細側は `MessageRemoval.commit` で得たスナップショットをここへ渡す。
/// トーストの描画・5 秒窓・opQueue リプレイの遅延・バックグラウンド時の
/// 確定は一覧側の既存実装 (`scheduleUndo`/`dismissPendingUndo`) がそのまま
/// 担うので、二重実装にならない。
///
/// `schedule` が `nil` (一覧が存在しない文脈: 通知タップ・検索結果など) の
/// ときは、詳細側が従来どおり即時リプレイする。
@MainActor
final class RemovalUndoRelay {
    /// 引数: スナップショット / トーストの文言 / スレッド ID / アカウント ID。
    var schedule: ((MessageRemoval.Snapshot, String, Int64, String) -> Void)?
}
