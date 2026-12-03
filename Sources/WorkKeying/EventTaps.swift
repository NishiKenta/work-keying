import AppKit
import ApplicationServices
import WorkKeyingCore

// MARK: - 専用スレッドで動くイベントタップ（カーソル速度・ダブルタップ / 長押し で共用）

/// CGEventTap を専用スレッドの RunLoop に置く（メインスレッドが忙しくてもキー・マウスを待たせない）。
/// handler は専用スレッドで呼ばれ、false を返すとイベントを止める。無効化（時間切れ・利用者の入力）は自分で再開し、
/// handler にも `.tapDisabledByTimeout` などとして渡す（取りこぼした離脱の扱いを各機能が決める）。
///
/// タップは作るたびに世代（Session）を持つ（v0.6.1 第1回レビュー 中1）。作り直した後に古いタップの呼び出しが届いても、
/// 今の世代でなければ何もしない（新しいタップを再開したり、新しい入力として handler に渡したりしない）。
final class EventTapThread: @unchecked Sendable {
    /// 3つ目の引数は、呼び出し元のタップの世代（Core の TapSessionToken）。handler は状態を変える前に、状態を守るロックの中で
    /// `isCurrent()` を確かめるか、処理全体を `whileCurrent` の中で行う（その間はタップを外せない。v0.6.1 第4回〜第6回レビュー 中1）。
    /// 復旧の後始末など、タップの呼び出しでないときは `.always`
    typealias Handler = @Sendable (CGEventType, CGEvent, _ session: TapSessionToken) -> Bool

    /// タップ1つ分（コールバックの userInfo。タップのスレッドが終わるまで、そのスレッドが保持する）
    private final class Session: @unchecked Sendable {
        let owner: EventTapThread
        let id: Int
        let port: CFMachPort
        init(owner: EventTapThread, id: Int, port: CFMachPort) {
            self.owner = owner
            self.id = id
            self.port = port
        }
    }

    private let lock = NSLock()
    /// 復旧（定期の確認・停止の通知）と、動かし始め・止めるを1つずつ行う（v0.6.1 第3回レビュー 中1）。
    /// 取る順は gate → lock（lock を持ったまま gate を取らない）
    private let gate = TapRecoveryGate()
    private let name: String
    private var tap: CFMachPort?
    /// タップの世代。タップを外す（retire）のと、handler の whileCurrent の中の処理を交差させない（v0.6.1 第6回レビュー 中1）。
    /// 取る順は lock → fence・fence → 各機能の状態のロック（fence を持ったまま lock を取らない）
    private let fence = TapSessionFence()
    private var runLoop: CFRunLoop?
    private var handler: Handler?
    /// 持ち主が動かしている（start が成功し、stop していない）。作り直しに失敗してタップが無い間も true のまま、
    /// 定期的な確認で作り直しを続ける（v0.6.1 第1回レビュー 中2）
    private var wanted = false
    /// 作り直すときのために、最後に動かしたタップの場所・種類（v0.6.1）
    private var config: (location: CGEventTapLocation, types: [CGEventType])?

    init(name: String) { self.name = name }

