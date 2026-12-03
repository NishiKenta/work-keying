import Foundation

// MARK: - 前のアプリに戻る（v0.6.1）

/// 前面になったアプリ1つ（プロセス単位。同じアプリを開き直したら別のプロセスとして扱う）。
public struct RecentApp: Equatable, Sendable {
    public var pid: Int32
    public var bundleID: String?
    public var name: String?

    public init(pid: Int32, bundleID: String? = nil, name: String? = nil) {
        self.pid = pid
        self.bundleID = bundleID
        self.name = name
    }

    public var displayName: String {
        if let n = name?.trimmingCharacters(in: .whitespaces), !n.isEmpty { return n }
        if let b = bundleID, !b.isEmpty { return b }
        return "前のアプリ"
    }
}

/// 前面になったアプリの履歴（新しい順。純粋なロジック）。
///
/// - 前面になった通知（NSWorkspace.didActivateApplicationNotification）を受け取るたびに、そのアプリを先頭へ移す
/// - Work Keying 自身は入れない（設定画面・パネルを開いても「前のアプリ」にならない）
/// - 終了したアプリは消す（通知を取りこぼしても、戻る先を選ぶときに生きているかを確かめて飛ばす）
/// - 戻る先は「今の前面のアプリ」を除いた先頭。⌘Tab を1回押して離すのと同じく、押すたびに2つのアプリを行き来する
public struct RecentAppHistory: Sendable {
    /// 覚えておく件数（戻る先は先頭の数件しか使わない。終了したアプリを飛ばす分の余裕）
    public static let capacity = 16

    public private(set) var entries: [RecentApp] = []
    public let ownPID: Int32

    public init(ownPID: Int32) { self.ownPID = ownPID }

    /// アプリが前面になった。Work Keying 自身・PID の無いものは入れない。
    public mutating func activated(_ app: RecentApp) {
        guard app.pid > 0, app.pid != ownPID else { return }
        entries.removeAll { $0.pid == app.pid }
        entries.insert(app, at: 0)
        if entries.count > Self.capacity { entries.removeLast(entries.count - Self.capacity) }
    }

    /// アプリが終了した。
    public mutating func terminated(pid: Int32) {
        entries.removeAll { $0.pid == pid }
    }

    /// 戻る先の候補（新しい順）。今の前面のアプリと Work Keying 自身を除く。
    /// 前面が Work Keying（設定画面など）のときは、最後に使っていたほかのアプリが先頭になる。
    public func candidates(frontPID: Int32?) -> [RecentApp] {
        entries.filter { $0.pid != frontPID && $0.pid != ownPID }
    }

    /// 戻る先（候補のうち、まだ動いている最初のもの）。動いていない候補は履歴から消す。無ければ nil。
    /// excluding は、この操作で既に試して前面にできなかったもの（動いているので履歴には残し、次の候補へ進む）。
    public mutating func target(frontPID: Int32?, excluding tried: Set<Int32> = [], isAlive: (Int32) -> Bool) -> RecentApp? {
        for c in candidates(frontPID: frontPID) where !tried.contains(c.pid) {
            if isAlive(c.pid) { return c }
            terminated(pid: c.pid)
        }
        return nil
    }
}

/// 「前のアプリに戻る」の結果の知らせ方（純粋なロジック）。
public enum PreviousAppMessage {
    public static func switched(to app: RecentApp) -> String { "\(app.displayName) に切り替え" }
    public static let noTarget = "戻る先のアプリがありません（ほかのアプリを一度使うと、そのアプリへ戻れます）"
    public static func activationFailed(_ app: RecentApp) -> String { "\(app.displayName) を前面にできませんでした" }
}

