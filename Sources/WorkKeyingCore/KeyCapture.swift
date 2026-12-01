import Foundation

// MARK: - イベントタップでのキーの取り込み（v0.4 レビュー 重大1・中2・中4）

/// CGEventFlags の生の値から、Carbon 形式の修飾キー（⌘ ⇧ ⌥ ⌃）を取り出す（Fn・テンキー・Caps Lock は見ない）。
public enum KeyEventFlags {
    static let shift: UInt64 = 0x0002_0000
    static let control: UInt64 = 0x0004_0000
    static let option: UInt64 = 0x0008_0000
    static let command: UInt64 = 0x0010_0000

    public static func carbonModifiers(cgFlags f: UInt64) -> UInt32 {
        var m: UInt32 = 0
        if f & command != 0 { m |= KeyCombo.cmd }
        if f & shift != 0 { m |= KeyCombo.shift }
        if f & option != 0 { m |= KeyCombo.option }
        if f & control != 0 { m |= KeyCombo.control }
        return m
    }
}

/// どのキーの押下を止めた（取り込んだ）かを覚え、対応する離脱だけを止める。
///
/// - 押下: 取り込み対象（match が値を返す）なら止めて覚える。覚えているキーの繰り返し（押しっぱなし）も止める
/// - 離脱: 押下を止めたキーの離脱だけを止める（設定を変えた・一時停止した後でも、止めた押下の離脱は止める。
///   通した押下の離脱は通す）
/// - 取り込みを止めている間（素通し・キーの記録・一時停止）は、新しい押下を取り込まない
public struct KeyCaptureState<Value: Sendable>: Sendable {
    public enum Down: Sendable {
        /// そのまま通す
        case pass
        /// 止める（覚えているキーの繰り返し）
        case swallow
        /// 止めて、取り込んだことを知らせる
        case captured(Value)
    }

    public enum Up: Sendable {
        case pass
        /// 押下を止めたキーの離脱。止めて、対応する値を返す
        case released(Value)
        /// 取りこぼしとして取り込みを解いたキーの、遅れて届いた本来の離脱。押下をアプリへ通していないので、離脱も止める
        /// （v0.5 第2回レビュー 中4: 対になる押下なしの離脱だけが前面のアプリへ届かないように）
        case staleRelease
    }

    private var held: [UInt32: Value] = [:]
    /// 取り込みを解いた（取りこぼしとみなした・タップが無効化された）キーのうち、本来の離脱をまだ受け取っていないもの。
    /// 新しく押したキー（取り込み中のキーとは別の状態）と混ぜない
    private var awaitingRelease: Set<UInt32> = []

    public init() {}

    /// 押下を止めているキーが無いか（離脱待ちの古い押下は含めない。タップを止めてよいかの判断に使う）
    public var isEmpty: Bool { held.isEmpty }

    /// 遅れて届く本来の離脱を待っているキー
    public var staleCodes: Set<UInt32> { awaitingRelease }

    public mutating func keyDown(_ code: UInt32, enabled: Bool, match: () -> Value?) -> Down {
        if held[code] != nil { return .swallow }
        // 離脱を待っていたキーの新しい押下: 古い押下の離脱は取りこぼしたものとみなし、新しい押下として扱う
        awaitingRelease.remove(code)
        guard enabled, let v = match() else { return .pass }
        held[code] = v
        return .captured(v)
    }

    public mutating func keyUp(_ code: UInt32) -> Up {
        if let v = held.removeValue(forKey: code) { return .released(v) }
        if awaitingRelease.remove(code) != nil { return .staleRelease }
        return .pass
    }

    /// 押下を止めているキー
    public var codes: [UInt32] { Array(held.keys) }

    /// 物理的にはもう離されている（離脱を取りこぼした）キーの取り込みを解く。解いた値を返す（v0.5 第1回レビュー 中5）。
    /// 同じキーの次の押下は新しい押下として扱う（止め続けない）。後から本来の離脱が遅れて届いたら、それは止める
    /// （押下をアプリへ通していないため。v0.5 第2回レビュー 中4）。
    @discardableResult
    public mutating func forget(where released: (UInt32) -> Bool) -> [Value] {
        let gone = held.keys.filter(released)
        awaitingRelease.formUnion(gone)
        return gone.compactMap { held.removeValue(forKey: $0) }
    }