    /// タップがあるか（作り直しに失敗している間は false）
    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return tap != nil
    }

    /// タップを作って専用スレッドで動かす。作れなければ（アクセシビリティが未許可など）false。
    func start(location: CGEventTapLocation, types: [CGEventType], handler: @escaping Handler) -> Bool {
        gate.exclusive {
            if isRunning { return true }
            guard launch(location: location, types: types, handler: handler) else { return false }
            lock.lock()
            wanted = true
            lock.unlock()
            return true
        }
    }

    private func launch(location: CGEventTapLocation, types: [CGEventType], handler: @escaping Handler) -> Bool {
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        // userInfo は、作ってから決まるタップ（port）を持つ Session にしたいので、箱を先に作って後から入れる
        let box = SessionBox()
        let info = Unmanaged.passUnretained(box).toOpaque()
        guard let port = CGEvent.tapCreate(
            tap: location, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
            callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                let box = Unmanaged<SessionBox>.fromOpaque(info).takeUnretainedValue()
                guard let session = box.session else { return Unmanaged.passUnretained(event) }
                return session.owner.dispatch(session, type, event) ? Unmanaged.passUnretained(event) : nil
            },
            userInfo: info
        ) else { return false }
        let ready = DispatchSemaphore(value: 0)
        let id = fence.begin()
        lock.lock()
        let session = Session(owner: self, id: id, port: port)
        box.session = session
        tap = port
        self.handler = handler
        config = (location, types)
        lock.unlock()
        // スレッドが box を保持する（RunLoop を抜けるまで、このタップのコールバックが box を使う）
        // port（CFMachPort）は Sendable でないので、Session 経由で渡す
        let t = Thread { [self, box, session] in
            lock.lock()
            let rl = CFRunLoopGetCurrent()
            let current = fence.isCurrent(session.id)
            if current { runLoop = rl }
            let source = current ? CFMachPortCreateRunLoopSource(nil, session.port, 0) : nil
            if let source { CFRunLoopAddSource(rl, source, .commonModes) }
            if current { CGEvent.tapEnable(tap: session.port, enable: true) }
            lock.unlock()
            ready.signal()
            guard let source else { return }
            CFRunLoopRun()
            CFRunLoopRemoveSource(rl, source, .commonModes)
            withExtendedLifetime(box) {}
        }
        t.name = name
        t.qualityOfService = .userInteractive
        t.start()
        ready.wait()
        return true
    }

    /// コールバックの userInfo（Session はタップを作った後に入れる）
    private final class SessionBox: @unchecked Sendable {
        var session: Session?
    }

    /// タップを外してスレッドを終える（持ち主が止める。定期的な確認でも作り直さない）。
    func stop() {
        gate.exclusive {
            lock.lock()
            wanted = false
            handler = nil
            config = nil
            lock.unlock()
            teardown()
        }
    }

    /// 今のタップを外す（作り直しの前にも使う。handler・config・wanted は変えない）。
    private func teardown() {
        // 外したタップの、まだ届いていない呼び出しを古い世代にする。古いタップの呼び出しが whileCurrent の中で処理している
        // 間（カーソルを動かしている途中など）は、終わるまで待ってから古くする（v0.6.1 第6回レビュー 中1）
        fence.retire()
        lock.lock()
        let port = tap
        let rl = runLoop
        tap = nil
        runLoop = nil
        lock.unlock()
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let rl { CFRunLoopStop(rl) }
    }

    /// 止まっていないかを確かめ、止まっていれば動かし直す（v0.6.1。定期的な確認から呼ぶ）。
    ///
    /// OS がタップを止めたときは通知（.tapDisabledByTimeout など）を受けてすぐ再開しているが、安全な入力（パスワード欄など）の
    /// 間は再開が効かず、その後に通知が来ないまま止まり続けることがある。タップそのものが無効になっていた・前回の作り直しに
    /// 失敗して無いときは作り直す。
    ///
    /// 止まっていた間の入力は取りこぼしているので、動かし直す**前に** handler へ .tapDisabledByUserInput として渡し、
    /// 押している扱いのキー・受け取り済みの入力を捨てる（動かし直した後に届いた新しい押下を捨てない。v0.6.1 第1回レビュー 中1）。
    /// 再開・作り直しに失敗したら .failed（次の確認でもう一度試す。v0.6.1 第1回レビュー 中2）。
    ///
    /// 判定 → 入力の状態を捨てる → 動かし直す、は停止の通知の処理（dispatch）と同じゲートの中で行い、ゲートを取ってから状態を
    /// 読み直す。専用スレッドが停止の通知で先に動かし直していれば何もしない（二重に入力の状態を捨てて、動かし直した後に届いた
    /// 入力を捨てない。v0.6.1 第3回レビュー 中1）。
    @discardableResult
    func recoverIfNeeded() -> TapRecoveryResult {
        gate.recover(
            probe: {
                lock.lock()
                defer { lock.unlock() }
                return (wanted: wanted, hasTap: tap != nil, isValid: tap.map { CFMachPortIsValid($0) } ?? false,
                        isEnabled: tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false)
            },
            reset: {
                // 先に入力の状態を捨てる（このときタップは止まっているか無いので、新しい入力とは混ざらない）
                lock.lock()
                let h = handler
                lock.unlock()
                if let h, let e = CGEvent(source: nil) { _ = h(.tapDisabledByUserInput, e, .always) }
            },
            reenable: {
                lock.lock()
                let port = tap
                lock.unlock()
                guard let port else { return false }
                CGEvent.tapEnable(tap: port, enable: true)
                return CGEvent.tapIsEnabled(tap: port)
            },
            // 作り直すときは、入力の状態を捨てる前に今のタップを外す（世代を古くする）。外す前に古いタップが記録した入力は
            // 捨てる側に入り、外した後の古いタップの呼び出しは記録の時点の世代の確認で捨てられる（v0.6.1 第4回レビュー 中1）
            retire: { teardown() },
            recreate: {
                lock.lock()
                let cfg = config
                let h = handler
                lock.unlock()
                guard let cfg, let h else { return false }
                return launch(location: cfg.location, types: cfg.types, handler: h)
            })
    }

    private func dispatch(_ session: Session, _ type: CGEventType, _ event: CGEvent) -> Bool {
        // 止められた通知: 入力の状態を捨ててから再開する（再開後の入力を捨てる対象に含めない）。定期の確認と同じゲートの中で、
        // 今のタップの通知か・まだ止まっているかを確かめ、定期の確認が先に動かし直していれば何もしない（v0.6.1 第3回レビュー 中1）
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            gate.disabledNotice(
                isCurrent: { fence.isCurrent(session.id) },
                isEnabled: { CGEvent.tapIsEnabled(tap: session.port) },
                reset: {
                    lock.lock()
                    let h = handler
                    lock.unlock()
                    _ = h?(type, event, .always)
                },
                reenable: { CGEvent.tapEnable(tap: session.port, enable: true) })
            return true
        }
        lock.lock()
        let h = handler
        lock.unlock()
        // 外したタップ（作り直す前の世代）の呼び出しは、何もせずに通す
        guard fence.isCurrent(session.id) else { return true }
        // handler が状態を変える瞬間にも、この呼び出しのタップがまだ現行かを確かめられるようにする
        return h?(type, event, TapSessionToken(fence: fence, id: session.id)) ?? true
    }
}

