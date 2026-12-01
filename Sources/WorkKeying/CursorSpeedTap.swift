import AppKit
import ApplicationServices
import WorkKeyingCore

// MARK: - 押している間だけカーソルの速さを変える（v0.4）

/// 設定画面・AppDelegate から使う窓口（メインスレッド）。実際の処理は CursorSpeedEngine（専用スレッド）。
///
/// - macOS のトラッキング速度（システム設定）は一切書き換えない。倍率を掛けるのは、トリガーキーを押している間に
///   届いた移動のイベントだけ。キーを離す・停止する・終了する・落ちると、何もしない＝通常の速さに戻る
/// - 位置は Core の CursorMath（前回置いた位置 + 移動量 × 倍率、画面の端・ディスプレイの境目で止める）で決める
/// - 修飾キー（右⌥ など）はそのまま通す。それ以外のトリガーキー（テンキーなど）は、修飾キーなしで押した押下と、
///   その離脱だけを止める（⌥Space など修飾キー付きの入力は止めない。v0.4 レビュー 中4）
/// - 素通し・キーの記録の間は、キーを止めない（修飾キーのルールだけ効く）
/// - key-up の取りこぼしに備え、押している間は 50ms ごとに物理的な押下状態を確かめる
@MainActor
final class CursorSpeedTap: ObservableObject {
    static let shared = CursorSpeedTap()

    private let thread = EventTapThread(name: "work-keying.cursor-speed")
    private let engine = CursorSpeedEngine()
    private var screenObserver: NSObjectProtocol?
    @Published private(set) var isRunning = false
    /// 今効いている倍率（設定画面の表示用）
    @Published private(set) var activeMultiplier: Double?

    /// 止めたいが、止めた押下の離脱をまだ受け取っていない（受け取ったら止める）
    private var deferredStop = DeferredTapStop()

    init() {
        engine.onActiveChange = { m in
            DispatchQueue.main.async { MainActor.assumeIsolated { CursorSpeedTap.shared.setActive(m) } }
        }
        engine.onIdle = {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let t = CursorSpeedTap.shared
                    if t.deferredStop.keyReleased(hasCapturedKeys: t.engine.hasCaptured) { t.stop() }
                }
            }
        }
    }

    /// 設定に合わせて開始・停止する。開始できなかったら false（アクセシビリティが未許可など）。
    /// keyCapture が false の間（素通し・キーの記録）は、修飾キー以外のトリガーキーを止めない。
    /// 動いているタップを止める経路は、終了時（shutdown）を除いてここだけ（ルールが無くなった・一時停止。メニューバーの
    /// 「一時停止」もここを通る。v0.4 第3回レビュー 中3）。
    @discardableResult
    func apply(rules newRules: [CursorSpeedRule], paused: Bool, keyCapture: Bool = true) -> Bool {
        let rules = newRules.filter { $0.enabled && $0.multiplier != 1 }
        guard !rules.isEmpty, !paused else {
            // 止めた押下の離脱を待っている間はタップを残し、離脱だけが前面のアプリへ届くのを防ぐ（v0.4 第2回レビュー 中4）。
            // 新しい押下は取り込まない
            engine.update(rules: [], keyCapture: false)
            if deferredStop.request(hasCapturedKeys: engine.hasCaptured) { stop() }
            return true
        }
        deferredStop.cancel()
        engine.update(rules: rules, keyCapture: keyCapture)
        guard !isRunning else { return true }
        engine.update(displays: Self.activeDisplays())
        let engine = self.engine
        guard thread.start(location: .cgSessionEventTap,
                           types: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .flagsChanged, .keyDown, .keyUp],
                           handler: { type, event in engine.handle(type: type, event: event) })
        else { return false }
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                                                queue: .main) { [engine] _ in
            engine.update(displays: CursorSpeedTap.activeDisplays())
        }
        isRunning = true
        return true
    }

    /// 修飾キー以外のトリガーキーを止めるか（素通し・キーの記録の間は止めない）。
    func setKeyCapture(_ on: Bool) { engine.setKeyCapture(on) }

    /// アプリの終了時に、離脱を待たずに止める（プロセスが終わればタップも無くなる）。それ以外で止めるときは apply を使う。
    func shutdown() { stop() }

    /// 止める（押している扱いのキーも捨てる。以後は何もしない＝通常の速さ）。止めた押下の離脱を待つかどうかは apply が決める。
    private func stop() {
        deferredStop.cancel()
        thread.stop()
        engine.resetAll()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        setActive(nil)
        if isRunning { isRunning = false }
    }

    private func setActive(_ m: Double?) {
        if activeMultiplier != m { activeMultiplier = m }
    }

    /// つながっているディスプレイの範囲（グローバル座標＝左上原点。イベントの位置と同じ座標）
    nonisolated static func activeDisplays() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }
}

