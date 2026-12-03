import AppKit
import ApplicationServices
import WorkKeyingCore

// MARK: - 押している間だけカーソルの速さを変える（v0.4）

/// 設定画面・AppDelegate から使う窓口（メインスレッド）。実際の処理は CursorSpeedEngine（専用スレッド）。
///
/// - macOS のトラッキング速度（システム設定）は一切書き換えない。倍率を掛けるのは、トリガーキーを押している間に
///   届いた移動のイベントだけ。キーを離す・停止する・終了する・落ちると、何もしない＝通常の速さに戻る
/// - 位置は Core の CursorBoostTracker（本物のカーソル位置で測った手の動き × 倍率を小数の仮想の位置に積み上げ、丸めた整数の
///   位置に置く。画面の端・ディスプレイの境目で止める）で決める（v0.5.1）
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
            // 離脱を取りこぼして物理的には離されているキーは、待たずに解く（v0.5 第1回レビュー 中5）
            if deferredStop.request(hasCapturedKeys: !engine.releaseStaleCaptures()) { stop() }
            return true
        }
        deferredStop.cancel()
        engine.update(rules: rules, keyCapture: keyCapture)
        guard !isRunning else { return true }
        engine.update(displays: Self.activeDisplays())
        let engine = self.engine
        guard thread.start(location: .cgSessionEventTap,
                           types: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .flagsChanged, .keyDown, .keyUp],
                           handler: { type, event, session in engine.handle(type: type, event: event, session: session) })
        else { return false }
        // 作り直しに失敗した後に apply で動かし直したときも、画面の変化の監視を二重に入れない
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                                                    queue: .main) { [engine] _ in
                engine.update(displays: CursorSpeedTap.activeDisplays())
            }
        }
        isRunning = true
        return true
    }

    /// 止まっていたら動かし直す（v0.6.1。押している扱いのキーは捨てる＝通常の速さに戻る）。
    /// 作り直しに失敗したら isRunning を false にする（表示を実態に合わせる。次の確認・設定の反映でもう一度作る。
    /// v0.6.1 第1回レビュー 中2）
    @discardableResult
    func recoverIfNeeded() -> TapRecoveryResult {
        let result = thread.recoverIfNeeded()
        if result != .none {
            let running = thread.isRunning
            if isRunning != running { isRunning = running }
            if !running { setActive(nil) }
        }
        return result
    }

    /// 設定画面のテスト表示（押している扱いのキー・倍率を掛けたイベントの数・最後に見たキー）。動いていなければ nil
    var diagnostics: CursorSpeedEngine.Snapshot? { isRunning ? engine.snapshot() : nil }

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
    /// この押下中のカーソルの位置の追跡（v0.5）
    private var tracker = CursorBoostTracker()
    /// 倍率を掛けた移動のイベントの数（設定画面のテスト表示用）
    private var boostedEvents = 0
    /// 最後に見たキー（修飾キーの flagsChanged・キーの押下。設定画面のテスト表示用）
    private var lastSeenKey: UInt32?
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
        tracker.rebase()
        lock.unlock()
    }

    func setKeyCapture(_ on: Bool) {
        lock.lock()
        keyCapture = on
        lock.unlock()
    }

    /// ディスプレイが変わったら、追跡を捨てて測り直す（v0.5 第1回レビュー 中3）
    func update(displays new: [CGRect]) {
        lock.lock()
        displays = new
        tracker.reset()
        lock.unlock()
    }

    /// 押下を止めたキーのうち、物理的にもう離されているもの（離脱を取りこぼした）の取り込みを解く。止めているキーが
    /// 残っていなければ true（停止を待っている apply が、すぐ止められる。v0.5 第1回レビュー 中5）。
    func releaseStaleCaptures() -> Bool {
        lock.lock()
        let codes = captured.codes
        lock.unlock()
        let down = Set(codes.filter(Self.isPhysicallyDown))
        lock.lock()
        defer { lock.unlock() }
        captured.forget { !down.contains($0) }
        state.reconcile { down.contains($0) || !codes.contains($0) }
        return captured.isEmpty
    }

    func resetAll() {
        lock.lock()
        state.reset()
        _ = captured.reset()
        tracker.reset()
        let changed = lastActive != nil
        lastActive = nil
        lock.unlock()
        if changed { onActiveChange?(nil) }
    }

    /// 今効いている倍率を更新し、変わったら知らせる値を返す（ロックの中で呼ぶ）
    private func refreshActiveLocked() -> Double?? {
        let m = state.activeRule(in: rules)?.multiplier
        if m == nil { warpFailed = false }
        guard m != lastActive else { return nil }
        lastActive = m
        tracker.rebase() // 押し始め・離した・倍率が変わった（最後のカーソルの位置を次の基準に）
        return .some(m)
    }

    /// イベントを処理する（移動のイベントは位置をその場で書き換える）。止めるイベントなら false。専用スレッドで呼ばれる。
    ///
    /// session は呼び出し元のタップの世代。世代の確認から、状態の変更・止めるかの判定・カーソルの移動・イベントの書き換えまでを
    /// すべて session.whileCurrent の中で行う（その間はタップを外せないので、確認した直後に外されて古いタップの呼び出しが
    /// カーソルを動かすことが無い）。古いタップ（外した・作り直した後の世代）からの呼び出しなら、状態に一切触れずに通す
    /// （v0.6.1 第5回・第6回レビュー 中1）。ロックは fence → このエンジンの lock の順に取る（lock を持ったまま世代を確かめない）
    func handle(type: CGEventType, event: CGEvent, session: TapSessionToken = .always) -> Bool {
        session.whileCurrent { handleCurrent(type: type, event: event) } ?? true
    }

    /// 今のタップの呼び出しとして処理する（handle の whileCurrent の中で呼ぶ）
    private func handleCurrent(type: CGEventType, event: CGEvent) -> Bool {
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
            // Work Keying が送った修飾キー（音声入力のホールドの右⌥ など）は、トリガーの押下・離脱として扱わない
            // （v0.5 第1回レビュー 中4。通常のキーと同じく合成の印で除く）
            if event.getIntegerValueField(.eventSourceUserData) == KeySender.syntheticMark { return true }
            let code = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
            // 押下が HID の状態にも出ているか（出ていなければ、リマップツールなどがセッションの段階で送った修飾キー。
            // 取りこぼしの確認を HID ではなくセッションのフラグで行う。v0.5 第2回レビュー 中3）。照会はロックの外で
            let hidBacked = Self.isPhysicallyDown(code)
            lock.lock()
            // 左右のビットがあればそれで、無ければ（左右不明）このキーの変化として押した / 離したを切り替える
            let down = ModifierKeyState.afterFlagsChanged(code, flags: event.flags.rawValue, wasDown: state.pressed.contains(code))
            if down { lastSeenKey = code }
            if rules.contains(where: { $0.keyCode == code }) {
                state.modifier(code, isDown: down, hidBacked: hidBacked)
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
                lastSeenKey = code
                let mods = KeyEventFlags.carbonModifiers(cgFlags: event.flags.rawValue)
                // 修飾キーなしの最初の押下だけ取り込む（⌥Space など修飾キー付き・押しっぱなしの繰り返しは通す）
                let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                let capture = CursorKeyCapture.shouldCapture(keyCode: code, modifiers: mods, isRepeat: isRepeat, rules: rules, keyCapture: keyCapture)
                switch captured.keyDown(code, fromCurrentTap: true, enabled: capture, match: { code }) {
                case .pass: return true
                case .swallow: return false
                case .captured:
                    state.keyDown(code)
                    notify = refreshActiveLocked()
                    return false
                }
            } else {
                switch captured.keyUp(code, fromCurrentTap: true) {
                case .pass: return true
                // 取りこぼしとして取り込みを解いた押下の、遅れて届いた本来の離脱（押下を通していないので止める。第2回レビュー 中4）
                case .staleRelease: return false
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
            // 押していない間は位置を観測するだけ（押し始めの基準。v0.5 第1回レビュー 中3）
            guard !state.pressed.isEmpty || !captured.isEmpty else {
                tracker.observe(event.location)
                lock.unlock()
                return true
            }
            let sessionCodes = state.sessionOnly
            let checkCodes = Set(state.pressed + captured.codes).subtracting(sessionCodes)
            let needsCheck = now - lastReconcile >= Self.reconcileInterval
            lock.unlock()
            // key-up を取りこぼしていたら通常の速さに戻し、キーの取り込みも解く（物理キーの照会はロックの外で、50ms ごと）。
            // セッションの段階だけで押された修飾キーは、HID ではなくセッションのフラグで確かめる（第2回レビュー 中3）
            let stillDown: Set<UInt32>? = needsCheck ? Set(checkCodes.filter(Self.isPhysicallyDown)) : nil
            let sessionDown: Set<UInt32>? = needsCheck ? Set(sessionCodes.filter(Self.isSessionDown)) : nil
            lock.lock()
            if let stillDown, let sessionDown {
                lastReconcile = now
                state.reconcile(hidDown: { stillDown.contains($0) }, sessionDown: { sessionDown.contains($0) })
                let freed = captured.forget { !stillDown.contains($0) }
                if !freed.isEmpty, captured.isEmpty, let onIdle { DispatchQueue.global().async { onIdle() } }
                notify = refreshActiveLocked()
            }
            guard let rule = state.activeRule(in: rules) else {
                tracker.observe(event.location)
                lock.unlock()
                return true
            }
            let delta = CGVector(dx: event.getDoubleValueField(.mouseEventDeltaX), dy: event.getDoubleValueField(.mouseEventDeltaY))
            // 手の動きは、イベントの位置ではなく今の本物のカーソル位置で測る（v0.5.1。イベントの位置・移動量には自分のワープが
            // 混ざり、v0.5 では 2.0x が暴走・0.6x が止まった。v0.5.1 の実機の調査）。照会は共有メモリの読み出しで速い
            // （読めなければ、このイベントは調整せず測り直す。イベントの位置で代用するとワープが混ざる）
            guard let cursor = Self.currentCursor() else {
                tracker.reset()
                lock.unlock()
                return true
            }
            // ワープに失敗した押下の間は調整しない（画面のカーソルとアプリが受け取る位置をずらさない）
            let step = warpFailed ? nil : tracker.next(cursor: cursor, delta: delta, multiplier: rule.multiplier, displays: displays)
            guard let step else {
                lock.unlock()
                return true
            }
            // カーソルを動かすところまでロックを持ったまま行う（状態と画面のカーソルをずらさない。ワープ・位置の照会はどちらも
            // 短い）。タップを外すのとは、handle の whileCurrent で交差しない（v0.6.1 第6回レビュー 中1）
            if let place = step.warp {
                // 先に画面上のカーソルを動かし（OS の設定は変えない）、成功したときだけイベントの位置を同じにする。
                // 失敗したら元のイベントのまま返し、この押下の間は調整しない（v0.4 第2回レビュー 中5）
                guard CGWarpMouseCursorPosition(place) == .success else {
                    warpFailed = true
                    tracker.reset()
                    lock.unlock()
                    return true
                }
                // ワープの直後はハードウェアの移動が約 0.25 秒抑制される（v0.4 で実機の加速が効かなかった原因の1つ）。
                // マウスとカーソルの結び付けを明示して抑制を解く（結び付けを外すことはしない。既定の状態のまま）
                CGAssociateMouseAndMouseCursorPosition(1)
                // 置いた後の本物の位置を読み直して、次の手の動きの基準にする（ワープの切り捨て・置いた直後の動きを含めて測る）
                tracker.placed(actual: Self.currentCursor())
            }
            boostedEvents &+= 1
            lock.unlock()
            event.location = step.location
            // アプリに渡す移動量は、前回アプリに渡した整数の位置からの差（整数のフィールド。小数を書くと ×0.6 で毎回 0 に
            // 切り捨てられ、移動量を使うアプリのドラッグが止まった。v0.5.1 第1回レビュー 中）
            event.setIntegerValueField(.mouseEventDeltaX, value: Int64(step.applied.dx))
            event.setIntegerValueField(.mouseEventDeltaY, value: Int64(step.applied.dy))
            return true
        default:
            return true
        }
    }

    /// flagsChanged のフラグから、その修飾キー（左右を区別）が押されているか。
    /// 左右のビットが付かないキーボード・リマップツールでも認識する（v0.5。Core の ModifierKeyState）。
    static func isModifierDown(_ code: UInt32, flags: CGEventFlags) -> Bool {
        ModifierKeyState.isDown(code, flags: flags.rawValue)
    }

    /// 今そのキーが物理的に押されているか（key-up の取りこぼしの確認）。HID の状態だけを見る（Work Keying が送った合成の
    /// 修飾キーを含むセッションの状態は見ない。v0.5 第1回レビュー 中4）。修飾キーは左右別の物理状態（keyState）を優先し、
    /// フラグは左右のビットで押下を示すとき・左右の区別が付かないとき（リマップツール）だけ使う（Core の ModifierKeyState）。
    static func isPhysicallyDown(_ code: UInt32) -> Bool {
        let source = CGEventSourceStateID.hidSystemState
        if KeyCode.modifierKeys.contains(code) {
            let key = code == KeyCode.fn ? false : CGEventSource.keyState(source, key: CGKeyCode(code))
            return ModifierKeyState.stillDown(code, keyStates: [key], flags: [CGEventSource.flagsState(source).rawValue])
        }
        return CGEventSource.keyState(source, key: CGKeyCode(code))
    }

    /// 今の本物のカーソル位置（グローバル座標＝左上原点。イベントの位置と同じ座標）。ワープの直後に呼んでも置いた後の位置を返す
    /// （macOS 27 実機で確認。WindowServer の共有メモリの読み出しで 1μs 未満）。
    static func currentCursor() -> CGPoint? {
        guard let p = CGEvent(source: nil)?.location, p.x.isFinite, p.y.isFinite else { return nil }
        return p
    }

    /// セッションの段階のフラグで、その修飾キーが押されているか（リマップツールが送った修飾キーの確認。第2回レビュー 中3）。
    static func isSessionDown(_ code: UInt32) -> Bool {
        ModifierKeyState.isDown(code, flags: CGEventSource.flagsState(.combinedSessionState).rawValue)
    }

    /// 設定画面のテスト表示用の状態
    struct Snapshot: Equatable {
        var pressed: [UInt32]
        var boostedEvents: Int
        var lastSeenKey: UInt32?
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(pressed: state.pressed, boostedEvents: boostedEvents, lastSeenKey: lastSeenKey)
    }
}
