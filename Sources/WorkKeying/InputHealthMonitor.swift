import AppKit
import Carbon
import IOKit
import WorkKeyingCore

// MARK: - キー入力を止めるほかのアプリの検知・イベントタップの復旧（v0.6.1）

/// OS からキー入力の状態を読む（読むだけで、OS の設定・ほかのアプリの状態は変えない）。
enum InputStateProbe {
    /// 安全な入力が有効か（Carbon の公開 API）
    static func secureInputEnabled() -> Bool { IsSecureEventInputEnabled() }

    /// このユーザーのセッションがコンソールにあり（ほかの利用者に切り替えていない）、画面がロックされていないか
    /// （CGSessionCopyCurrentDictionary。分からなければ false = 判定しない。v0.6.1 第1回レビュー 中4）。
    static func sessionObservable() -> Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        let onConsole = (d[kCGSessionOnConsoleKey as String] as? Bool) ?? false
        let locked = (d["CGSSessionScreenIsLocked"] as? Bool) ?? false
        return onConsole && !locked
    }

    /// 安全な入力を有効にしているプロセス（IORegistry のルートの IOConsoleUsers → kCGSSessionSecureInputPID。
    /// `ioreg -l` で見えるのと同じ値）。このユーザーの、コンソールにあるセッションのものだけを使う（コンソールに無い同じ
    /// ユーザーのセッションの値は使わない。v0.6.1 第1回レビュー 中4）。分からなければ nil。
    static func secureInputPID() -> Int32? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        guard let users = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [[String: Any]]
        else { return nil }
        let uid = Int(getuid())
        let session = users.first { ($0["kCGSSessionUserIDKey"] as? Int) == uid && ($0["kCGSSessionOnConsoleKey"] as? Bool) == true }
        guard let pid = session?["kCGSSessionSecureInputPID"] as? Int, pid > 0 else { return nil }
        return Int32(clamping: pid)
    }

    private typealias ConnectionFn = @convention(c) () -> Int32
    private typealias GetModeFn = @convention(c) (Int32, UnsafeMutablePointer<Int32>) -> Int32

    /// グローバルホットキーの動作モード（非公開の CGSGetGlobalHotKeyOperatingMode。読むだけ）。
    /// 関数が見つからない・読めない OS では nil（何も知らせない）。
    private static let getMode: (ConnectionFn, GetModeFn)? = {
        guard let h = dlopen(nil, RTLD_NOW),
              let c = dlsym(h, "CGSMainConnectionID"),
              let g = dlsym(h, "CGSGetGlobalHotKeyOperatingMode")
        else { return nil }
        return (unsafeBitCast(c, to: ConnectionFn.self), unsafeBitCast(g, to: GetModeFn.self))
    }()

    static func globalHotKeyMode() -> Int32? {
        guard let (connection, get) = getMode else { return nil }
        var mode: Int32 = 0
        return get(connection(), &mode) == 0 ? mode : nil
    }
}

/// キー入力の状態を 2 秒ごとに確かめる。
///
/// - 安全な入力の残留・グローバルホットキーの無効化を検知して、メニューバー・設定画面に出し、1回だけ通知する（判定は Core の
///   InputHealthTracker）
/// - 止まったイベントタップ（ダブルタップ・長押し・カーソル速度・⌘ 空打ち）を動かし直す（判定は Core の TapRecovery）
@MainActor
final class InputHealthMonitor: ObservableObject {
    static let shared = InputHealthMonitor()
    static let interval: TimeInterval = 2

    @Published private(set) var status: InputHealthStatus = .ok
    /// 原因のアプリの名前・Bundle ID（表示用。status を変えたときに読む）
    private(set) var culpritName: String?
    private(set) var culpritBundleID: String?
    /// 止まっていたのを動かし直せたイベントタップの回数（設定画面の表示用。失敗は数えない）
    @Published private(set) var tapRecoveries = 0
    /// 動かし直せなかった回数（次の確認でもう一度試す）
    @Published private(set) var tapRecoveryFailures = 0

    /// 状態が変わった（メニューバーのアイコン・項目を更新する）
    var onChange: (() -> Void)?

    private var tracker = InputHealthTracker()
    private var timer: Timer?
    private var observers: [NSObjectProtocol] = []

    func start() {
        guard timer == nil else { return }
        let t = Timer(timeInterval: Self.interval, repeats: true) { _ in MainActor.assumeIsolated { InputHealthMonitor.shared.check() } }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        timer = t
        // スリープからの復帰・ログイン画面からの切り替え・前面のアプリの切り替えでは、待たずに確かめる
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification, NSWorkspace.didActivateApplicationNotification] {
            observers.append(ws.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { InputHealthMonitor.shared.check() }
            })
        }
        check()
    }

    func check() {
        recoverTaps()
        let observable = InputStateProbe.sessionObservable()
        let secure = observable && InputStateProbe.secureInputEnabled()
        let sample = InputHealthSample(secureInput: secure,
                                       secureInputPID: secure ? InputStateProbe.secureInputPID() : nil,
                                       hotKeyMode: observable ? InputStateProbe.globalHotKeyMode() : nil,
                                       frontPID: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                                       observable: observable)
        let notice = tracker.update(sample, now: ProcessInfo.processInfo.systemUptime)
        let newStatus = tracker.status
        if newStatus != status {
            let app = newStatus.culpritPID.flatMap { NSRunningApplication(processIdentifier: $0) }
            culpritName = app?.localizedName
            culpritBundleID = app?.bundleIdentifier
            status = newStatus
            onChange?()
        }
        // ログイン画面（画面のロック）が安全な入力を持っている間は、画面の上に通知を出さない
        if let notice, culpritBundleID != "com.apple.loginwindow" {
            NSSound.beep()
            Toast.show(notice.message(appName: culpritName), symbol: "exclamationmark.triangle.fill")
        }
    }

    /// 止まっているイベントタップを動かし直す（動かし直せたものだけを数える）。
    private func recoverTaps() {
        let results = [GestureKeyTap.shared.recoverIfNeeded(), CursorSpeedTap.shared.recoverIfNeeded(), CommandKanaTap.shared.recoverIfNeeded()]
        let ok = results.filter(\.recovered).count
        let failed = results.filter { $0 == .failed }.count
        if ok > 0 { tapRecoveries += ok }
        if failed > 0 { tapRecoveryFailures += failed }
    }

    var menuTitle: String? { status.menuTitle(appName: culpritName) }
    var detail: String { status.detail(appName: culpritName, bundleID: culpritBundleID) }
}
