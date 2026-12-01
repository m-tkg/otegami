#if os(iOS)
import UIKit
import UserNotifications
import GRDB
import OtegamiRelayAPI
import PushRelayClient
import SyncEngine

/// Bridges `UIApplicationDelegate`'s callback-based APNs device-token
/// registration into a single `async throws` call
/// (`PushSettingsStore.enable(...)` awaits this) — `AppDelegate` below
/// forwards both the success and failure callbacks here.
///
/// M9 bug fix (see `docs/verify.md`'s "M9 追補" section):
/// `requestToken()` used to call *only*
/// `UIApplication.registerForRemoteNotifications()`, which registers for
/// APNs device tokens but does **not** request the user-visible
/// notification permission (`UNUserNotificationCenter`'s
/// alert/badge/sound authorization is a separate, iOS-10-vintage API).
/// That meant the app never actually had permission to *display* a
/// notification even after a real device token was obtained and a push
/// was delivered — a production bug, not just a simulator limitation.
/// `requestToken()` now resolves notification authorization first (via
/// `NotificationPermissionResolver`, `PushRelayClient` module — unit
/// tested there as `NotificationPermissionResolverTests` since this actor
/// itself has no unit-test target) and throws
/// `PushTokenError.notificationPermissionDenied` before ever touching
/// `registerForRemoteNotifications()` if that's declined.
///
/// M9 constraint still holds independently of the above:
/// the iOS **simulator** never actually receives a device token —
/// `UIApplication.registerForRemoteNotifications()` on a simulator either
/// never calls back at all or (depending on OS version) calls the failure
/// delegate method, *even when notification authorization itself was
/// granted*. `requestToken()` doesn't try to special-case this; it simply
/// surfaces whatever the OS reports (usually a failure delegate call or a
/// timeout), and `PushNotificationSettingsView` is the layer that turns
/// "no token" into a "この環境では有効化できません（実機が必要です）"
/// message rather than a crash — see that view's doc comment.
actor PushTokenCenter {
    static let shared = PushTokenCenter()

    enum PushTokenError: Error {
        case registrationFailed(String)
        case timedOut
        /// The user declined (or had previously declined) the
        /// `UNUserNotificationCenter` alert/badge/sound authorization
        /// prompt. Distinct from `.registrationFailed`, which is an APNs
        /// device-token registration failure — this happens *before* that
        /// step is even attempted.
        case notificationPermissionDenied
    }

    private var pendingContinuation: CheckedContinuation<String, Error>?

    private init() {}

    /// Resolves notification authorization (prompting the user only if
    /// undetermined — see `NotificationPermissionResolver`'s doc comment
    /// for the authorized/denied/notDetermined handling), then calls
    /// `UIApplication.registerForRemoteNotifications()` and awaits the
    /// delegate callback, with a generous timeout (real devices respond in
    /// well under a second when notifications are already authorized; the
    /// simulator either never responds or fails fast, so this mostly
    /// exists to avoid hanging forever there).
    func requestToken(timeoutSeconds: UInt64 = 10) async throws -> String {
        let outcome = await NotificationPermissionResolver.resolve(using: UNUserNotificationCenter.current())
        guard outcome == .granted else {
            throw PushTokenError.notificationPermissionDenied
        }
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                try await withCheckedThrowingContinuation { continuation in
                    Task { await self.setContinuation(continuation) }
                    Task { @MainActor in
                        UIApplication.shared.registerForRemoteNotifications()
                    }
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: timeoutSeconds * 1_000_000_000)
                throw PushTokenError.timedOut
            }
            guard let result = try await group.next() else { throw PushTokenError.timedOut }
            group.cancelAll()
            return result
        }
    }

    private func setContinuation(_ continuation: CheckedContinuation<String, Error>) {
        pendingContinuation = continuation
    }

    /// Called by `AppDelegate.application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    func didRegister(tokenData: Data) {
        let token = tokenData.map { String(format: "%02x", $0) }.joined()
        pendingContinuation?.resume(returning: token)
        pendingContinuation = nil
    }

    /// Called by `AppDelegate.application(_:didFailToRegisterForRemoteNotificationsWithError:)`.
    func didFail(error: any Error) {
        pendingContinuation?.resume(throwing: PushTokenError.registrationFailed("\(error)"))
        pendingContinuation = nil
    }
}