// MARK: - ダブルタップ・長押しのキー（v0.4 レビュー 重大1・中1・中2、第3回レビュー 重大1・中1・中2）

/// ダブルタップ・長押しのルールは Carbon のホットキーに登録しない。HID の段階のイベントタップで押下を止めて
/// （ほかのアプリのホットキー・前面のアプリより前）、発動しなかった単押しだけを1回送り直す。
///
/// - 送り直したキーは Work Keying の印（KeySender.syntheticMark）付きなので、このタップは素通しする（自分で取り込み直さない。
///   一時的に登録を外して時間で戻す方式はやめた）
/// - 押下を止めるのは、その押下の宛先のプロセスを押下の時点で確定できたときだけ（PressOrigin。確定できない押下はそのまま届く）
/// - 押下を止めたキーの離脱だけを止める（KeyCaptureState）
/// - 受け取った入力は、世代つきの受信箱（GestureInbox）に受け取った順に溜め、メインスレッドが順に取り出す
/// - アクセシビリティが無くタップを作れないときは、ルールを動かさず、キーも止めない（そのまま前面のアプリへ届く）
@MainActor
final class GestureKeyTap {
    static let shared = GestureKeyTap()

    struct Event: Sendable {
        let binding: ShortcutBinding
        let pressed: Bool
        let time: TimeInterval
        /// 押下の宛先のプロセス（押下の時点で確定したもの）
        let origin: Int32
    }

