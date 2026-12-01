import Foundation

// MARK: - トリガーの押し方（v0.4: 単押し / ダブルタップ / 長押し）

/// ルールを発動する押し方。ダブルタップ・長押しにすると、同じキーの単押しを使う他アプリ（Claude Desktop・Raycast など）と
/// 構造的に共存できる（発動しなかった単押しは、前面のアプリへそのまま送り直す）。
public enum TriggerStyle: String, Codable, CaseIterable, Sendable {
    /// 押した瞬間に発動（v0.3 までと同じ）
    case single
    /// 2回続けて押したら発動（1回だけなら前面のアプリへ送り直す）
    case doubleTap
    /// 押し続けたら発動（すぐ離したら前面のアプリへ送り直す）
    case longPress

    public var label: String {
        switch self {
        case .single: return "単押し"
        case .doubleTap: return "ダブルタップ（2回連打）"
        case .longPress: return "長押し（\(TriggerTiming.longPressLabel)）"
        }
    }

    /// 一覧のキーキャップの横に出す短い印（単押しは出さない）
    public var badge: String? {
        switch self {
        case .single: return nil
        case .doubleTap: return "×2"
        case .longPress: return "長押し"
        }
    }

    public var symbol: String {
        switch self {
        case .single: return "hand.tap"
        case .doubleTap: return "hand.tap.fill"
        case .longPress: return "hand.point.down.fill"
        }
    }
}

/// ダブルタップ・長押しの判定時間。
public enum TriggerTiming {
    /// 1回目と2回目の押下の間隔の上限（秒）
    public static let doubleTapInterval: TimeInterval = 0.30
    /// 長押しと判定する時間（秒）
    public static let longPressDuration: TimeInterval = 0.35
    public static var longPressLabel: String { String(format: "%.2f 秒", longPressDuration) }
}

/// 押す・離す・時間切れから、発動・離す・送り直すを決める状態機械（ルールごと）。時刻は呼び出し側が渡す（テストしやすく）。
///
/// - 単押し: 押したら `fire`、離したら `release`
/// - ダブルタップ: 1回目は待つ。`doubleTapInterval` 以内に2回目を押したら `fire`（離したら `release`）。
///   間に合わなければ時間切れで `passThrough`（1回目の押下を前面のアプリへ送り直す）
/// - 長押し: 押して `longPressDuration` たったら時間切れで `fire`（離したら `release`）。その前に離したら `passThrough`
///
/// 判定は押した・離した時刻で確定する（v0.4 レビュー 中3）。時間切れの処理（タイマー）が遅れても、
/// 期限を過ぎた1回目を次の押下で上書きせず先に送り直し、期限を過ぎてから離した長押しは長押しとして扱う。
/// 送り直しには、押したときの前面のアプリ（`origin`）を付けて返す（v0.4 レビュー 重大2。呼び出し側が、
/// 送るときの前面のアプリと同じか確かめる）。
public struct TriggerGestureMachine: Sendable {
    public enum Output: Equatable, Sendable {
        /// 操作を実行する
        case fire
        /// 押し続けていた操作（ホールド式の音声入力など）を離す
        case release
        /// 発動しなかった。押したキーを、押したときの前面のアプリ（origin。プロセス ID）へ送り直す
        case passThrough(origin: Int32)
    }

    private struct State: Sendable {
        var style: TriggerStyle = .single
        var downAt: TimeInterval?
        var fired = false
        var firstTapAt: TimeInterval?
        var origin: Int32 = 0
    }

    private var states: [UUID: State] = [:]

    public init() {}

    public mutating func press(_ id: UUID, style: TriggerStyle, now: TimeInterval, origin: Int32 = 0) -> [Output] {
        var s = states[id] ?? State()
        s.style = style
        defer { states[id] = s }
        switch style {
        case .single:
            s.fired = true
            s.origin = origin
            return [.fire]
        case .longPress:
            s.downAt = now
            s.fired = false
            s.origin = origin
            return []
        case .doubleTap:
            var out: [Output] = []
            if let first = s.firstTapAt {
                if now >= first, now - first <= TriggerTiming.doubleTapInterval {
                    s.firstTapAt = nil
                    s.fired = true
                    s.origin = origin // 発動した押下（2回目）の宛先
                    return [.fire]
                }
                // 期限を過ぎた1回目（タイマーより先に次の押下が来た）は、上書きせずに先に送り直す
                out.append(.passThrough(origin: s.origin))
            }
            s.firstTapAt = now
            s.origin = origin
            s.fired = false
            return out
        }
    }