/// 前面化を頼んでから、前面になった通知が届くまでの「切り替え中」（純粋なロジック。v0.6.1 第1回レビュー 中3）。
///
/// - 前面化は非同期（フルスクリーン・別の操作スペースへの移動はアニメーションの後）。頼んだだけでは成功とせず、
///   そのアプリが前面になった通知（または期限の時点で前面にいること）で成功とする
/// - 切り替え中にもう一度押したら、まだ前面が古いアプリのままでも、切り替え先を今の前面とみなす（押すたびに行き来する。
///   古い前面のアプリを基準にして同じアプリへ切り替え直さない）
/// - ほかのアプリが前面になった（利用者が別のアプリを選んだ）ら、切り替えは終わったものとする
/// - 切り替え中に押して切り替え先を変えた（A→B の通知の前に A へ戻した）ときは、前の切り替え先（B）が前面になった通知が
///   遅れて届いても、今の切り替え（A）を終わりにしない（v0.6.1 第2回レビュー 中2）
/// - 置き換えた前の頼みは、アプリごとに「まだ通知が届いていない数」として数える。通知が届くたびに、そのアプリの数が残って
///   いれば1つ減らして読み飛ばす。B→A→B→A と何回戻しても、前の頼みの通知（2回目の A など）を今の頼み（4回目の A）の
///   成功と取り違えない（v0.6.1 第3回レビュー 中2）。通知が来ないまま数が残っても、期限の時点で前面にいれば成功にする
/// - 通知は順不同で届きうる（B→A→B→A に B→A→A→B）。前の頼みの通知が1件でも残っている間は、切り替え先の通知が来ても
///   確定せず、期限の時点の実際の前面で成否を決める（v0.6.1 第4回レビュー 中2）
public struct PreviousAppSwitchSession: Sendable {
    /// 前面になった通知を待つ時間（この間は切り替え先を今の前面とみなす。過ぎたら成功かどうかを確かめる）
    public static let window: TimeInterval = 2.0

    public struct Pending: Equatable, Sendable {
        public let target: RecentApp
        public let startedAt: TimeInterval
        public let token: Int
    }

    public private(set) var pending: Pending?
    private var nextToken = 0
    /// 切り替え中に押して置き換えた前の頼みの、アプリごとの数（前面になった通知がまだ届いていない）。届くたびに1つ減らして読み飛ばす
    public private(set) var superseded: [Int32: Int] = [:]

    public init() {}

    /// 戻る先を決めるときの「今の前面」。切り替え中（期限内）なら切り替え先、そうでなければ OS が報告する前面のアプリ。
    public func effectiveFront(reported: Int32?, now: TimeInterval) -> Int32? {
        if let p = pending, now >= p.startedAt, now - p.startedAt <= Self.window { return p.target.pid }
        return reported
    }

    /// 前面化を頼んだ。期限の確認に使う番号を返す。
    public mutating func begin(target: RecentApp, now: TimeInterval) -> Int {
        // 切り替え中なら、置き換える頼みの通知は遅れて届きうるので数えておく（今と同じ切り替え先を続けて頼んだときは、
        // 1つの通知で両方を満たすので数えない）
        if let p = pending, p.target.pid != target.pid { superseded[p.target.pid, default: 0] += 1 }
        nextToken += 1
        pending = Pending(target: target, startedAt: now, token: nextToken)
        return nextToken
    }

    /// アプリが前面になった通知。前の頼みの遅れて届いた通知なら（そのアプリの数が残っていれば）1つ減らして読み飛ばし、
    /// 今の切り替えは続ける。切り替え先の通知で、前の頼みの通知がどのアプリについても残っていなければ成功として返す。
    /// 残っていれば確定せず、期限の確認に任せる（通知が順不同で届くと、どれが今の頼みの通知か分からないため）。
    /// それ以外（利用者がほかのアプリを選んだ）なら切り替えは終わり、何も返さない。
    public mutating func activated(pid: Int32) -> RecentApp? {
        guard let p = pending else {
            superseded.removeAll()
            return nil
        }
        if let n = superseded[pid], n > 0 {
            superseded[pid] = n > 1 ? n - 1 : nil
            return nil
        }
        if p.target.pid == pid {
            guard superseded.isEmpty else { return nil }
            finish()
            return p.target
        }
        finish()
        return nil
    }

    /// 期限。まだ通知が来ていない同じ切り替えなら終わりにして、切り替え先を返す（呼び出し側が、今の前面で成否を決める）。
    public mutating func expire(token: Int) -> RecentApp? {
        guard let p = pending, p.token == token else { return nil }
        finish()
        return p.target
    }

    /// 前面化を頼めなかった・別の操作で取り消した。
    public mutating func cancel() { finish() }

    private mutating func finish() {
        pending = nil
        superseded.removeAll()
    }
}
