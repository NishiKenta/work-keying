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

    public static let multiplierRange: ClosedRange<Double> = 0.2...4.0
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
                  multiplier: try c.decodeIfPresent(Double.self, forKey: .multiplier) ?? 2.0)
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

    /// 初期値（どちらも OFF）: 右⌥ で 2 倍に加速、右⇧ で 0.4 倍に減速。
    public static func defaults() -> [CursorSpeedRule] {
        [CursorSpeedRule(keyCode: KeyCode.rightOption, multiplier: 2.0),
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

// MARK: - v0.5: 押下中のカーソル位置の追跡（MacBook 実機で効かなかった問題の修正）
//
// v0.4 の CursorMath.target は「前回置いた位置 + delta」と OS が動かした後の位置（event.location）が 1pt 以内で一致したときだけ
// 倍率を掛けていた。実機では次の理由でほぼ毎回一致せず、倍率が掛からなかった（= 効かない）:
// 1. CGWarpMouseCursorPosition の直後は、ハードウェアの移動が約 0.25 秒抑制される（ワープのたびにカーソルが止まり、
//    抑制中に届いたイベントの位置は前回置いた位置と合わない）
// 2. イベントはワープより前に計算済みのものが列に並んでいる（その位置はワープ前の位置が基準）
// 3. トラックパッドは移動量（delta）が整数に丸められ、位置は小数で動く（ゆっくり動かすと delta が 0 のまま位置だけ動く）
// v0.5 では、毎回の移動量を「ワープ後の位置が基準」「ワープ前の位置が基準」の2通りで求め、delta に近いほうを使う
// （どちらとも合わなければ delta を使う）。カーソルが大きく飛んだときだけ測り直す。ワープの後は
// CGAssociateMouseAndMouseCursorPosition(1) で抑制を解く（呼び出し側）。

/// 押している間のカーソルの位置を追跡し、倍率を掛けた位置を返す（純粋なロジック。座標はグローバル座標＝左上原点）。
public struct CursorBoostTracker: Sendable, Equatable {
    /// この押下中に前回カーソルを置いた位置
    public private(set) var lastTarget: CGPoint?
    /// 前回のイベントの、OS が動かした後の位置（書き換える前）
    public private(set) var lastRaw: CGPoint?
    /// 押し始める前に観測したカーソルの位置（押下中の最初のイベントの基準。v0.5 第1回レビュー 中3）
    public private(set) var anchor: CGPoint?
    /// 直前のイベントで実際に動かした量（アプリに渡す移動量。画面の端で止めた分を含めて実際の補正結果と揃える）
    public private(set) var lastApplied: CGVector = .zero

    public init() {}

    /// 押下が終わった・倍率が変わった・停止した・ディスプレイが変わった（次のイベントから測り直す）
    public mutating func reset() {
        lastTarget = nil
        lastRaw = nil
        anchor = nil
        lastApplied = .zero
    }

    /// 押下の区切り（押し始め・離した・倍率が変わった）。最後に置いた位置（無ければ最後に観測した位置）を次の基準にして、
    /// 押下中の追跡だけを捨てる（ディスプレイの変更・ワープの失敗では reset を使い、基準も捨てる）。
    public mutating func rebase() {
        anchor = lastTarget ?? lastRaw ?? anchor
        lastTarget = nil
        lastRaw = nil
        lastApplied = .zero
    }

    /// 押し始める前に観測した位置を基準にする（押下中でないときに届いた移動イベントの位置）。押下中は変えない。
    public mutating func observe(_ location: CGPoint) {
        guard lastTarget == nil, location.x.isFinite, location.y.isFinite else { return }
        anchor = location
    }

    /// delta と実際の移動量の食い違いをどこまで許すか（整数への丸め・加速のずれ）
    static func tolerance(_ delta: CGVector) -> CGFloat { 2 + 0.25 * max(abs(delta.dx), abs(delta.dy)) }

    /// カーソルが飛んだ（ほかのアプリのワープ・ディスプレイの変更など）とみなす距離
    static func jumpDistance(_ delta: CGVector, multiplier: Double) -> CGFloat {
        64 + 3 * CGFloat(max(multiplier, 1)) * max(abs(delta.dx), abs(delta.dy))
    }

    /// 1回の移動のイベントを処理する。置く位置を返す。nil ならこのイベントは調整しない（OS の位置のまま）。
    ///
    /// 押し始めの基準は、押す前に観測した位置（anchor）。OS が画面の端で位置を切り詰めていても、基準 + 移動量 × 倍率を
    /// 画面の中に収めるので逆向きには動かない。基準が無いときは、最初のイベントで基準を決めるだけで調整しない。
    /// 画面の外へ出る移動は、移動の線分が通る接続面の先に別のディスプレイがあるときだけ移る（段違いの配置で跳ばない）。
    public mutating func next(location: CGPoint, delta: CGVector, multiplier: Double, displays: [CGRect]) -> CGPoint? {
        let m = CursorSpeedRule.clamp(multiplier)
        guard m != 1, delta.dx.isFinite, delta.dy.isFinite, location.x.isFinite, location.y.isFinite else {
            reset()
            return nil
        }
        defer { lastRaw = location }
        if lastTarget == nil {
            guard let anchor else {
                lastTarget = location // 基準だけを決める（このイベントは OS の位置のまま）
                lastApplied = delta
                return nil
            }
            lastTarget = anchor
            lastRaw = anchor
        }
        guard let base = lastTarget, let raw = lastRaw else { return nil }
        guard let move = Self.movement(location: location, raw: raw, target: base, delta: delta, multiplier: m) else {
            lastTarget = location // 飛んだ位置から測り直す（このイベントは OS の位置のまま）
            lastApplied = delta
            return nil
        }
        let t = CursorMath.move(from: base, to: CGPoint(x: base.x + move.dx * CGFloat(m), y: base.y + move.dy * CGFloat(m)), displays: displays)
        lastApplied = CGVector(dx: t.x - base.x, dy: t.y - base.y)
        lastTarget = t
        return t
    }

    /// このイベントで OS が動かした量。ワープ後の位置（target）が基準か、ワープ前の位置（raw）が基準かを delta で見分ける。
    /// どちらとも合わない（画面の端で OS が位置を切り詰めた）なら delta。カーソルが飛んだなら nil。
    static func movement(location: CGPoint, raw: CGPoint, target: CGPoint, delta: CGVector, multiplier: Double) -> CGVector? {
        let candidates = [CGVector(dx: location.x - target.x, dy: location.y - target.y),
                          CGVector(dx: location.x - raw.x, dy: location.y - raw.y)]
        func gap(_ v: CGVector) -> CGFloat { max(abs(v.dx - delta.dx), abs(v.dy - delta.dy)) }
        if let best = candidates.min(by: { gap($0) < gap($1) }), gap(best) <= tolerance(delta) { return best }
        let far = jumpDistance(delta, multiplier: multiplier)
        if candidates.allSatisfy({ max(abs($0.dx), abs($0.dy)) > far }) { return nil }
        return delta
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
