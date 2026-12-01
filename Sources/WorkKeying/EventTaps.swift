import AppKit
import ApplicationServices
import WorkKeyingCore

// MARK: - 専用スレッドで動くイベントタップ（カーソル速度・ダブルタップ / 長押し で共用）

/// CGEventTap を専用スレッドの RunLoop に置く（メインスレッドが忙しくてもキー・マウスを待たせない）。
/// handler は専用スレッドで呼ばれ、false を返すとイベントを止める。無効化（時間切れ・利用者の入力）は自分で再開し、
/// handler にも `.tapDisabledByTimeout` などとして渡す（取りこぼした離脱の扱いを各機能が決める）。
final class EventTapThread: @unchecked Sendable {
    typealias Handler = @Sendable (CGEventType, CGEvent) -> Bool

    private let lock = NSLock()
    private let name: String
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?
    private var handler: Handler?

    init(name: String) { self.name = name }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return tap != nil
    }

    /// タップを作って専用スレッドで動かす。作れなければ（アクセシビリティが未許可など）false。
    func start(location: CGEventTapLocation, types: [CGEventType], handler: @escaping Handler) -> Bool {
        if isRunning { return true }
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(
            tap: location, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask,
            callback: { _, type, event, info in
                guard let info else { return Unmanaged.passUnretained(event) }
                let t = Unmanaged<EventTapThread>.fromOpaque(info).takeUnretainedValue()
                return t.dispatch(type, event) ? Unmanaged.passUnretained(event) : nil
            },
            userInfo: me
        ) else { return false }
        let ready = DispatchSemaphore(value: 0)
        lock.lock()
        tap = port
        self.handler = handler
        lock.unlock()
        let t = Thread { [self] in
            lock.lock()
            let rl = CFRunLoopGetCurrent()
            runLoop = rl
            let source = tap.map { CFMachPortCreateRunLoopSource(nil, $0, 0) }
            if let source { CFRunLoopAddSource(rl, source, .commonModes) }
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            lock.unlock()
            ready.signal()
            guard let source else { return }
            CFRunLoopRun()
            CFRunLoopRemoveSource(rl, source, .commonModes)
        }
        t.name = name
        t.qualityOfService = .userInteractive
        t.start()
        ready.wait()
        return true
    }

    /// タップを外してスレッドを終える。
    func stop() {
        lock.lock()
        let port = tap
        let rl = runLoop
        tap = nil
        runLoop = nil
        handler = nil
        lock.unlock()
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let rl { CFRunLoopStop(rl) }
    }

    private func dispatch(_ type: CGEventType, _ event: CGEvent) -> Bool {
        lock.lock()
        let h = handler
        let port = tap
        lock.unlock()
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput, let port {
            CGEvent.tapEnable(tap: port, enable: true)
        }
        return h?(type, event) ?? true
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
    /// タップが無効化され、離脱を取りこぼした可能性がある（押していた扱いのルール）
    var onLost: (([ShortcutBinding]) -> Void)?
    /// ルールか、キーを取り込むかどうかが変わった（待っている判定とタイマーを捨てる）
    var onInvalidate: (() -> Void)?

    private let thread = EventTapThread(name: "work-keying.gesture-keys")
    private let state = GestureTapState()

    var isRunning: Bool { thread.isRunning }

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
        return thread.start(location: .cghidEventTap, types: [.keyDown, .keyUp]) { type, event in
            state.handle(type: type, event: event)
        }
    }

    /// タップが受け取った入力を、受け取った順にすべて処理する。時間切れの判定の前にも必ず呼ぶ
    /// （受け取り済みの入力より先に、時間切れを確定させない。v0.4 第3回レビュー 中2）。
    func drain() {
        for e in state.drain() { onEvent?(e) }
        // ルールが無くなり、止めた押下の離脱もすべて受け取ったらタップを外す
        if !state.hasRules, state.isIdle { thread.stop() }
    }

    /// タップが入力を受信箱に入れた（タップのスレッドから）
    fileprivate nonisolated static func inputArrived() {
        DispatchQueue.main.async { MainActor.assumeIsolated { GestureKeyTap.shared.drain() } }
    }

    fileprivate nonisolated static func lost(_ b: [ShortcutBinding]) {
        DispatchQueue.main.async { MainActor.assumeIsolated { GestureKeyTap.shared.onLost?(b) } }
    }
}

/// キー入力を受け取るアプリを、その場で OS に問い合わせる（キーイベント自体に宛先が付いていないときだけ使う）。
enum FocusedApp {
    /// キーボードフォーカスのあるアプリのプロセス ID（アクセシビリティの問い合わせ。分からなければ nil）
    static func pid() -> Int32? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString, &value) == .success,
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
    private var inbox = GestureInbox<[ShortcutBinding], GestureKeyTap.Event>(rules: [])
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

    /// 受け取った入力を、受け取った順にすべて取り出す（今の世代でない押下は捨てられる）。
    func drain() -> [GestureKeyTap.Event] {
        lock.lock()
        defer { lock.unlock() }
        return inbox.drain()
    }

    func handle(type: CGEventType, event: CGEvent) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            lock.lock()
            let lost = capture.reset().map(\.binding)
            lock.unlock()
            if !lost.isEmpty { GestureKeyTap.lost(lost) }
            return true
        case .keyDown, .keyUp:
            // Work Keying が送ったキー（送り直した単押しを含む）は取り込まない
            if event.getIntegerValueField(.eventSourceUserData) == KeySender.syntheticMark { return true }
            // 押した・離した時刻は、タップが処理した時刻ではなくイベントの発生時刻（v0.4 第2回レビュー 中3）
            let time = EventTime.seconds(fromTimestamp: event.timestamp, now: ProcessInfo.processInfo.systemUptime,
                                         machNumer: Self.timebase.numer, machDenom: Self.timebase.denom)
            let code = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
            return type == .keyDown ? keyDown(code, event: event, time: time) : keyUp(code, time: time)
        default:
            return true
        }
    }

    /// 押下。通すなら true、止めるなら false。
    private func keyDown(_ code: UInt32, event: CGEvent, time: TimeInterval) -> Bool {
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let mods = KeyEventFlags.carbonModifiers(cgFlags: event.flags.rawValue)
        // 1. 今のルールで取り込む候補か（その時点の世代・通知で知っている前面のアプリと一緒に読む）
        lock.lock()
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
        // 3. 取り込みの記録と受信箱への追加は、同じロックの中で行う（メインスレッドが取り出すときに、片方だけにならない）
        lock.lock()
        let result = capture.keyDown(code, enabled: captured != nil) { captured }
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
    private func keyUp(_ code: UInt32, time: TimeInterval) -> Bool {
        lock.lock()
        let result = capture.keyUp(code)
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
