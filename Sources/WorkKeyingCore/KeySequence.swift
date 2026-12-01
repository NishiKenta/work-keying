import Foundation

// MARK: - 複数キーの送出・仮想キー・相手アプリへの学習送信（v0.5）

/// 送るキーの並び（最大 3 個）の規則。1 個目 → 2 個目 → 3 個目を、短い間隔を空けて順番に送る。
public enum KeySequence {
    /// 1 つのルールで送れるキーの数
    public static let maxKeys = 3
    /// キーとキーの間隔（秒）。相手のアプリが前のキーを処理し終える時間を空ける
    public static let stepInterval: TimeInterval = 0.12

    /// 表示用（例: "⌘K → ⌘S"）
    public static func display(_ keys: [KeyCombo]) -> String {
        keys.map(\.displayString).joined(separator: " → ")
    }

    /// 送るキーの並びの問題（数・予約キー・トリガーと同じキー）。
    public static func issues(_ keys: [KeyCombo], trigger: KeyCombo) -> [ShortcutIssue] {
        var out: [ShortcutIssue] = []
        if keys.isEmpty { out.append(.init(.error, "送るキーを 1 つ以上指定してください")) }
        if keys.count > maxKeys { out.append(.init(.error, "送れるキーは \(maxKeys) つまでです（今は \(keys.count) つ）")) }
        if let r = keys.lazy.compactMap(ShortcutValidator.sendRejection).first { out.append(.init(.error, r)) }
        if keys.contains(trigger) { out.append(.init(.error, "トリガーと同じキーは送れません（繰り返し発火するため）")) }
        return out
    }

    /// 並びにキーを足した結果（上限を超えるなら変えない）。
    public static func appending(_ key: KeyCombo, to keys: [KeyCombo]) -> [KeyCombo] {
        keys.count >= maxKeys ? keys : keys + [key]
    }

    /// i 番目のキーを d だけ動かした結果（範囲外なら変えない）。
    public static func moving(_ keys: [KeyCombo], at i: Int, by d: Int) -> [KeyCombo] {
        guard keys.indices.contains(i), keys.indices.contains(i + d) else { return keys }
        var k = keys
        k.swapAt(i, i + d)
        return k
    }

    /// i 番目のキーを消した結果（最後の 1 個は消さない）。
    public static func removing(_ keys: [KeyCombo], at i: Int) -> [KeyCombo] {
        guard keys.count > 1, keys.indices.contains(i) else { return keys }
        var k = keys
        k.remove(at: i)
        return k
    }
}

/// 物理キーボードに無いキー（F13〜F20）。音声入力アプリなどに「このキーで起動」と覚えさせ、Work Keying から送るのに使う。
/// 物理キーを押さずにピッカーから選べる。
public enum VirtualKeys {
    /// F13〜F20 の仮想キーコード（kVK_F13〜kVK_F20）
    public static let functionKeys: [UInt32] = [0x69, 0x6B, 0x71, 0x6A, 0x40, 0x4F, 0x50, 0x5A]

    public static func isVirtual(_ keyCode: UInt32) -> Bool { functionKeys.contains(keyCode) }

    /// ピッカーに出すキーのまとまり（仮想キーを先頭に）。
    public static let pickerGroups: [(title: String, keys: [UInt32])] = [
        ("仮想キー（キーボードに無いキー）", functionKeys),
        ("ファンクションキー", [0x7A, 0x78, 0x63, 0x76, 0x60, 0x61, 0x62, 0x64, 0x65, 0x6D, 0x67, 0x6F]),
        ("修飾キー単体", [KeyCode.fn, KeyCode.rightOption, KeyCode.leftOption, KeyCode.rightCommand, KeyCode.rightControl,
                     KeyCode.control, KeyCode.rightShift]),
        ("移動・編集", [0x31, 0x24, 0x30, 0x35, 0x33, 0x75, 0x7B, 0x7C, 0x7D, 0x7E, 0x73, 0x77, 0x74, 0x79]),
        ("英字", [0x00, 0x0B, 0x08, 0x02, 0x0E, 0x03, 0x05, 0x04, 0x22, 0x26, 0x28, 0x25, 0x2E, 0x2D, 0x1F, 0x23,
                0x0C, 0x0F, 0x01, 0x11, 0x20, 0x09, 0x0D, 0x07, 0x10, 0x06]),
        ("数字", [0x1D, 0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19]),
        ("英数 / かな", [KeyCode.jisEisu, KeyCode.jisKana]),
    ]

