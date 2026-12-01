import CoreGraphics
import Foundation

// MARK: - 押している間だけカーソルの速さを変える（v0.4）
//
// macOS のトラッキング速度（システム設定）は一切書き換えない。キーを押している間だけ、マウス移動のイベントの
// 移動量（deltaX / deltaY）に倍率を掛けた位置へカーソルを置く。キーを離す・アプリが終わる・落ちると、何もしない
// （通常の速さ）に戻るだけなので、OS の設定が汚れることはない。

/// 1つのルール（トリガーキーと倍率）。
public struct CursorSpeedRule: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var enabled: Bool
    /// 押している間に効くキー（仮想キーコード）。修飾キー単体（左右を区別）か、任意のキー（テンキーなど）
    public var keyCode: UInt32
    public var multiplier: Double

    /// v0.5.1 で 0.2〜4.0 から 0.3〜3.0 に（実機で 4 倍は速すぎて制御しにくく、0.2 倍は遅すぎた。範囲外の保存値は読み込み時に収める）
    public static let multiplierRange: ClosedRange<Double> = 0.3...3.0
    /// 設定画面のプリセット（減速 2 つ・加速 4 つ）
    public static let presets: [Double] = [0.4, 0.6, 1.5, 2.0, 2.5, 3.0]
    public static let maxRules = 4

    public init(id: UUID = UUID(), enabled: Bool = false, keyCode: UInt32, multiplier: Double) {
        self.id = id
        self.enabled = enabled
        self.keyCode = keyCode & 0xFFFF
        self.multiplier = Self.clamp(multiplier)
    }

    private enum CodingKeys: String, CodingKey { case id, enabled, keyCode, multiplier }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID(),
                  enabled: try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false,
                  keyCode: try c.decode(UInt32.self, forKey: .keyCode),
                  multiplier: try c.decodeIfPresent(Double.self, forKey: .multiplier) ?? Self.defaultBoost)
    }

    public static func clamp(_ m: Double) -> Double {
        guard m.isFinite else { return 1 }
        return min(max(m, multiplierRange.lowerBound), multiplierRange.upperBound)
    }

    /// 修飾キー単体か（押している間もほかのキー・クリックはそのまま届く）。それ以外のキーは、押している間の入力を止める。
    public var isModifierKey: Bool { KeyCode.modifierKeys.contains(keyCode) }
    public var isBoost: Bool { multiplier > 1 }
    public var keyLabel: String { KeyNames.name(for: keyCode) }

    public var multiplierLabel: String {
        let s = multiplier == multiplier.rounded() ? String(format: "%.1f", multiplier) : String(format: "%g", multiplier)
        return "×\(s)"
    }

    public var summary: String { "\(keyLabel) を押している間 \(multiplierLabel)（\(isBoost ? "加速" : multiplier < 1 ? "精密・減速" : "変化なし")）" }

    /// 加速の既定の倍率（v0.5.1 で 2.0 から 1.5 に。新しいルール・倍率の無い保存値に使う）
    public static let defaultBoost: Double = 1.5

    /// 初期値（どちらも OFF）: 右⌥ で 1.5 倍に加速、右⇧ で 0.4 倍に減速。
    public static func defaults() -> [CursorSpeedRule] {
        [CursorSpeedRule(keyCode: KeyCode.rightOption, multiplier: defaultBoost),
         CursorSpeedRule(keyCode: KeyCode.rightShift, multiplier: 0.4)]
    }

    /// 設定画面で選べるトリガーキー（左右を区別した修飾キー・Fn・テンキー）。
    public static let suggestedKeys: [UInt32] = [
        KeyCode.rightOption, KeyCode.leftOption, KeyCode.rightCommand, KeyCode.rightShift, KeyCode.leftShift,
        KeyCode.rightControl, KeyCode.control, KeyCode.fn, KeyCode.keypad0, KeyCode.keypadEnter, KeyCode.keypadPlus,
    ]
}