    /// すべて離した扱いにする（タップが無効化されて離脱を取りこぼしたとき）。覚えていた値を返す。
    /// forget と違い、後から届く離脱は止めない（無効化の間の押下はタップを通らずにアプリへ届いているかもしれず、その離脱を
    /// 止めるとアプリ側でキーが押されたままになる。v0.4 R の判断のまま）。離脱待ちの記録も捨てる。
    public mutating func reset() -> [Value] {
        let v = Array(held.values)
        held.removeAll()
        awaitingRelease.removeAll()
        return v
    }
}

public extension ShortcutBinding {
    /// イベントタップで扱う押し方か（ダブルタップ・長押し）。単押しは Carbon のホットキーで扱う。
    var usesEventTap: Bool { trigger != .single }
}

/// ダブルタップ・長押しのルールの中から、押したキー（修飾キーまで完全一致）と前面のアプリに合うものを選ぶ。
public enum GestureRuleMatcher {
    public static func match(keyCode: UInt32, modifiers: UInt32, frontmostBundleID: String?, rules: [ShortcutBinding]) -> ShortcutBinding? {
        let combo = KeyCombo(keyCode: keyCode, modifiers: modifiers)
        return rules.first { $0.combo == combo && $0.usesEventTap && $0.isActive(frontmostBundleID: frontmostBundleID) }
    }
}

// MARK: - 入力の時刻と、ルールが今も有効か（v0.4 第2回レビュー 中2・中3）

/// キーイベントの発生時刻（CGEventTimestamp）を、ProcessInfo.systemUptime と同じ秒に直す。
/// CGEventTimestamp はナノ秒とされるが、環境によって mach_absolute_time の単位で届くことがあるため、両方で換算して
/// 今の時刻に近い（未来でなく、5 秒以内の）方を使う。どちらも合わない（0 など）ときは now（処理した時刻）を使う。
public enum EventTime {
    public static let maxAge: TimeInterval = 5

    public static func seconds(fromTimestamp ts: UInt64, now: TimeInterval, machNumer: UInt32, machDenom: UInt32) -> TimeInterval {
        guard ts > 0 else { return now }
        let asNanos = Double(ts) / 1e9
        let asMach = machDenom == 0 ? -1 : Double(ts) * Double(machNumer) / Double(machDenom) / 1e9
        func plausible(_ t: Double) -> Bool { t <= now + 0.05 && now - t <= maxAge }
        let candidates = [asNanos, asMach].filter(plausible)
        return candidates.min { abs(now - $0) < abs(now - $1) } ?? now
    }
}

/// 時間切れの処理を、期限からこの分だけ遅らせる（期限より前に起きた入力を、OS がイベントタップへ届けるのを待つ）。
/// タップが受け取った入力は、時間切れの判定の前に必ず状態機械へ反映する（GestureInbox。順序をこの猶予に頼らない）。
/// 入力の判定はイベントの発生時刻で行う。
public enum GestureTiming {
    public static let expiryGrace: TimeInterval = 0.04
}

// MARK: - 押下の宛先の確定（v0.4 第3回レビュー 重大1）

/// 押したキーの宛先のプロセスを、押下の時点で確定する。確定できない押下は取り込まない（キーはそのまま届き、送り直しもしない）。
///
/// - 宛先は、キーイベント自体に OS が付けた宛先のプロセス（`eventTarget`）。付いていないときだけ、その場で OS に問い合わせる
///   （`queried`）。どちらも押下の時点の値で、メインスレッドが前面のアプリの切り替えの通知で更新する記録には頼らない
/// - その宛先が、通知で知っている前面のアプリ（`notifiedFront`。アプリ別の有効範囲もこのアプリで判定する）か、
///   Work Keying 自身（パネルに入力しているとき）と一致するときだけ確定する。前面を切り替えた直後で通知がまだ届いていない・
///   前面のアプリ以外（Spotlight など）に入力している、といった食い違う押下は取り込まない
public enum PressOrigin {
    public static func confirmed(eventTarget: Int32, queried: () -> Int32?, notifiedFront: Int32, ownPID: Int32) -> Int32? {
        let target = eventTarget > 0 ? eventTarget : (queried() ?? 0)
        guard target > 0, target == notifiedFront || target == ownPID else { return nil }
        return target
    }
}

