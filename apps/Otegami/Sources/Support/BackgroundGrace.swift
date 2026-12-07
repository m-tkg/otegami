import Foundation
import GRDB
#if os(iOS)
import UIKit
#endif

/// アプリがバックグラウンドへ移る直前に始めた短い処理 (アーカイブ/削除後の
/// opQueue リプレイなど) を、iOS に中断されず最後まで走らせるための
/// `UIApplication.beginBackgroundTask` ラッパー。macOS では何もしない。
///
/// 背景: 5 秒の Undo 窓の後 (またはバックグラウンド移行時) に行う IMAP への
/// 反映が保護されていないと、操作直後にアプリを離れた場合に iOS が途中で
/// suspend し、サーバー側のアーカイブが次回のフォアグラウンドまで遅れる。
///
/// 期限切れハンドラは `PushTokenCenter.withPushActionBackgroundTask` と同じく
/// `Database.suspendNotification` を先に投げる (0xDEAD10CC 対策、
/// `docs/architecture.md` の Known pitfalls 参照)。
@MainActor
enum BackgroundGrace {
    /// バックグラウンドタスクを **同期的に** 開始してから非同期処理 `body` を
    /// 起動する。`Task { }` の中で開始すると登録前に suspend され得るので、
    /// scenePhase 変化のバックストップなど「今まさに離れる」経路はこちらを使う。
    static func launch(name: String, _ body: @escaping @MainActor @Sendable () async -> Void) {
        let token = begin(name: name)
        Task { @MainActor in
            await body()
            token.end()
        }
    }

    /// `body` の実行をバックグラウンドタスクで包む。
    static func run(name: String, _ body: () async -> Void) async {
        let token = begin(name: name)
        await body()
        token.end()
    }

    private static func begin(name: String) -> Token {
        let token = Token()
        #if os(iOS)
        token.id = UIApplication.shared.beginBackgroundTask(withName: name) {
            NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
            token.end()
        }
        #endif
        return token
    }

    @MainActor
    private final class Token {
        #if os(iOS)
        var id: UIBackgroundTaskIdentifier = .invalid
        #endif

        func end() {
            #if os(iOS)
            guard id != .invalid else { return }
            let current = id
            id = .invalid
            UIApplication.shared.endBackgroundTask(current)
            #endif
        }
    }
}