/// カーソル位置の計算（純粋なロジック。座標はグローバル座標＝左上原点）。
public enum CursorMath {
    /// 倍率を掛けた位置を返す。previous は、この押下中に前回カーソルを置いた位置（無ければ nil）。
    ///
    /// OS が動かした後の位置 location は、画面の端では切り詰められている（前の位置 + delta にならない）ので、
    /// location から逆算しない（v0.4 レビュー 中5: 端で外向きに減速すると逆向きに動いた）。前回置いた位置 + delta × 倍率
    /// を画面の中に収める。前回の位置が無い・前回の位置 + delta と location が合わない（ほかの要因でカーソルが動いた）
    /// ときは、このイベントは OS の位置のまま（次のイベントからその位置を基準にする）。
    public static func target(previous: CGPoint?, location: CGPoint, delta: CGVector, multiplier: Double, displays: [CGRect]) -> CGPoint {
        let m = CursorSpeedRule.clamp(multiplier)
        guard m != 1, delta.dx.isFinite, delta.dy.isFinite, let previous else { return location }
        let expected = clamp(CGPoint(x: previous.x + delta.dx, y: previous.y + delta.dy), to: displays)
        guard abs(expected.x - location.x) <= 1, abs(expected.y - location.y) <= 1 else { return location }
        return clamp(CGPoint(x: previous.x + delta.dx * CGFloat(m), y: previous.y + delta.dy * CGFloat(m)), to: displays)
    }

    /// どれかのディスプレイの中ならそのまま。どのディスプレイにも入らない（端の外・ディスプレイの間のすき間）なら、
    /// いちばん近いディスプレイの中の、いちばん近い点に寄せる。ディスプレイの情報が無ければそのまま返す。
    public static func clamp(_ p: CGPoint, to displays: [CGRect]) -> CGPoint {
        let rects = displays.filter { !$0.isNull && $0.width > 0 && $0.height > 0 }
        guard !rects.isEmpty else { return p }
        if rects.contains(where: { contains($0, p) }) { return p }
        var best = p
        var bestDist = CGFloat.greatestFiniteMagnitude
        for r in rects {
            let q = CGPoint(x: min(max(p.x, r.minX), r.maxX - 1), y: min(max(p.y, r.minY), r.maxY - 1))
            let d = (q.x - p.x) * (q.x - p.x) + (q.y - p.y) * (q.y - p.y)
            if d < bestDist {
                bestDist = d
                best = q
            }
        }
        return best
    }

    /// from（今の位置）から to へ動かす。to がディスプレイの外なら、from のあるディスプレイを出るところ（接続面）の先に
    /// 別のディスプレイがあるときだけそちらへ移り、無ければ from のディスプレイの中に収める（v0.5 第1回レビュー 中3:
    /// 最寄りのディスプレイへ寄せると、段違いの配置で移動の線分上に無い画面へ跳んだ）。
    public static func move(from: CGPoint, to: CGPoint, displays: [CGRect]) -> CGPoint {
        let rects = displays.filter { !$0.isNull && $0.width > 0 && $0.height > 0 }
        guard !rects.isEmpty else { return to }
        guard let src = rects.first(where: { contains($0, from) }) else { return clamp(to, to: rects) }
        if contains(src, to) { return to }
        // 線分が src を出る点と、出た辺に垂直な向きにちょうど 1pt 進んだ点（斜めの移動でもとなりの画素に届くように）
        var t: CGFloat = 1
        var limit: CGFloat = 0 // t を決めた軸の移動量
        let dx = to.x - from.x, dy = to.y - from.y
        func take(_ c: CGFloat, _ d: CGFloat) { if c < t { t = c; limit = abs(d) } }
        if dx > 0, to.x > src.maxX - 1 { take((src.maxX - 1 - from.x) / dx, dx) }
        if dx < 0, to.x < src.minX { take((src.minX - from.x) / dx, dx) }
        if dy > 0, to.y > src.maxY - 1 { take((src.maxY - 1 - from.y) / dy, dy) }
        if dy < 0, to.y < src.minY { take((src.minY - from.y) / dy, dy) }
        t = max(0, t)
        let exit = CGPoint(x: from.x + dx * t, y: from.y + dy * t)
        let step = limit > 0 ? 1 / limit : 0
        let probe = CGPoint(x: exit.x + dx * step, y: exit.y + dy * step)
        if let next = rects.first(where: { $0 != src && contains($0, probe) }) {
            return contains(next, to) ? to : clamp(to, to: [next])
        }
        return clamp(to, to: [src])
    }