    public mutating func release(_ id: UUID, style: TriggerStyle, now: TimeInterval) -> [Output] {
        guard var s = states[id] else { return [] }
        defer { states[id] = s }
        switch style {
        case .single, .doubleTap:
            guard s.fired else { return [] }
            s.fired = false
            return [.release]
        case .longPress:
            defer { s.downAt = nil; s.fired = false }
            if s.fired { return [.release] }
            guard let down = s.downAt else { return [] }
            // 期限を過ぎてから離した（タイマーがまだ来ていない）なら、長押しとして発動してから離す
            if now - down >= TriggerTiming.longPressDuration { return [.fire, .release] }
            return [.passThrough(origin: s.origin)]
        }
    }

    /// 次に `expire` を呼ぶべき時刻（待っていなければ nil）。
    public func deadline(_ id: UUID, style: TriggerStyle) -> TimeInterval? {
        guard let s = states[id] else { return nil }
        switch style {
        case .single: return nil
        case .longPress: return s.fired ? nil : s.downAt.map { $0 + TriggerTiming.longPressDuration }
        case .doubleTap: return s.firstTapAt.map { $0 + TriggerTiming.doubleTapInterval }
        }
    }

    /// 時間切れの判定。まだなら空。
    public mutating func expire(_ id: UUID, style: TriggerStyle, now: TimeInterval) -> [Output] {
        guard var s = states[id], let due = deadline(id, style: style), now >= due else { return [] }
        defer { states[id] = s }
        switch style {
        case .single: return []
        case .longPress:
            s.fired = true
            return [.fire]
        case .doubleTap:
            s.firstTapAt = nil
            return [.passThrough(origin: s.origin)]
        }
    }

    /// 最後に押した押下の宛先（プロセス ID。分からなければ nil）。長押しは押した時点の宛先を、時間切れで発動するまで保つ
    /// （v0.5 第2回レビュー 重大1: 押してから発動までの間に前面を切り替えても、切り替え先を宛先にしない）。
    public func origin(_ id: UUID) -> Int32? {
        guard let o = states[id]?.origin, o > 0 else { return nil }
        return o
    }

    /// 待っている判定を捨てる（登録し直す・一時停止するとき）。
    public mutating func reset(_ id: UUID) { states[id] = nil }
    public mutating func resetAll() { states.removeAll() }

    /// ダブルタップ・長押しのルールの判定をすべて捨てる（ルールか、キーを取り込むかどうかが変わったとき。v0.4 第3回レビュー 中1）。
    /// 捨てた後は、変わる前の押下・タイマーでは発動も送り直しもしない。単押し（Carbon のホットキー）の状態は残す。
    /// 捨てたルールの ID を返す（呼び出し側が、タイマーを取り消し、押し続けているキーを離す）。
    public mutating func resetGestures() -> [UUID] {
        let ids = states.filter { $0.value.style != .single }.map(\.key)
        for id in ids { states[id] = nil }
        return ids
    }
}

/// 送り直してよいか（v0.4 レビュー 重大2）。押したときと、送るときの前面のアプリが同じときだけ送る
/// （待っている間に別のアプリへ切り替えたら、そのアプリへ単押しを届けない）。
public enum PassThroughPolicy {
    public static func shouldResend(origin: Int32, currentFront: Int32?) -> Bool {
        origin > 0 && currentFront == origin
    }

    /// 送り直す先のプロセス（送るときは HID のストリームに流さず、このプロセスにだけ直接届ける。v0.4 第2回レビュー 重大1）。
    /// 送ってはいけないときは nil。
    public static func target(origin: Int32, currentFront: Int32?) -> Int32? {
        shouldResend(origin: origin, currentFront: currentFront) ? origin : nil
    }
}