/// `UIApplicationDelegate` — receives the two APNs registration callbacks
/// and forwards them to `PushTokenCenter`, and (as a
/// `UNUserNotificationCenterDelegate`) handles push notification action
/// buttons ("既読にする"/"アーカイブ" — see `PushNotificationActionCategory`).
/// Wired via `@UIApplicationDelegateAdaptor` in `OtegamiApp`.
///
/// `@MainActor`: both `UIApplicationDelegate`'s and (implicitly, via
/// `NSObjectProtocol`) `UNUserNotificationCenterDelegate`'s requirements are
/// expected to run on the main thread, and every method here except
/// `userNotificationCenter(_:didReceive:withCompletionHandler:)` is inferred
/// main-actor-isolated as a result. That one method is carved out as
/// `nonisolated` instead (see its own doc comment) — its SDK-declared
/// protocol requirement is itself `nonisolated`, and a main-actor-isolated
/// override can't satisfy a `nonisolated` requirement under Swift 6 strict
/// concurrency.
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    /// 実クラッシュ調査 (TestFlight v1.14.1, iPad, `0xDEAD10CC`) 「穴3」:
    /// see `beginLaunchBackgroundTaskIfNeeded(application:)`'s doc comment.
    private var launchBackgroundTaskId: UIBackgroundTaskIdentifier = .invalid

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        PushNotificationActionCategory.registerPushNotificationCategories()
        beginLaunchBackgroundTaskIfNeeded(application: application)
        // 実クラッシュ調査 (0xDEAD10CC) 「穴5」: `scenePhase`-driven suspend
        // (`OtegamiApp.handleScenePhaseChange`'s `.background`/`.inactive`
        // case, and this file's own synchronous pre-post — see
        // `OtegamiApp.swift`'s matching doc comment) depends on a `UIScene`
        // actually existing to fire `onChange(of: scenePhase)` at all. A
        // background-launched process (silent push, a notification action)
        // isn't guaranteed to ever get one — falls back to the lower-level,
        // `UIApplicationDelegate`-era `UIApplication
        // .didEnterBackgroundNotification`, which UIKit posts independently
        // of the SwiftUI scene lifecycle, as a second, redundant trigger for
        // the exact same `Database.suspendNotification` post. Redundant
        // with every other path that can post it is fine — GRDB's own
        // suspend()/resume() are idempotent (`DatabaseSuspensionTracker`'s
        // doc comment). Registered once for the process's lifetime (this
        // `AppDelegate` singleton is never deallocated), so no matching
        // `removeObserver` — same "lives forever" reasoning as
        // `PushDatabaseChangeObserver`'s Darwin notification registration.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil
        ) { _ in
            NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
        }
        return true
    }

    /// 実クラッシュ調査 (TestFlight v1.14.1, iPad, `0xDEAD10CC`) 「穴3」: a
    /// notification action (`MARK_READ`/`ARCHIVE`, `options: []`) or silent
    /// push can cold-launch this app **entirely in the background** — the
    /// real crash happened 3.3 seconds into exactly such a launch, mid-write,
    /// before this launch sequence (`OtegamiApp.init()`/`AppEnvironment
    /// .init()`, which itself does several synchronous shared-database
    /// writes — see `AppEnvironment.swift`'s doc comments — followed by the
    /// first `scenePhase` handler) had secured any background execution
    /// grace at all. `beginBackgroundTask` here covers that entire sequence,
    /// not just `PushNotificationActionHandler.handle(...)`'s own work
    /// (which additionally wraps itself the same way — see
    /// `userNotificationCenter(_:didReceive:withCompletionHandler:)` below —
    /// for the case where this launch-level task has already ended by the
    /// time the action itself runs).
    ///
    /// Only begun when `applicationState == .background` — i.e. genuinely a
    /// background launch. An ordinary user-initiated launch (tapping the
    /// app icon) starts `.inactive`→`.active`, where foregrounding itself
    /// already keeps the process alive; no extra grace needed there.
    ///
    /// Closed on a fixed timeout (`launchBackgroundTaskGraceSeconds`) rather
    /// than tied to any specific `scenePhase` transition: gating the end on
    /// "whichever phase happens to fire" risks never calling
    /// `endBackgroundTask` at all if that particular transition doesn't
    /// occur (an edge case on a future OS version, or this launch racing an
    /// even earlier termination) — leaving a background task open
    /// indefinitely is its own (lesser, but real) misbehavior, distinct from
    /// `0xDEAD10CC`. The expiration handler (if the OS reclaims the grace
    /// period before the timeout) posts GRDB's suspend notification first,
    /// same reasoning as `OtegamiApp.swift`'s synchronous pre-post: better
    /// to proactively fail any in-flight new lock acquisition with
    /// `SQLITE_INTERRUPT`/`SQLITE_ABORT` than let the OS catch this process
    /// mid-write.
    private func beginLaunchBackgroundTaskIfNeeded(application: UIApplication) {
        guard application.applicationState == .background else { return }
        launchBackgroundTaskId = application.beginBackgroundTask(withName: "otegami.backgroundLaunch") { [weak self] in
            NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
            self?.endLaunchBackgroundTaskIfNeeded()
        }
        guard launchBackgroundTaskId != .invalid else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.launchBackgroundTaskGraceSeconds) { [weak self] in
            self?.endLaunchBackgroundTaskIfNeeded()
        }
    }

    private func endLaunchBackgroundTaskIfNeeded() {
        guard launchBackgroundTaskId != .invalid else { return }
        UIApplication.shared.endBackgroundTask(launchBackgroundTaskId)
        launchBackgroundTaskId = .invalid
    }

    /// Generous relative to the ~3.3s the real crash's own write took, and
    /// comfortably inside iOS's own background-launch execution budget —
    /// just needs to outlast `AppEnvironment.init()` plus the first
    /// `scenePhase` handler pass, not the whole ~30s a notification action's
    /// own background task (`userNotificationCenter(_:didReceive:
    /// withCompletionHandler:)`) can use.
    private static let launchBackgroundTaskGraceSeconds: TimeInterval = 10

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        Task { await PushTokenCenter.shared.didRegister(tokenData: deviceToken) }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        Task { await PushTokenCenter.shared.didFail(error: error) }
    }

    /// Handles a tap on one of `PushNotificationActionCategory`'s action
    /// buttons (`MARK_READ`/`ARCHIVE`), or a tap on the notification body
    /// itself (`UNNotificationDefaultActionIdentifier`) — that default tap
    /// hands the payload's `accountId`/`uidNext` straight to
    /// `PushNotificationOpenCoordinator` so `MailScreenView` can navigate
    /// to `PushNotificationOpenView` (a loading screen) the moment the app
    /// finishes launching/foregrounding; resolving the target message (and
    /// the INBOX-only priority sync a not-yet-synced message needs — see
    /// `AppEnvironment.resolvePushNotificationOpenTarget`) happens inside
    /// that view, with visible progress and a retry path, instead of here.
    /// The dismiss identifier (`UNNotificationDismissActionIdentifier`,
    /// swiping it away) falls through to the `nil` case in `action(for:)` —
    /// same as an unparseable payload — and just calls
    /// `completionHandler()` immediately.
    ///
    /// v1.3.8 production crash (`UIApplication
    /// ._updateStateRestorationArchiveForBackgroundEvent:...` asserting
    /// inside `_performBlockAfterCATransactionCommitSynchronizes:`, observed
    /// on a `Foreground`-role process): the default-tap branch used to await
    /// target resolution — by then already doing an IMAP round trip for
    /// the priority sync — before calling `completionHandler()`. A default
    /// tap simultaneously foregrounds the app (the whole point of tapping a
    /// notification body) *and* is, from `UNUserNotificationCenter`'s
    /// perspective, still an in-flight background notification-handling
    /// call until `completionHandler()` fires. Holding that background call
    /// open for a multi-second IMAP connect while the app was already
    /// foregrounding raced UIKit's own foreground/background state-restoration
    /// bookkeeping and tripped an internal assertion. Since then the whole
    /// resolution moved into `PushNotificationOpenView` (so a slow/failed
    /// sync shows a loading/retry screen instead of silently opening
    /// nothing), leaving this branch with nothing async at all: call
    /// `completionHandler()` immediately and post the pending request. The
    /// action-button branch below (`MARK_READ`/`ARCHIVE`) keeps awaiting
    /// its work before calling back — those never foreground the app, so
    /// there's no such race, and `PushNotificationActionHandler
    /// .handle(...)`'s local DB write + best-effort IMAP replay still needs
    /// the OS's background execution window to actually finish before the
    /// process risks being suspended.
    ///
    /// `nonisolated`: this protocol requirement is itself `nonisolated` in
    /// the SDK overlay — an `@MainActor`-isolated override can't satisfy a
    /// `nonisolated` requirement (Swift 6 strict concurrency), and nothing
    /// in this body needs main-actor isolation anyway (it only reads the
    /// immutable `response`/`completionHandler` parameters and calls other
    /// `nonisolated`/free-standing async work).
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        guard let payload = Self.parsePayload(response.notification.request.content.userInfo) else {
            completionHandler()
            return
        }

        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            // See this method's doc comment (v1.3.8 crash) for why this
            // branch calls back immediately and does nothing async —
            // target resolution lives in `PushNotificationOpenView` now.
            completionHandler()
            // アーカイブ済みメールを開くための識別子 (Extension が刻印)。
            let identity = PushNotificationMessageIdentity(userInfo: response.notification.request.content.userInfo)
            Task { @MainActor in
                PushNotificationOpenCoordinator.shared.setPendingRequest(
                    accountId: payload.accountId, uidNext: payload.uidNext, latestUid: payload.latestUid,
                    identity: identity
                )
            }
            return
        }

        // `completionHandler`'s type (`() -> Void`, not `@Sendable`) can't
        // prove Sendable-safe capture into `Task {}`'s closure under strict
        // concurrency — `NonSendableCompletionHandlerBox` (below) is the
        // standard `@unchecked Sendable` wrapper for exactly this shape: a
        // plain callback that the OS itself only ever calls once,
        // synchronously, from whatever thread this delegate method already
        // ran on, so there is no real data race here to catch.
        let boxedCompletionHandler = NonSendableCompletionHandlerBox(completionHandler)

        guard let action = Self.action(for: response.actionIdentifier) else {
            completionHandler()
            return
        }
        Task {
            // 実クラッシュ調査 (0xDEAD10CC) 「穴1」: see
            // `withPushActionBackgroundTask(name:_:)`'s doc comment.
            await Self.withPushActionBackgroundTask(name: "otegami.pushNotificationAction") {
                await PushNotificationActionHandler.handle(
                    action: action, accountId: payload.accountId, uidNext: payload.uidNext, latestUid: payload.latestUid
                )
            }
            boxedCompletionHandler.value()
        }
    }

    /// 実クラッシュ調査 (TestFlight v1.14.1, iPad, `0xDEAD10CC`) 「穴1」:
    /// wraps `body` in `UIApplication.beginBackgroundTask`/`endBackgroundTask`,
    /// giving `PushNotificationActionHandler.handle(...)`'s local DB write +
    /// best-effort IMAP replay real execution time past the point iOS would
    /// otherwise consider suspending this backgrounded process — mirrors
    /// `PendingSendCoordinator.finalizeNow()`'s identical pattern (see that
    /// method's doc comment) for the same underlying reason: a process
    /// suspended (or killed) mid-write while still holding the shared App
    /// Group database's SQLite lock is `0xDEAD10CC`
    /// (`docs/architecture.md`'s Known pitfalls e.). The expiration handler
    /// — called if the grace period itself runs out before `body` finishes
    /// — posts GRDB's suspend notification (`Database.suspendNotification`)
    /// first, same reasoning as `OtegamiApp.swift`'s synchronous pre-post
    /// and `beginLaunchBackgroundTaskIfNeeded(application:)` above: better
    /// to make any DB access still in flight fail fast with
    /// `SQLITE_INTERRUPT`/`SQLITE_ABORT` (`PushNotificationActionExecutor`
    /// retries its own durable write against exactly that — see its doc
    /// comment) than let the OS catch this process mid-write.
    ///
    /// `@MainActor`: `UIApplication.shared.beginBackgroundTask`/
    /// `endBackgroundTask` are main-actor-isolated APIs. `static` (not an
    /// instance method) so the call site above doesn't need to carry `self`
    /// across the isolation boundary.
    @MainActor
    private static func withPushActionBackgroundTask(name: String, _ body: @Sendable () async -> Void) async {
        // `BackgroundTaskBox` (below), not a plain captured `var`: the
        // expiration handler is an escaping `@Sendable` closure, and Swift 6
        // strict concurrency flags mutating a captured local `var` from one
        // ("mutated after capture by sendable closure") — a reference type
        // sidesteps that by mutating a property through a `let`-captured
        // reference instead.
        let box = BackgroundTaskBox()
        box.id = UIApplication.shared.beginBackgroundTask(withName: name) {
            NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
            UIApplication.shared.endBackgroundTask(box.id)
        }
        defer {
            if box.id != .invalid {
                UIApplication.shared.endBackgroundTask(box.id)
            }
        }
        await body()
    }

    /// Maps `UNNotificationResponse.actionIdentifier` to the
    /// `SyncEngine.PushNotificationAction` it requests — `nil` for anything
    /// that isn't one of `PushNotificationActionCategory`'s two action
    /// buttons. A plain `static func` (rather than inlined in the delegate
    /// method above) so a unit test can exercise this branching without
    /// constructing a real `UNNotificationResponse`. `nonisolated`: a pure
    /// function touching no main-actor state, and unit tests calling it
    /// directly have no reason to hop to the main actor first.
    nonisolated static func action(for actionIdentifier: String) -> PushNotificationAction? {
        switch actionIdentifier {
        case PushNotificationActionCategory.markReadActionIdentifier:
            .markRead
        case PushNotificationActionCategory.archiveActionIdentifier:
            .archive
        default:
            nil
        }
    }

    /// Byte-for-byte the same logic as `NotificationService.parsePayload(_:)`
    /// (`apps/Otegami/NotificationService/NotificationService.swift`) —
    /// duplicated rather than shared, since an app extension's source files
    /// aren't importable from the app target (that file's own doc comment on
    /// its `private` → `internal` relaxation makes the same point).
    /// `nonisolated` for the same reason as `action(for:)` above.
    ///
    /// **実機バグ (Gmail で通知をタップしてもメールが開けない)**: この
    /// 「byte-for-byte 同じ」という約束は、Phase 3 がリレー由来の envelope
    /// フィールドを追加したときに**片側だけ**破られていた — Extension 側は
    /// `latestUid` を読むようになったのに、こちらは `accountId`/`uidNext`
    /// しか読まないままだった。その結果、通知の文言 (Extension 側) は正しい
    /// メールを指しているのに、本体タップの解決 (`PushNotificationOpenView`
    /// → `PushNotificationActionExecutor.targetUID(uidNext:latestUid:)`) だけ
    /// が `uidNext - 1` の推測に取り残され、UIDNEXT が飛ぶサーバー (Gmail)
    /// では存在しない UID を探し続けて「メールを読み込めませんでした」で
    /// 固定されていた。教訓として、**このアプリが今は読まないフィールドも
    /// 含めて全フィールドを写す** — 片側だけ増えるのを構造的に防ぐため
    /// (`PushTokenCenterPayloadParsingTests` が両者の一致を固定している)。
    nonisolated static func parsePayload(_ userInfo: [AnyHashable: Any]) -> PushNotificationPayload? {
        guard let accountId = userInfo["accountId"] as? String,
              let uidNext = userInfo["uidNext"] as? Int
        else { return nil }
        return PushNotificationPayload(
            accountId: accountId,
            uidNext: uidNext,
            latestUid: (userInfo["latestUid"] as? NSNumber)?.int64Value,
            latestFromName: userInfo["latestFromName"] as? String,
            latestFromAddress: userInfo["latestFromAddress"] as? String,
            latestSubject: userInfo["latestSubject"] as? String,
            previewCount: userInfo["previewCount"] as? Int
        )
    }
}