    /// 置ける範囲は minX〜maxX − 1・minY〜maxY − 1（maxX・maxY はとなりのディスプレイ、または画面の外）。
    /// 外の点を寄せる先（maxX − 1）と同じ基準にする（端で小数の位置と寄せた位置が行き来して逆向きに動かないように）。
    static func contains(_ r: CGRect, _ p: CGPoint) -> Bool {
        p.x >= r.minX && p.x <= r.maxX - 1 && p.y >= r.minY && p.y <= r.maxY - 1
    }
}

/// どのトリガーキーを押しているかを覚え、今効いている倍率を返す（最後に押したキーのルールを優先）。
public struct CursorSpeedState: Sendable {
    /// 押している順のキーコード
    public private(set) var pressed: [UInt32] = []
    /// HID の状態に現れない押下（リマップツールなどがセッションの段階で送った修飾キー）。取りこぼしの確認は、HID ではなく
    /// セッションのフラグで行う（v0.5 第2回レビュー 中3: HID だけで確かめると、最初の確認で押下が切れる）
    public private(set) var sessionOnly: Set<UInt32> = []

    public init() {}

    public mutating func keyDown(_ code: UInt32) {
        pressed.removeAll { $0 == code }
        pressed.append(code)
        sessionOnly.remove(code)
    }

    public mutating func keyUp(_ code: UInt32) {
        pressed.removeAll { $0 == code }
        sessionOnly.remove(code)
    }

    /// 修飾キーの押下状態の変化（flagsChanged）。hidBacked は、押した時点で HID の状態にも押下が現れていたか
    /// （false ならセッションの段階だけの押下として追跡する）。
    public mutating func modifier(_ code: UInt32, isDown: Bool, hidBacked: Bool = true) {
        if isDown {
            keyDown(code)
            if !hidBacked { sessionOnly.insert(code) }
        } else {
            keyUp(code)
        }
    }

    /// すべて離した扱いにする（イベントの取りこぼし・停止・終了のとき）。
    public mutating func reset() {
        pressed.removeAll()
        sessionOnly.removeAll()
    }

    /// 今効いているルール（有効なルールのキーのうち、最後に押したもの）。
    public func activeRule(in rules: [CursorSpeedRule]) -> CursorSpeedRule? {
        for code in pressed.reversed() {
            if let r = rules.first(where: { $0.enabled && $0.keyCode == code }) { return r }
        }
        return nil
    }

    /// 押しているはずのキーが実際には離されていたら（key-up を取りこぼした）外す。isDown は今の物理的な状態。
    public mutating func reconcile(isDown: (UInt32) -> Bool) {
        pressed.removeAll { !isDown($0) }
        sessionOnly.formIntersection(pressed)
    }

    /// 押下の出どころに合わせて確かめる（v0.5 第2回レビュー 中3）。HID 由来の押下は HID の状態（hidDown）で、
    /// セッションの段階だけの押下はセッションのフラグ（sessionDown）で確かめる。
    public mutating func reconcile(hidDown: (UInt32) -> Bool, sessionDown: (UInt32) -> Bool) {
        let session = sessionOnly
        pressed.removeAll { session.contains($0) ? !sessionDown($0) : !hidDown($0) }
        sessionOnly.formIntersection(pressed)
    }
}

public extension AppSettings {
    /// 有効なカーソル速度ルールがあるか（イベントタップを入れるか）
    var cursorSpeedActive: Bool { cursorSpeedRules.contains { $0.enabled && $0.multiplier != 1 } }
}

/// カーソル速度のトリガーキー（修飾キー以外）の押下を止めるか（v0.4 レビュー 中4）。
/// 修飾キーなしで押したときだけ止める（⌥Space など修飾キー付きの入力は止めない）。素通し・キーの記録の間（keyCapture が false）は止めない。
/// 修飾キーのルールは押下を止めない（flagsChanged で見るだけ）。
public enum CursorKeyCapture {
    /// 押しっぱなしの繰り返し（isRepeat）は取り込まない。⌥Space の最初の押下を通した後に ⌥ だけ離しても、続く Space の繰り返しを
    /// 新しい押下として取り込まない（通した押下の離脱を止めないため。v0.4 第2回レビュー 中4）。
    public static func shouldCapture(keyCode: UInt32, modifiers: UInt32, isRepeat: Bool = false, rules: [CursorSpeedRule], keyCapture: Bool) -> Bool {
        keyCapture && !isRepeat && modifiers == 0 && rules.contains { $0.enabled && $0.keyCode == keyCode && !$0.isModifierKey }
    }
}