// MARK: - 世代つきの受信箱（v0.4 第3回レビュー 中1・中2）

/// イベントタップが受け取った入力（押した・離した）を、受け取った順にメインスレッドへ渡す受信箱。
/// タップのスレッドとメインスレッドから使うので、呼び出し側が1つのロックで守る。
///
/// - 順序（中2）: メインスレッドは、時間切れの判定の前に必ず `drain()` で受け取り済みの入力をすべて取り出し、状態機械に
///   反映する。タップが受け取った入力より先に、時間切れが確定することはない
/// - 世代（中1）: ルールか、キーを取り込むかどうか（一時停止・素通し・キーの記録）が変わるたびに世代を進める。押下には
///   取り込んだときの世代を付け、取り出すときに今の世代と違う押下は捨てる（無効にして戻した・一時停止してすぐ再開した、
///   のように値が元に戻っても、切り替える前の押下では発動も送り直しもしない）。離脱は必ず返す（押し続けているキーを離すため）
public struct GestureInbox<Rules: Equatable & Sendable, Input: Sendable>: Sendable {
    private struct Entry: Sendable {
        let generation: Int
        let isPress: Bool
        let input: Input
    }

    public private(set) var generation = 0
    public private(set) var rules: Rules
    public private(set) var enabled = false
    private var pending: [Entry] = []

    public init(rules: Rules) { self.rules = rules }

    public var isEmpty: Bool { pending.isEmpty }

    /// ルール・取り込むかどうかを更新する。どちらかが変わったら世代を進めて true を返す
    /// （呼び出し側は、待っている判定とタイマーを捨てる）。
    public mutating func update(rules: Rules, enabled: Bool) -> Bool {
        guard rules != self.rules || enabled != self.enabled else { return false }
        self.rules = rules
        self.enabled = enabled
        generation += 1
        return true
    }

    /// タップが受け取った入力を溜める。generation は、その押下を取り込むと決めたときの世代。
    public mutating func append(_ input: Input, isPress: Bool, generation: Int) {
        pending.append(Entry(generation: generation, isPress: isPress, input: input))
    }

    /// 溜まっている入力を、受け取った順にすべて取り出す。今の世代でない押下は捨てる。
    public mutating func drain() -> [Input] {
        let current = generation
        let out = pending.filter { !$0.isPress || $0.generation == current }.map(\.input)
        pending.removeAll()
        return out
    }
}

// MARK: - タップを止めるのは、止めた押下の離脱を受け取ってから（v0.4 第3回レビュー 中3）

/// 押下を止めるタップを止めたいとき（ルールが無くなった・一時停止）、止めた押下の離脱をまだ受け取っていなければ、
/// 受け取るまで待つ（先にタップを外すと、押下を止めたキーの離脱だけがアプリへ届く）。
public struct DeferredTapStop: Sendable {
    public private(set) var isPending = false

    public init() {}

    /// 止めたい。今すぐ止めてよければ true。止めた押下の離脱を待つ必要があれば false（`keyReleased` で止める）。
    public mutating func request(hasCapturedKeys: Bool) -> Bool {
        isPending = hasCapturedKeys
        return !hasCapturedKeys
    }

    /// 止めた押下の離脱を受け取った。待っていて、もう残っていなければ true（タップを止める）。
    public mutating func keyReleased(hasCapturedKeys: Bool) -> Bool {
        guard isPending, !hasCapturedKeys else { return false }
        isPending = false
        return true
    }

    /// 止めるのをやめた（ルールが戻った・再開した）・止め終わった。
    public mutating func cancel() { isPending = false }
}

public extension ShortcutBinding {
    /// このルールが今の設定でも同じ内容のまま有効か（無効化・削除・変更された古いルールの押下・タイマーで発動しないように）。
    func isStillCurrent(in settings: AppSettings, snippetIDs: Set<UUID>? = nil) -> Bool {
        settings.bindings.contains(self) && ShortcutValidator.isRunnable(self, in: settings, snippetIDs: snippetIDs)
    }
}