/// A completion-handler-shaped closure (`() -> Void`, not `@Sendable`) can't
/// be proven safe to capture into a `Task {}` closure under Swift 6 strict
/// concurrency's region isolation — this box exists solely to let
/// `AppDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:)`
/// carry `completionHandler` across that boundary. `@unchecked Sendable` is
/// justified the same way it is for every other framework completion
/// handler wrapped this way in this codebase: the OS calls it exactly once,
/// synchronously, and this type never touches `value` from more than one
/// place at a time.
private struct NonSendableCompletionHandlerBox: @unchecked Sendable {
    let value: () -> Void

    init(_ value: @escaping () -> Void) {
        self.value = value
    }
}

/// A reference-type box for `UIBackgroundTaskIdentifier` — see
/// `withPushActionBackgroundTask(name:_:)`'s doc comment on why this exists
/// instead of a captured local `var`: its expiration-handler closure is
/// `@escaping`, and mutating a plain captured `var` from there is flagged
/// under Swift 6 strict concurrency ("mutated after capture by sendable
/// closure"). `@unchecked Sendable`: `beginBackgroundTask`'s expiration
/// handler and this function's own `defer` are the only two places that
/// ever touch `id`, both scoped to the single call this box is created for.
private final class BackgroundTaskBox: @unchecked Sendable {
    var id: UIBackgroundTaskIdentifier = .invalid
}

/// The real-world implementation of `NotificationPermissionChecking`
/// (`PushRelayClient` module) — the options passed to
/// `requestAuthorization(options:)` are fixed here (`[.alert, .badge,
/// .sound]`, the standard set for a mail app's new-message notifications;
/// no `.provisional`/`.criticalAlert`, which aren't appropriate for this
/// use case).
extension UNUserNotificationCenter: NotificationPermissionChecking {
    public func currentAuthorizationStatus() async -> NotificationAuthorizationStatus {
        switch await notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            .authorized
        case .denied:
            .denied
        case .notDetermined:
            .notDetermined
        @unknown default:
            .notDetermined
        }
    }

    public func requestAuthorization() async throws -> Bool {
        try await requestAuthorization(options: [.alert, .badge, .sound])
    }
}
#endif
