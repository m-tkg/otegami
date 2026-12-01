import Foundation

/// 通知が指すメールの「メールボックスに依存しない」識別子。
///
/// push ペイロードが運ぶのは `accountId`/`uidNext`/`latestUid` だけで、これは
/// 「INBOX 内の UID」でしかメールを指せない。通知を受け取った後にそのメールを
/// アーカイブすると、行は Archive/All Mail へ移る (`MessageRemoval.commit(.archive)`
/// は同じ行 `id` のまま mailbox と uid を付け替え、Gmail で All Mail 側に
/// 既にコピーがある場合は INBOX 行を消す) ので、INBOX/UID の照合では二度と
/// 見つからない (実機報告「アーカイブ済みのメールを通知から開くと表示できない」)。
///
/// そこで Notification Service Extension が同期済みの行から
/// ローカル行 `id` とヘッダ `Message-ID` を通知の `userInfo` へ刻み
/// (`stamp(into:)`)、本体タップ側が読み戻して (`init(userInfo:)`)
/// `PushNotificationActionExecutor.resolveOpenTarget` のフォールバック照合に使う。
public struct PushNotificationMessageIdentity: Equatable, Hashable, Sendable {
    /// `userInfo` のキー名 — Extension (書き込み) とアプリ (読み込み) が
    /// 共有する唯一の定義。
    public static let rowIdKey = "otegamiMessageRowId"
    public static let headerMessageIdKey = "otegamiHeaderMessageId"

    public var rowId: Int64?
    public var headerMessageId: String?

    public init(rowId: Int64? = nil, headerMessageId: String? = nil) {
        self.rowId = rowId
        self.headerMessageId = headerMessageId
    }

    /// 両方とも無ければ `nil` (刻印の無い従来の通知)。
    public init?(userInfo: [AnyHashable: Any]) {
        let rowId = (userInfo[Self.rowIdKey] as? NSNumber)?.int64Value
        let header = (userInfo[Self.headerMessageIdKey] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let headerMessageId = (header?.isEmpty == false) ? header : nil
        guard rowId != nil || headerMessageId != nil else { return nil }
        self.init(rowId: rowId, headerMessageId: headerMessageId)
    }

    /// `userInfo` に識別子を刻む。値の無い側は書かない。
    public func stamp(into userInfo: inout [AnyHashable: Any]) {
        if let rowId { userInfo[Self.rowIdKey] = NSNumber(value: rowId) }
        if let headerMessageId, !headerMessageId.isEmpty { userInfo[Self.headerMessageIdKey] = headerMessageId }
    }
}