    /// まだどのルールも送っていない・トリガーにしていない仮想キー（無ければ F19）。音声入力の送出先の初期値に使う。
    public static func suggested(avoiding used: Set<KeyCombo>) -> KeyCombo {
        // 他アプリの既定と被りにくい後ろの方（F19 → F18 → …）から選ぶ
        for code in [0x50, 0x4F, 0x5A, 0x40, 0x6A, 0x71, 0x6B, 0x69] as [UInt32] where !used.contains(KeyCombo(keyCode: code)) {
            return KeyCombo(keyCode: code)
        }
        return KeyCombo(keyCode: 0x50)
    }

    /// 修飾キーの切り替え（ピッカーの ⌃ ⌥ ⇧ ⌘ ボタン）。修飾キー単体のキーには付けない。
    public static func toggling(_ modifier: UInt32, in combo: KeyCombo) -> KeyCombo {
        guard !combo.isModifierKeyOnly else { return combo }
        return KeyCombo(keyCode: combo.keyCode, modifiers: combo.modifiers ^ (modifier & KeyCombo.modifierMask))
    }
}

/// 「3 秒後に仮想キーを送信」のカウントダウン（相手のアプリのショートカット登録欄にキーを覚えさせる）。
/// 送るまでの間に、相手のアプリの登録欄をクリックしてもらう。途中で取り消せる。
public struct TeachCountdown: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        /// あと何秒（切り上げ）
        case counting(remaining: Int)
        /// 送る時刻になった（一度だけ返す）
        case fire
    }

    public static let defaultSeconds: TimeInterval = 3

    public private(set) var deadline: TimeInterval?
    public init() {}

    public var isRunning: Bool { deadline != nil }

    public mutating func start(now: TimeInterval, seconds: TimeInterval = TeachCountdown.defaultSeconds) {
        deadline = now + max(0.5, seconds)
    }

    public mutating func cancel() { deadline = nil }

    /// 今の状態。送る時刻を過ぎていたら fire を返し、止まる（二度は送らない）。
    public mutating func tick(now: TimeInterval) -> Phase {
        guard let deadline else { return .idle }
        let left = deadline - now
        if left <= 0 {
            self.deadline = nil
            return .fire
        }
        return .counting(remaining: Int(left.rounded(.up)))
    }
}

// MARK: - 複数キーの送出の実行の管理（v0.5 第1回レビュー 重大1）

/// 実行中の複数キーの送出（1 つだけ）。各ステップの前に、続けて送ってよいかを確かめる。
///
/// - 新しい送出を始めると、前の送出の残りは取り消す（2 つのルールのキーが交互に流れない）
/// - 一時停止・素通し・学習・キーの記録の間（blocked）、元のルールが変わった・消えた・実行できなくなった、
///   送り先（キー入力を受け取るアプリ）が変わったときは、残りを送らない
public struct KeySequenceGate: Sendable {
    public struct Run: Equatable, Sendable {
        public let id: UInt64
        public let bindingID: UUID
        /// 始めたときのキー入力の受け取り先（プロセス ID）
        public let destination: Int32?
    }

    public enum CancelReason: Equatable, Sendable {
        /// 新しい送出が始まった・すべて取り消した
        case superseded
        /// 一時停止・素通し・学習・キーの記録の間
        case blocked
        /// 元のルールが変わった・消えた・実行できなくなった
        case ruleChanged
        /// キー入力の受け取り先が変わった（別のアプリへ切り替えた・別の入力欄のアプリへ移った）
        case destinationChanged

