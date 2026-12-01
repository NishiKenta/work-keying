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

    public init() {}

    public mutating func keyDown(_ code: UInt32) {
        pressed.removeAll { $0 == code }
        pressed.append(code)
    }

    public mutating func keyUp(_ code: UInt32) { pressed.removeAll { $0 == code } }

    /// 修飾キーの押下状態の変化（flagsChanged）。
    public mutating func modifier(_ code: UInt32, isDown: Bool) {
        if isDown { keyDown(code) } else { keyUp(code) }
    }

    /// すべて離した扱いにする（イベントの取りこぼし・停止・終了のとき）。
    public mutating func reset() { pressed.removeAll() }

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