    /// 押した・離した（メインスレッドで、タップが受け取った順に呼ぶ）
    var onEvent: ((Event) -> Void)?
    /// タップが止まり、入力を取りこぼした可能性がある（押していた扱いのルール。空でも呼ぶ。待っているダブルタップの
    /// 1回目・長押しの判定も捨てる。v0.6.1 第1回レビュー 中1）。onEvent と同じく drain の中で、受け取った順に呼ぶ
    /// （動かし直した後の入力・時間切れの判定より必ず先。v0.6.1 第2回レビュー 中1）
    var onLost: (([ShortcutBinding]) -> Void)?
    /// ルールか、キーを取り込むかどうかが変わった（待っている判定とタイマーを捨てる）
    var onInvalidate: (() -> Void)?

    private let thread = EventTapThread(name: "work-keying.gesture-keys")
    private let state = GestureTapState()

    var isRunning: Bool { thread.isRunning }

    /// 止まっていたら動かし直す（v0.6.1。取りこぼした入力は onLost で知らせる）。後始末は受信箱の列に入っているので、
    /// ここですぐ取り出して処理する（動かし直した後の入力より先。v0.6.1 第2回レビュー 中1）
    @discardableResult
    func recoverIfNeeded() -> TapRecoveryResult {
        let result = thread.recoverIfNeeded()
        if result != .none { drain() }
        return result
    }

    /// ルールと前面のアプリを更新する。ルールがあればタップを入れる（作れなければ false）。enabled が false の間は新しい押下を取り込まない。
    /// ルールか enabled が変わったら世代が進み、変わる前に取り込んだ押下は捨てられる（onInvalidate で待っている判定も捨てる）。
    @discardableResult
    func apply(rules: [ShortcutBinding], enabled: Bool, front: (bundleID: String?, pid: Int32)) -> Bool {
        if state.update(rules: rules, enabled: enabled, front: front) { onInvalidate?() }
        if rules.isEmpty {
            // 止めた押下の離脱を待っている間はタップを残す（離脱だけ前面のアプリへ届くのを防ぐ）
            if state.isIdle { thread.stop() }
            return true
        }
        if thread.isRunning { return true }
        let state = self.state
        return thread.start(location: .cghidEventTap, types: [.keyDown, .keyUp]) { type, event, session in
            state.handle(type: type, event: event, session: session)
        }
    }

    /// タップが受け取った入力と取りこぼしを、受け取った順にすべて処理する。時間切れの判定の前にも必ず呼ぶ
    /// （受け取り済みの入力より先に、時間切れを確定させない。v0.4 第3回レビュー 中2）。取りこぼしの後始末もここでだけ行う
    /// （別のキューで知らせると、時間切れのタイマーが先に drain して、動かし直した後の入力を後始末が捨てることがある。
    /// v0.6.1 第2回レビュー 中1）。
    func drain() {
        for item in state.drain() {
            switch item {
            case .input(let e): onEvent?(e)
            case .lost(let bindings): onLost?(bindings)
            }
        }
        // ルールが無くなり、止めた押下の離脱もすべて受け取ったらタップを外す
        if !state.hasRules, state.isIdle { thread.stop() }
    }

    /// タップが入力を受信箱に入れた（タップのスレッドから）
    fileprivate nonisolated static func inputArrived() {
        DispatchQueue.main.async { MainActor.assumeIsolated { GestureKeyTap.shared.drain() } }
    }

}

/// キー入力を受け取るアプリを、その場で OS に問い合わせる（キーイベント自体に宛先が付いていないときだけ使う）。
enum FocusedApp {
    /// キーボードフォーカスのあるアプリのプロセス ID（アクセシビリティの問い合わせ。分からなければ nil）
    /// 問い合わせの待ち時間の上限（v0.6.1）。ダブルタップ・長押しのタップの中からも呼ぶので、応答の遅いアプリ（リモート
    /// デスクトップの画面を出している Chrome など）で既定の 6 秒待つと、タップが時間切れで止まり、キー入力全体が遅れる。
    /// 上限を過ぎたら分からないものとして扱う（押下を取り込まず、キーはそのまま届く）。システム全体の要素に設定した上限は、
    /// Work Keying のアクセシビリティの問い合わせ全体の既定になる（ほかの問い合わせは要素ごとに、これより短い上限を設定している）。
    static let timeout: Float = 0.25