/// カーソル速度の状態と計算（専用スレッドで呼ばれる。設定の更新はメインから来るので、状態はロックで守る）。
/// ロックは状態の読み書きの間だけ持ち、物理キーの照会とカーソルのワープはロックの外で行う（v0.4 レビュー 中5）。
final class CursorSpeedEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var rules: [CursorSpeedRule] = []
    private var keyCapture = true
    private var displays: [CGRect] = []
    private var state = CursorSpeedState()
    /// 修飾キー以外のトリガーキーで、押下を止めたもの（その離脱だけを止める）
    private var captured = KeyCaptureState<UInt32>()
    private var lastActive: Double?
    /// この押下中に前回カーソルを置いた位置
    private var lastTarget: CGPoint?
    private var lastReconcile: TimeInterval = 0
    /// ワープに失敗したら、この押下の間はワープしない（イベントの位置だけ変える）
    private var warpFailed = false
    /// 効いている倍率が変わった（変わったときだけ呼ぶ。専用スレッドから）
    var onActiveChange: (@Sendable (Double?) -> Void)?
    /// 止めた押下の離脱をすべて受け取った（専用スレッドから）
    var onIdle: (@Sendable () -> Void)?

    var hasCaptured: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !captured.isEmpty
    }

    static let reconcileInterval: TimeInterval = 0.05

    func update(rules new: [CursorSpeedRule], keyCapture capture: Bool) {
        lock.lock()
        rules = new
        keyCapture = capture
        state.reset() // ルールが変わったら押している扱いを捨てる（止めた押下の離脱は captured で止め続ける）
        lastTarget = nil
        lock.unlock()
    }

    func setKeyCapture(_ on: Bool) {
        lock.lock()
        keyCapture = on
        lock.unlock()
    }

    func update(displays new: [CGRect]) {
        lock.lock()
        displays = new
        lock.unlock()
    }

    func resetAll() {
        lock.lock()
        state.reset()
        _ = captured.reset()
        lastTarget = nil
        let changed = lastActive != nil
        lastActive = nil
        lock.unlock()
        if changed { onActiveChange?(nil) }
    }

    /// 今効いている倍率を更新し、変わったら知らせる値を返す（ロックの中で呼ぶ）
    private func refreshActiveLocked() -> Double?? {
        let m = state.activeRule(in: rules)?.multiplier
        if m == nil { lastTarget = nil; warpFailed = false }
        guard m != lastActive else { return nil }
        lastActive = m
        lastTarget = nil
        return .some(m)
    }

    /// イベントを処理する（移動のイベントは位置をその場で書き換える）。止めるイベントなら false。専用スレッドで呼ばれる。
    func handle(type: CGEventType, event: CGEvent) -> Bool {
        var notify: Double?? = nil
        defer { if let n = notify { onActiveChange?(n) } }
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // 無効化中のイベントは失われている。押している扱いを捨てる（通常の速さに戻る）
            lock.lock()
            state.reset()
            _ = captured.reset()
            notify = refreshActiveLocked()
            lock.unlock()
            // 止めた押下の離脱を待って止めるところだったなら、もう待つものは無い（離脱は取りこぼした）
            if let onIdle { DispatchQueue.global().async { onIdle() } }
            return true
        case .flagsChanged:
            let code = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
            lock.lock()
            if rules.contains(where: { $0.keyCode == code }) {
                state.modifier(code, isDown: Self.isModifierDown(code, flags: event.flags))
                notify = refreshActiveLocked()
            }
            lock.unlock()
            return true
        case .keyDown, .keyUp:
            if event.getIntegerValueField(.eventSourceUserData) == KeySender.syntheticMark { return true }
            let code = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
            lock.lock()
            defer { lock.unlock() }
            if type == .keyDown {
                let mods = KeyEventFlags.carbonModifiers(cgFlags: event.flags.rawValue)
                // 修飾キーなしの最初の押下だけ取り込む（⌥Space など修飾キー付き・押しっぱなしの繰り返しは通す）
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                let capture = CursorKeyCapture.shouldCapture(keyCode: code, modifiers: mods, isRepeat: isRepeat, rules: rules, keyCapture: keyCapture)
                switch captured.keyDown(code, enabled: capture, match: { code }) {
                case .pass: return true
                case .swallow: return false
                case .captured:
                    state.keyDown(code)
                    notify = refreshActiveLocked()
                    return false
                }
            } else {
                switch captured.keyUp(code) {
                case .pass: return true
                case .released:
                    state.keyUp(code)
                    notify = refreshActiveLocked()
                    if captured.isEmpty, let onIdle { DispatchQueue.global().async { onIdle() } }
                    return false
                }
            }
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let now = ProcessInfo.processInfo.systemUptime
            lock.lock()
            guard !state.pressed.isEmpty else { lock.unlock(); return true }
            let pressed = state.pressed
            let needsCheck = now - lastReconcile >= Self.reconcileInterval
            lock.unlock()
            // key-up を取りこぼしていたら通常の速さに戻す（物理キーの照会はロックの外で、50ms ごと）
            var stillDown: Set<UInt32>?
            if needsCheck {
                stillDown = Set(pressed.filter { code in
                    code == KeyCode.fn ? CGEventSource.flagsState(.hidSystemState).contains(.maskSecondaryFn)
                                       : CGEventSource.keyState(.hidSystemState, key: CGKeyCode(code))
                })
            }
            lock.lock()
            if let stillDown {
                lastReconcile = now
                state.reconcile { stillDown.contains($0) }
                notify = refreshActiveLocked()
            }
            guard let rule = state.activeRule(in: rules) else { lock.unlock(); return true }
            let delta = CGVector(dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY))
            let location = event.location
            let target = CursorMath.target(previous: lastTarget, location: location, delta: delta, multiplier: rule.multiplier, displays: displays)
            // ワープに失敗した押下の間は調整しない（画面のカーソルとアプリが受け取る位置をずらさない）
            let adjust = !warpFailed && target != location
            lastTarget = adjust ? target : (warpFailed ? nil : location)
            lock.unlock()
            guard adjust else { return true }
            // 先に画面上のカーソルを動かし（OS の設定は変えない）、成功したときだけイベントの位置を同じにする。
            // 失敗したら元のイベントのまま返し、この押下の間は調整しない（v0.4 第2回レビュー 中5）
            guard CGWarpMouseCursorPosition(target) == .success else {
                lock.lock()
                warpFailed = true
                lastTarget = nil
                lock.unlock()
                return true
            }
            event.location = target
            event.setDoubleValueField(.mouseEventDeltaX, value: delta.dx * rule.multiplier)
            event.setDoubleValueField(.mouseEventDeltaY, value: delta.dy * rule.multiplier)
            return true
        default:
            return true
        }
    }

    /// flagsChanged のフラグから、その修飾キー（左右を区別）が押されているか。
    static func isModifierDown(_ code: UInt32, flags: CGEventFlags) -> Bool {
        if code == KeyCode.fn { return flags.contains(.maskSecondaryFn) }
        if code == 0x39 { return flags.contains(.maskAlphaShift) } // Caps Lock
        guard let f = KeySender.modifierFlag(for: code) else { return false }
        // デバイス依存の左右のビット（例: 右⌥ は 0x40）
        let deviceBit = f.rawValue & 0xFFFF
        return deviceBit != 0 ? flags.rawValue & deviceBit != 0 : flags.contains(f)
    }
}