        public var message: String {
            switch self {
            case .superseded: return "次の操作が始まったため、残りのキーは送りませんでした"
            case .blocked: return "一時停止・素通しなどのため、残りのキーは送りませんでした"
            case .ruleChanged: return "ルールが変わったため、残りのキーは送りませんでした"
            case .destinationChanged: return "送り先のアプリが変わったため、残りのキーは送りませんでした"
            }
        }
    }

    public enum Decision: Equatable, Sendable {
        case send
        case cancel(CancelReason)
    }

    private var lastID: UInt64 = 0
    public private(set) var current: Run?

    public init() {}

    /// 新しい送出を始める（前の送出の残りは取り消される）。
    public mutating func begin(bindingID: UUID, destination: Int32?) -> Run {
        lastID &+= 1
        let r = Run(id: lastID, bindingID: bindingID, destination: destination)
        current = r
        return r
    }

    /// すべて取り消す（ホットキーの登録を外す・一時停止・終了）。
    public mutating func cancelAll() { current = nil }

    /// キーを送る入口の種類（v0.5 第2回レビュー 中1）
    public enum SendEntry: Equatable, Sendable {
        /// 利用者が発動した新しい操作（単発の送出・ホールド・Control 2回・単押しの送り直し・学習送信・パネルの貼り付け）
        case newAction
        /// 実行中の複数キーの送出の、次のステップ
        case step
    }

    /// キーを送る直前に呼ぶ。新しい操作なら、実行中の複数キーの送出の残りを取り消す（単発のキーが別のルールの並びの
    /// 途中に混ざらない）。ステップの送出・押し続けているキーの離脱は取り消さない。
    public mutating func willSend(_ entry: SendEntry) {
        if entry == .newAction { cancelAll() }
    }

    /// 送り終えた・取り消した。
    public mutating func finish(_ run: Run) { if current == run { current = nil } }

    /// この送出がまだ最新か（新しい送出・取り消しが無い）。
    public func isCurrent(_ run: Run) -> Bool { current == run }

    /// 次のキーを送ってよいか。destination は今のキー入力の受け取り先。始めたときの受け取り先が分からない送出は続けない。
    public func check(_ run: Run, blocked: Bool, ruleCurrent: Bool, destination: Int32?) -> Decision {
        guard current == run else { return .cancel(.superseded) }
        if blocked { return .cancel(.blocked) }
        if !ruleCurrent { return .cancel(.ruleChanged) }
        guard let d = run.destination, d == destination else { return .cancel(.destinationChanged) }
        return .send
    }
}

// MARK: - 学習送信のセッション（v0.5 第1回レビュー 中1）

