import AppKit
import WorkKeyingCore

// MARK: - 前のアプリに戻る（v0.6.1）

/// 前面になったアプリの履歴を追い、「前のアプリに戻る」で直前のアプリを前面にする。履歴の規則は Core の RecentAppHistory、
/// 切り替え中の扱いは PreviousAppSwitchSession。
///
/// - 追うのは通常のアプリ（Dock・⌘Tab に出るもの）だけ。メニューバーのアプリ・ランチャーの一時的なウィンドウは戻る先にしない
/// - Work Keying 自身は追わない（設定画面・パネルから押しても、最後に使っていたほかのアプリへ戻る）
/// - 終了したアプリは、終了の通知と、戻る直前の確認の両方で飛ばす
/// - 前面化は頼んだだけでは成功としない。前面になった通知（または期限の時点で前面にいること）で成功を知らせ、
///   期限までに前面にならなければ失敗を知らせる（v0.6.1 第1回レビュー 中3）
@MainActor
final class PreviousAppService {
    static let shared = PreviousAppService()

    private var history = RecentAppHistory(ownPID: ProcessInfo.processInfo.processIdentifier)
    private var session = PreviousAppSwitchSession()
    private var observers: [NSObjectProtocol] = []

    /// 履歴を追い始める（起動時に1回）。今の前面のアプリを最初の履歴にする。
    func start() {
        guard observers.isEmpty else { return }
        if let front = NSWorkspace.shared.frontmostApplication { record(front) }
        let nc = NSWorkspace.shared.notificationCenter
        observers.append(nc.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { if let app { PreviousAppService.shared.activated(app) } }
        })
        observers.append(nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            MainActor.assumeIsolated { if let pid { PreviousAppService.shared.history.terminated(pid: pid) } }
        })
    }

    private func activated(_ app: NSRunningApplication) {
        record(app)
        // 切り替え先が前面になったら成功を知らせる（ほかのアプリが前面になったら、切り替えは終わり）
        if let done = session.activated(pid: app.processIdentifier) { succeeded(done) }
    }

    private func record(_ app: NSRunningApplication) {
        guard app.activationPolicy == .regular, !app.isTerminated else { return }
        history.activated(RecentApp(pid: app.processIdentifier, bundleID: app.bundleIdentifier, name: app.localizedName))
    }

    /// 直前のアプリを前面にする。前面化を頼めなかったら次の候補を試す。戻る先が無ければ知らせる。
    func switchBack() {
        let now = ProcessInfo.processInfo.systemUptime
        // 切り替え中（前面になった通知の前）に押したら、切り替え先を今の前面とみなす
        let front = session.effectiveFront(reported: NSWorkspace.shared.frontmostApplication?.processIdentifier, now: now)
        var tried = Set<Int32>()
        var failed: RecentApp?
        while let target = history.target(frontPID: front, excluding: tried, isAlive: { pid in
            NSRunningApplication(processIdentifier: pid).map { !$0.isTerminated } ?? false
        }) {
            tried.insert(target.pid)
            guard let app = NSRunningApplication(processIdentifier: target.pid) else { continue }
            app.unhide()
            // Work Keying のウィンドウ（設定画面など）が前面なら、前面を明け渡してから切り替える（macOS 14 の協調的な前面化）
            if NSApp.isActive { NSApp.yieldActivation(to: app) }
            guard app.activate(options: [.activateAllWindows]) else {
                failed = failed ?? target
                continue
            }
            // 頼めた。前面になった通知を待ち、期限で成否を確かめる
            let token = session.begin(target: target, now: now)
            DispatchQueue.main.asyncAfter(deadline: .now() + PreviousAppSwitchSession.window) {
                MainActor.assumeIsolated { PreviousAppService.shared.expire(token) }
            }
            return
        }
        session.cancel()
        NSSound.beep()
        Toast.show(failed.map(PreviousAppMessage.activationFailed) ?? PreviousAppMessage.noTarget, symbol: "exclamationmark.triangle.fill")
    }

    /// 期限までに前面になった通知が来なかった。今の前面が切り替え先なら成功（通知を取りこぼした）、違えば失敗を知らせる。
    private func expire(_ token: Int) {
        guard let target = session.expire(token: token) else { return }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.pid {
            succeeded(target)
        } else {
            NSSound.beep()
            Toast.show(PreviousAppMessage.activationFailed(target), symbol: "exclamationmark.triangle.fill")
        }
    }

    private func succeeded(_ target: RecentApp) {
        HUD.success(PreviousAppMessage.switched(to: target), symbol: ShortcutAction.Kind.previousApp.symbol)
    }
}