    /// 上限を設定できなかったときは問い合わせない（既定の 6 秒待つおそれがあるため、分からないものとして扱う。
    /// v0.6.1 第1回レビュー 軽微8）。上限は1回の問い合わせの待ち時間の目安で、タップの呼び出し全体の時間を保証するものではない。
    static func pid() -> Int32? {
        var value: CFTypeRef?
        let systemWide = AXUIElementCreateSystemWide()
        guard AXUIElementSetMessagingTimeout(systemWide, timeout) == .success else { return nil }
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedApplicationAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return nil }
        var pid: pid_t = 0
        // 型は上で確かめた（CoreFoundation の型への変換）
        guard AXUIElementGetPid(value as! AXUIElement, &pid) == .success, pid > 0 else { return nil }
        return pid
    }
}

/// ダブルタップ・長押しのタップの状態（専用スレッドで読む。更新はメインから。ロックで守る）
final class GestureTapState: @unchecked Sendable {
    /// 押下を止めたキーの記録（どのルールで・どのプロセス宛ての押下を・どの世代で止めたか）
    private struct Captured: Sendable {
        let binding: ShortcutBinding
        let origin: Int32
        let generation: Int
    }

    private let lock = NSLock()
    /// 通知で知っている前面のアプリ（アプリ別の有効範囲の判定と、押下の宛先との照合に使う。押下の宛先そのものには使わない）
    private var front: (bundleID: String?, pid: Int32) = (nil, 0)
    private var capture = KeyCaptureState<Captured>()
    private var inbox = GestureInbox<[ShortcutBinding], GestureKeyTap.Event, [ShortcutBinding]>(rules: [])
    private let ownPID = ProcessInfo.processInfo.processIdentifier

    var isIdle: Bool {
        lock.lock()
        defer { lock.unlock() }
        return capture.isEmpty
    }