/// 「3 秒後に送信」を、始めた編集画面（owner）と送るキーに結び付ける。編集画面を閉じた・キーを変えた・一時停止した
/// ときは取り消し、取り消されていなければ時刻になったときに一度だけ送る。送る瞬間に前面が Work Keying 自身
/// （設定画面のまま）なら送らない（自分の設定画面へ送らない）。
public struct TeachSession: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case idle
        case counting(remaining: Int)
        /// 送る（このキーを一度だけ）
        case fire(KeyCombo)
        /// 時刻になったが前面が Work Keying のままなので送らなかった
        case skippedSelf(KeyCombo)
        /// 時刻になったが一時停止・素通し・キーの記録の間なので送らなかった（v0.5 第2回レビュー 中2）
        case skippedStopped(KeyCombo)
        /// 時刻になったが前面のアプリ（送り先）が分からないので送らなかった（中2）
        case skippedUnknownTarget(KeyCombo)
        /// 時刻になったが、前面が覚えさせる相手のアプリ（音声入力の相手）ではないので送らなかった（中2）
        case skippedOtherApp(KeyCombo)
    }

    /// 送る時点の状態（v0.5 第2回レビュー 中2）
    public struct Context: Equatable, Sendable {
        /// 今の前面のアプリ（分からなければ nil）
        public var frontPID: Int32?
        public var frontBundleID: String?
        public var ownPID: Int32
        /// 一時停止・素通し・キーの記録の間（学習送信そのもののためにショートカットを止めている状態とは別）
        public var stopped: Bool
        /// 覚えさせる相手のアプリ（音声入力のアプリが決まっているとき）。nil ならどのアプリでもよい
        public var expectedBundleID: String?

        public init(frontPID: Int32?, frontBundleID: String?, ownPID: Int32, stopped: Bool, expectedBundleID: String? = nil) {
            self.frontPID = frontPID
            self.frontBundleID = frontBundleID
            self.ownPID = ownPID
            self.stopped = stopped
            self.expectedBundleID = expectedBundleID
        }
    }

    public private(set) var owner: UUID?
    public private(set) var combo: KeyCombo?
    private var countdown = TeachCountdown()

    public init() {}

    public var isRunning: Bool { countdown.isRunning }

    /// 送る時刻になったか（送る直前の状態をそのときだけ読む）
    public func isDue(now: TimeInterval) -> Bool { countdown.deadline.map { now >= $0 } ?? false }

    public mutating func start(owner: UUID, combo: KeyCombo, now: TimeInterval, seconds: TimeInterval = TeachCountdown.defaultSeconds) {
        self.owner = owner
        self.combo = combo
        countdown.start(now: now, seconds: seconds)
    }

    /// 一時停止・素通し・キーの記録の間は始めない（v0.5 第2回レビュー 中2）。始めたら true。
    @discardableResult
    public mutating func start(owner: UUID, combo: KeyCombo, now: TimeInterval, stopped: Bool,
                               seconds: TimeInterval = TeachCountdown.defaultSeconds) -> Bool {
        guard !stopped else { return false }
        start(owner: owner, combo: combo, now: now, seconds: seconds)
        return true
    }

    /// 取り消す。owner を渡したときは、その編集画面が始めたものだけ。取り消したら true。
    @discardableResult
    public mutating func cancel(owner: UUID? = nil) -> Bool {
        guard isRunning, owner == nil || owner == self.owner else { return false }
        countdown.cancel()
        self.owner = nil
        combo = nil
        return true
    }

    /// その編集画面が、そのキーで待っているか（表示用）。
    public func isCounting(owner: UUID, combo: KeyCombo) -> Bool { isRunning && self.owner == owner && self.combo == combo }

    public mutating func tick(now: TimeInterval, frontIsSelf: Bool) -> Phase {
        switch countdown.tick(now: now) {
        case .idle: return .idle
        case .counting(let r): return .counting(remaining: r)
        case .fire:
            defer { owner = nil; combo = nil }
            guard let combo else { return .idle }
            return frontIsSelf ? .skippedSelf(combo) : .fire(combo)
        }
    }

    /// 送る時点の状態も確かめる版（v0.5 第2回レビュー 中2）。一時停止・素通し・キーの記録の間、前面のアプリが分からない、
    /// 前面が Work Keying 自身、覚えさせる相手のアプリと違う、のどれかなら送らない。送るときの宛先は context.frontPID。
    public mutating func tick(now: TimeInterval, context c: Context) -> Phase {
        switch countdown.tick(now: now) {
        case .idle: return .idle
        case .counting(let r): return .counting(remaining: r)
        case .fire:
            defer { owner = nil; combo = nil }
            guard let combo else { return .idle }
            if c.stopped { return .skippedStopped(combo) }
            guard let front = c.frontPID, front > 0 else { return .skippedUnknownTarget(combo) }
            if front == c.ownPID { return .skippedSelf(combo) }
            if let expected = c.expectedBundleID, !expected.isEmpty,
               expected.lowercased() != (c.frontBundleID ?? "").lowercased() {
                return .skippedOtherApp(combo)
            }
            return .fire(combo)
        }
    }
}