// MARK: - v0.5.1: 押下中のカーソル位置の追跡（加速の暴走・減速で止まる問題の根本修正）
//
// v0.5 の追跡は、イベントの位置（event.location）と移動量（mouseEventDeltaX/Y）から「OS が動かした量」を推定していた。
// 実機ではこれが自分のワープの結果を拾い直すフィードバックになっていた（docs/v0.5.1-report.md）:
// 1. ワープの直後のイベントの移動量には、ワープで跳ばした距離が含まれる（SDL などが補正している macOS の挙動）。
//    v0.5 は「ワープ前の位置が基準」の候補（location − 前回の生の位置）がこの移動量とぴったり一致するので、そちらを選び、
//    実際の手の動き h ではなく h + (前回ワープで足した量) に倍率を掛けていた。足した量が次の移動量に入って、
//    移動量_{k+1} = 倍率 × 移動量_k の漸化式になり、2.0x は 1 イベントごとに 2 倍に暴走、0.6x は 0 に縮んで止まった
// 2. CGWarpMouseCursorPosition は小数の位置を切り捨てる（macOS 27 実機で確認: 907.75 → 907）。0.6x で 1pt ずつ動かすと
//    置きたい位置 +0.6 が切り捨てで元の位置に戻り、次の推定も 1 未満になって、右・下向きは 1pt も進まなかった
//
// v0.5.1 は、手の動きを「今の本物のカーソル位置 − 前回置いた後に読み直した本物の位置」で測る。読み直した位置は自分の
// ワープを含んだ後の値なので、ワープした距離がもう一度足されることは無い（フィードバックの経路が無い）。
// 倍率を掛けた位置は小数のまま仮想の位置（virtual）に積み上げ、カーソルはそれを丸めた整数の位置に置く（切り捨てで
// 引き戻されても仮想の位置は失われない）。イベントの位置・移動量は推定に使わない（移動量は飛びの判定の目安だけ）。

/// 押している間のカーソルの位置を追跡し、倍率を掛けた位置を返す（純粋なロジック。座標はグローバル座標＝左上原点）。
public struct CursorBoostTracker: Sendable, Equatable {
    /// 倍率を掛けた仮想の位置（小数を保つ。手の動きの合計 × 倍率だけで決まる）
    public private(set) var virtual: CGPoint?
    /// 手の動きを測る基準（本物のカーソル位置。前回のイベントで読んだ位置か、置いた後に読み直した位置）
    public private(set) var base: CGPoint?
    /// 押し始める前に観測したカーソルの位置（押下中の最初のイベントの基準。v0.5 第1回レビュー 中3）
    public private(set) var anchor: CGPoint?
    /// 直前のイベントでアプリに渡した移動量（整数。前回アプリに渡した整数の位置からの差。v0.5.1 第1回レビュー 中）
    public private(set) var lastApplied: CGVector = .zero
    /// 前回アプリに渡した位置（整数に丸めたもの）。移動量はここからの差で決める（イベントの位置と移動量の合計を揃える）
    public private(set) var delivered: CGPoint?

    /// 1回のイベントの処理結果
    public struct Step: Equatable, Sendable {
        /// カーソルを置く位置（整数の点）。nil なら置かない（カーソルはすでにその位置にある）
        public var warp: CGPoint?
        /// アプリに渡すイベントの位置（置いた位置、置かないなら今のカーソルの位置）
        public var location: CGPoint
        /// アプリに渡す移動量（前回アプリに渡した整数の位置から、今回の位置を丸めた整数の位置までの差）。
        /// mouseEventDeltaX/Y は整数のフィールドなので、仮想の位置の小数の差（×0.6 なら 0.6）を書くと毎回 0 に切り捨てられ、
        /// 移動量を使うアプリ（ドラッグ）が止まる（v0.5.1 第1回レビュー 中）。整数の差なら合計がイベントの位置の移動と一致する
        public var applied: CGVector
    }

    public init() {}

    /// 押下が終わった・停止した・ディスプレイが変わった・ワープに失敗した（次のイベントから測り直す。基準も捨てる）
    public mutating func reset() {
        virtual = nil
        base = nil
        anchor = nil
        lastApplied = .zero
        delivered = nil
    }