    var hasRules: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !inbox.rules.isEmpty
    }

    /// mach_absolute_time の単位（イベントの時刻の換算に使う）
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    /// ルール・取り込むかどうか・前面のアプリを更新する。ルールか取り込むかどうかが変わったら（世代が進んだら）true。
    func update(rules: [ShortcutBinding], enabled: Bool, front: (bundleID: String?, pid: Int32)) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        self.front = front
        return inbox.update(rules: rules.filter(\.usesEventTap), enabled: enabled)
    }

    /// 受け取った入力と取りこぼしを、受け取った順にすべて取り出す（今の世代でない押下は捨てられる）。
    func drain() -> [GestureInbox<[ShortcutBinding], GestureKeyTap.Event, [ShortcutBinding]>.Item] {
        lock.lock()
        defer { lock.unlock() }
        return inbox.drainItems()
    }

    /// session は、この呼び出しのタップの世代。状態を変える・止めるかを決める前に、状態を守るロックの中で isCurrent() を確かめ、
    /// 古いタップからの呼び出しなら状態に一切触れずに通す（v0.6.1 第4回・第5回レビュー 中1。取る順は state の lock →
    /// タップの lock。逆の順に取る所は無い）
    func handle(type: CGEventType, event: CGEvent, session: TapSessionToken = .always) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // 止まっていた間の入力は取りこぼしている。押下を止めたキーの記録と、まだ取り出していない入力（古い世代の押下）を
            // 捨てる。押していたキーが無くても知らせる（離した後のダブルタップの1回目を待っている判定も捨てる。v0.6.1 第1回レビュー 中1）
            // 後始末は受信箱の列に入れ、メインスレッドの drain で入力と同じ順に処理する（v0.6.1 第2回レビュー 中1）
            lock.lock()
            let lost = capture.reset().map(\.binding)
            inbox.invalidate(lost: lost)
            lock.unlock()
            GestureKeyTap.inputArrived()
            return true
        case .keyDown, .keyUp:
            // Work Keying が送ったキー（送り直した単押しを含む）は取り込まない
            if event.getIntegerValueField(.eventSourceUserData) == KeySender.syntheticMark { return true }
            // 押した・離した時刻は、タップが処理した時刻ではなくイベントの発生時刻（v0.4 第2回レビュー 中3）
            let time = EventTime.seconds(fromTimestamp: event.timestamp, now: ProcessInfo.processInfo.systemUptime,
                                         machNumer: Self.timebase.numer, machDenom: Self.timebase.denom)
            let code = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
            return type == .keyDown ? keyDown(code, event: event, time: time, session: session)
                : keyUp(code, time: time, session: session)
        default:
            return true
        }
    }

    /// 押下。通すなら true、止めるなら false。
    private func keyDown(_ code: UInt32, event: CGEvent, time: TimeInterval, session: TapSessionToken) -> Bool {
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let mods = KeyEventFlags.carbonModifiers(cgFlags: event.flags.rawValue)
        // 1. 今のルールで取り込む候補か（その時点の世代・通知で知っている前面のアプリと一緒に読む）
        lock.lock()
        // 古いタップからの呼び出しは、問い合わせもせずそのまま通す（v0.6.1 第5回レビュー 中1）
        guard session.isCurrent() else {
            lock.unlock()
            return true
        }
        let generation = inbox.generation
        let notified = front
        let rule = inbox.enabled && !isRepeat
            ? GestureRuleMatcher.match(keyCode: code, modifiers: mods, frontmostBundleID: notified.bundleID, rules: inbox.rules) : nil
        lock.unlock()
        // 2. 候補なら、この押下の宛先のプロセスを確定する（確定できなければ取り込まない。v0.4 第3回レビュー 重大1）。
        //    宛先はイベント自体に付いているもの。付いていないときだけ OS に問い合わせる（ロックの外）
        let target = Int32(truncatingIfNeeded: event.getIntegerValueField(.eventTargetUnixProcessID))
        let captured = rule.flatMap { rule in
            PressOrigin.confirmed(eventTarget: target, queried: FocusedApp.pid, notifiedFront: notified.pid, ownPID: ownPID)
                .map { Captured(binding: rule, origin: $0, generation: generation) }
        }
        // 3. 取り込みの記録と受信箱への追加は、同じロックの中で行う（メインスレッドが取り出すときに、片方だけにならない）。
        //    2 の問い合わせを待つ間に世代が進んでいたら（タップが止まって後始末した・ルールが変わった）取り込まず、キーは
        //    そのまま届ける（後始末の後に、古い押下を取り込み直さない。v0.6.1 第2回レビュー 中1）。
        //    この呼び出しのタップが作り直しで外されていたら、状態に一切触れずに通す（入口で確かめた後に外されることがある。
        //    取り込み中のキーの繰り返しとして止めることもしない。第4回・第5回レビュー 中1）
        lock.lock()
        let result = capture.keyDown(code, fromCurrentTap: session.isCurrent(), enabled: captured != nil && inbox.isCurrent(generation)) { captured }
        if case .captured(let c) = result {
            inbox.append(.init(binding: c.binding, pressed: true, time: time, origin: c.origin), isPress: true, generation: c.generation)
        }
        lock.unlock()
        switch result {
        case .pass: return true
        case .swallow: return false
        case .captured:
            GestureKeyTap.inputArrived()
            return false
        }
    }

    /// 離脱。押下を止めたキーの離脱だけを止める。
    private func keyUp(_ code: UInt32, time: TimeInterval, session: TapSessionToken) -> Bool {
        lock.lock()
        // 古いタップからの離脱は、今のタップが止めている押下の記録を解かずに通す（v0.6.1 第5回レビュー 中1）
        let result = capture.keyUp(code, fromCurrentTap: session.isCurrent())
        if case .released(let c) = result {
            inbox.append(.init(binding: c.binding, pressed: false, time: time, origin: c.origin), isPress: false, generation: c.generation)
        }
        lock.unlock()
        switch result {
        case .pass: return true
        case .staleRelease: return false // 取り込みを解いた押下の、遅れて届いた離脱（押下を通していないので止める）
        case .released:
            GestureKeyTap.inputArrived()
            return false
        }
    }
}