/// コピー・ペースト・カットの送り先（v0.5.1 第1回レビュー 高）。
///
/// 送り先は、ダブルタップ・長押しなら押下の宛先（origin）、単押しなら発動した時点のキー入力の受け取り先。送る直前の
/// 受け取り先（currentTarget）がそれと違えば送らない（nil）。送るときはこのプロセスにだけ直接届ける（CGEvent.postToPid）ので、
/// 照合の後に前面が変わっても、クリップボードの内容が別のアプリに入ったり、別のアプリの選択がカットされたりしない。
public enum EditCommandPolicy {
    public static func target(origin: Int32?, currentTarget: Int32?) -> Int32? {
        guard let current = currentTarget, current > 0 else { return nil }
        if let origin, origin > 0 { return origin == current ? origin : nil }
        return current
    }
}

/// 発動してよいか（v0.5 第2回レビュー 重大1）。
///
/// - 単押し（Carbon のホットキー）は押した瞬間に発動するので、範囲だけを確かめる（登録の範囲と同じ前面のアプリで判定する）
/// - ダブルタップ・長押しは、押下の宛先（origin）が今のキー入力の受け取り先と同じで、今の前面のアプリがルールの範囲に
///   入っているときだけ発動する（押してから時間切れまでの間に別のアプリへ切り替えたら、切り替え先では発動しない）
public enum FirePolicy {
    public enum Decision: Equatable, Sendable {
        /// 発動する。destination は送出の宛先（複数キーの送出は、この宛先のまま続くときだけ送る）
        case fire(destination: Int32?)
        /// 前面のアプリがルールの範囲外になった
        case outOfScope
        /// 押下の宛先と今の受け取り先が違う（前面を切り替えた）
        case destinationChanged
    }

    public static func decide(style: TriggerStyle, scope: AppScope, origin: Int32?, currentTarget: Int32?,
                              frontmostBundleID: String?) -> Decision {
        guard scope.allows(frontmostBundleID: frontmostBundleID) else { return .outOfScope }
        switch style {
        case .single:
            return .fire(destination: currentTarget)
        case .doubleTap, .longPress:
            guard let origin, origin > 0, currentTarget == origin else { return .destinationChanged }
            return .fire(destination: origin)
        }
    }
}

// MARK: - アプリ別の有効範囲（v0.4）

/// 範囲の指定に使うアプリ（Bundle ID で見分ける。名前は表示用）。
public struct ScopedApp: Codable, Hashable, Sendable {
    public var bundleID: String
    public var name: String
    public init(bundleID: String, name: String) {
        self.bundleID = bundleID
        self.name = name
    }
}

/// ルールを有効にするアプリの範囲。「指定アプリでは無効」の間はホットキーの登録自体を外し、
/// そのアプリには同じキーがそのまま届く（Claude Desktop・Typeless などと共存するため）。
public struct AppScope: Codable, Hashable, Sendable {
    public enum Mode: String, Codable, CaseIterable, Sendable {
        case all, exclude, only
        public var label: String {
            switch self {
            case .all: return "すべてのアプリで有効"
            case .exclude: return "指定したアプリでは無効（除外）"
            case .only: return "指定したアプリだけで有効"
            }
        }
    }

    public var mode: Mode
    public var apps: [ScopedApp]
    public static let maxApps = 20

    public init(mode: Mode = .all, apps: [ScopedApp] = []) {
        self.mode = mode
        self.apps = apps
    }

    public static let all = AppScope()
    public var isAll: Bool { mode == .all }

    /// 前面のアプリ（Bundle ID）でこのルールを有効にするか。前面のアプリが分からないときは、除外は有効・限定は無効。
    public func allows(frontmostBundleID: String?) -> Bool {
        let ids = Set(apps.map { $0.bundleID.lowercased() }.filter { !$0.isEmpty })
        let front = frontmostBundleID?.lowercased()
        switch mode {
        case .all: return true
        case .exclude: return front.map { !ids.contains($0) } ?? true
        case .only: return front.map { ids.contains($0) } ?? false
        }
    }

    /// 一覧に出す短い説明（すべてのときは nil）。
    public var summary: String? {
        let names = apps.map { $0.name.isEmpty ? $0.bundleID : $0.name }
        let shown = names.prefix(2).joined(separator: "・") + (names.count > 2 ? " ほか" : "")
        switch mode {
        case .all: return nil
        case .exclude: return names.isEmpty ? "除外アプリ未指定" : "\(shown) では無効"
        case .only: return names.isEmpty ? "対象アプリ未指定" : "\(shown) だけ"
        }
    }
}