    /// 押下の区切り（押し始め・離した・倍率が変わった）。最後に測った本物の位置を次の基準にして、押下中の追跡だけを捨てる。
    public mutating func rebase() {
        anchor = base ?? anchor
        virtual = nil
        base = nil
        lastApplied = .zero
        delivered = nil
    }

    /// 押し始める前に観測した位置を基準にする（押下中でないときに届いた移動イベントの位置）。押下中は変えない。
    public mutating func observe(_ location: CGPoint) {
        guard base == nil, location.x.isFinite, location.y.isFinite else { return }
        anchor = location
    }

    /// カーソルが飛んだ（ほかのアプリのワープ・ディスプレイの変更など）とみなす距離（1 イベントの手の動き）
    static func jumpDistance(_ delta: CGVector, multiplier: Double) -> CGFloat {
        let d = delta.dx.isFinite && delta.dy.isFinite ? max(abs(delta.dx), abs(delta.dy)) : 0
        return 64 + 3 * CGFloat(max(multiplier, 1)) * d
    }

    /// 1回の移動のイベントを処理する。cursor は今の本物のカーソル位置（イベントの位置ではない。列に並んでいた古いイベントでも
    /// 今の位置を使うので、手の動きを二度数えたり取りこぼしたりしない）。delta はイベントの移動量（飛びの判定の目安だけ）。
    /// nil ならこのイベントは調整しない（OS の位置のまま）。
    ///
    /// 押し始めの基準は、押す前に観測した位置（anchor）。基準が無いときは、最初のイベントで基準を決めるだけで調整しない。
    /// 画面の外へ出る移動は、移動の線分が通る接続面の先に別のディスプレイがあるときだけ移る（段違いの配置で跳ばない）。
    public mutating func next(cursor: CGPoint, delta: CGVector, multiplier: Double, displays: [CGRect]) -> Step? {
        let m = CursorSpeedRule.clamp(multiplier)
        guard m != 1, cursor.x.isFinite, cursor.y.isFinite else {
            reset()
            return nil
        }
        if base == nil {
            guard let anchor else {
                restart(at: cursor) // 基準だけを決める（このイベントは OS の位置のまま）
                return nil
            }
            base = anchor
            virtual = anchor
            delivered = Self.integral(anchor) // 押す前の最後のイベントでアプリに渡った位置
        }
        guard let b = base, let v0 = virtual else { return nil }
        // 手の動き（前回測った・置いた後に読み直した本物の位置からの差）。自分のワープは基準に含まれているので数えない
        let hand = CGVector(dx: cursor.x - b.x, dy: cursor.y - b.y)
        if max(abs(hand.dx), abs(hand.dy)) > Self.jumpDistance(delta, multiplier: m) {
            restart(at: cursor) // 飛んだ位置から測り直す（このイベントは OS の位置のまま）
            return nil
        }
        let v1 = CursorMath.move(from: v0, to: CGPoint(x: v0.x + hand.dx * CGFloat(m), y: v0.y + hand.dy * CGFloat(m)), displays: displays)
        virtual = v1
        // ワープは小数を切り捨てるので、こちらで丸めた整数の位置に置く（仮想の位置の小数は保つ）
        let place = Self.integral(v1)
        if abs(place.x - cursor.x) < 0.5, abs(place.y - cursor.y) < 0.5 {
            base = cursor // すでにその位置にある（ワープしない。不要なワープでイベントの流れを乱さない）
            return deliver(Step(warp: nil, location: cursor, applied: .zero))
        }
        base = place // 置いた後に読み直した位置で placed(actual:) が上書きする
        return deliver(Step(warp: place, location: place, applied: .zero))
    }

    /// アプリに渡す移動量を、前回アプリに渡した整数の位置からの差にする（合計がイベントの位置の移動と一致する）
    private mutating func deliver(_ step: Step) -> Step {
        var s = step
        let now = Self.integral(step.location)
        let prev = delivered ?? now
        s.applied = CGVector(dx: now.x - prev.x, dy: now.y - prev.y)
        delivered = now
        lastApplied = s.applied
        return s
    }

    static func integral(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x.rounded(), y: p.y.rounded()) }

    /// カーソルを置いた後に読み直した本物の位置（ワープの丸め・置いた直後の手の動きを含む）。次の手の動きはここから測る。
    /// actual が nil（読めなかった）なら、置いた位置を基準のままにする。
    public mutating func placed(actual: CGPoint?) {
        guard base != nil, let actual, actual.x.isFinite, actual.y.isFinite else { return }
        base = actual
    }

    private mutating func restart(at p: CGPoint) {
        base = p
        virtual = p
        lastApplied = .zero
        delivered = Self.integral(p) // このイベントは OS の位置のまま（アプリにはこの位置が渡る）
    }
}

/// 修飾キー（左右を区別）が押されているかを、イベントのフラグ（CGEventFlags の生の値）から判定する。
///
/// 左右のビット（デバイス依存のビット）が付かないキーボード・リマップツールもあるので、そのときは左右を区別しない
/// フラグ（⌥ など）で判定する（v0.4 は左右のビットだけを見ていたため、ビットの無い環境で押下を認識できなかった）。
public enum ModifierKeyState {
    static let alphaShift: UInt64 = 0x10000
    static let shift: UInt64 = 0x20000
    static let control: UInt64 = 0x40000
    static let option: UInt64 = 0x80000
    static let command: UInt64 = 0x100000
    static let secondaryFn: UInt64 = 0x800000

    /// (左右を区別しないフラグ, このキーのビット, 反対側のキーのビット)
    static func masks(for code: UInt32) -> (generic: UInt64, device: UInt64, sibling: UInt64)? {
        switch code {
        case KeyCode.control: return (control, 0x01, 0x2000)
        case KeyCode.rightControl: return (control, 0x2000, 0x01)
        case KeyCode.leftShift: return (shift, 0x02, 0x04)
        case KeyCode.rightShift: return (shift, 0x04, 0x02)
        case KeyCode.leftCommand: return (command, 0x08, 0x10)
        case KeyCode.rightCommand: return (command, 0x10, 0x08)
        case KeyCode.leftOption: return (option, 0x20, 0x40)
        case KeyCode.rightOption: return (option, 0x40, 0x20)
        case KeyCode.fn: return (secondaryFn, 0, 0)
        case 0x39: return (alphaShift, 0, 0) // Caps Lock
        default: return nil
        }
    }

    public enum Reading: Equatable, Sendable {
        case down
        case up
        /// 左右のビットが無く、左右を区別しないフラグだけが立っている（左右どちらが押されているか分からない）
        case ambiguous
    }

    /// フラグから、そのキー（左右を区別）の状態を読む。
    public static func reading(_ code: UInt32, flags: UInt64) -> Reading {
        guard let m = masks(for: code), flags & m.generic != 0 else { return .up }
        if m.device == 0 { return .down }
        if flags & m.device != 0 { return .down }
        if flags & m.sibling != 0 { return .up }
        return .ambiguous
    }

    /// flagsChanged を受けた後の押下状態（v0.5 第1回レビュー 中4）。そのキーの変化を表すイベントなので、左右が分からないときは
    /// 押していなかったら押した・押していたら離した、とする（左右の ⌥ を押して右だけを離したとき、左が保つ共通の ⌥ ビットで
    /// 右も押下中と誤らない）。
    public static func afterFlagsChanged(_ code: UInt32, flags: UInt64, wasDown: Bool) -> Bool {
        switch reading(code, flags: flags) {
        case .down: return true
        case .up: return false
        case .ambiguous: return !wasDown
        }
    }

    /// key-up の取りこぼしの確認で、まだ押しているとみなすか。左右別の物理状態（keyState）を優先し、それが押していないと
    /// 言っても、フラグが左右のビットで押下を示すとき・左右の区別が付かないとき（リマップツールなど）は押したままとみなす。
    public static func stillDown(_ code: UInt32, keyStates: [Bool], flags: [UInt64]) -> Bool {
        if keyStates.contains(true) { return true }
        return flags.contains { reading(code, flags: $0) != .up }
    }

    /// flagsChanged（または今のフラグ）で、そのキーが押されているか。修飾キーでなければ false。
    public static func isDown(_ code: UInt32, flags: UInt64) -> Bool {
        guard let m = masks(for: code), flags & m.generic != 0 else { return false }
        if m.device == 0 { return true }
        if flags & m.device != 0 { return true }
        // 左右のビットが付く環境で、反対側だけが立っている（このキーは離された）
        if flags & m.sibling != 0 { return false }
        return true // 左右のビットが付かない環境
    }
}
