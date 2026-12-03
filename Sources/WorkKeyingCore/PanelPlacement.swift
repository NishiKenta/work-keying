import CoreGraphics
import Foundation

// MARK: - パネルを開く位置（v0.6.2）

/// クリップボード・スニペットのパネルを開く位置。
///
/// 設定ファイルには文字列で書く。知らない値（新しい版が足した位置）は既定（画面の中央）として読み、設定全体を
/// 読めないものにはしない（古い版に戻しても、ほかの設定はそのまま使える）。
public enum PanelPlacement: String, CaseIterable, Identifiable, Codable, Sendable {
    /// マウスのある画面の中央やや上（Spotlight と同じ位置感。v0.6.1 までの動作で、既定）
    case screenCenter
    /// マウスの位置（パネルの左上をマウスの位置に合わせ、画面からはみ出す分は内側へ寄せる）
    case mouseCursor

    public static let `default`: PanelPlacement = .screenCenter

    public var id: String { rawValue }

    /// 設定画面の切り替えに出す短い名前
    public var title: String {
        switch self {
        case .screenCenter: return "画面の中央"
        case .mouseCursor: return "マウスの位置"
        }
    }

    public var symbol: String {
        switch self {
        case .screenCenter: return "macwindow"
        case .mouseCursor: return "cursorarrow"
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = PanelPlacement(rawValue: raw) ?? .default
    }
}

/// 画面1枚の位置（AppKit の座標。原点はメインの画面の左下で、ほかの画面は負の座標にもなる）。
public struct ScreenGeometry: Equatable, Sendable {
    /// 画面全体（NSScreen.frame）
    public var frame: CGRect
    /// メニューバー・Dock を除いた範囲（NSScreen.visibleFrame）
    public var visibleFrame: CGRect

    public init(frame: CGRect, visibleFrame: CGRect) {
        self.frame = frame
        self.visibleFrame = visibleFrame
    }
}

/// パネルの置き場所の計算（画面に依らない純粋な関数。AppKit 側は NSScreen と NSEvent.mouseLocation を渡すだけ）。
public enum PanelPlacementCalculator {
    /// マウスのある画面。NSMouseInRect（flipped: false）と同じく、左端・上端は含み、右端・下端は含まない。
    /// どの画面にも入っていない（画面の切り替えの途中など）ときは、いちばん近い画面。画面が無ければ nil。
    public static func screen(containing point: CGPoint, in screens: [ScreenGeometry]) -> ScreenGeometry? {
        if let hit = screens.first(where: { contains($0.frame, point) }) { return hit }
        return screens.min { distance(point, $0.frame) < distance(point, $1.frame) }
    }

    /// パネルの枠。画面が1枚も無ければ nil（置き場所を変えない）。
    ///
    /// - screenCenter: マウスのある画面の visibleFrame の中央やや上（高さの 6 割の位置を中心にする。v0.6.1 までと同じ計算）
    /// - mouseCursor: パネルの左上をマウスの位置に置き、マウスのある画面の visibleFrame の中へ収める。パネルが
    ///   visibleFrame より大きい向きは、左端・上端をそろえる（検索欄のある上側と左側を見えるようにする）
    public static func frame(for placement: PanelPlacement, panelSize: CGSize, mouse: CGPoint, screens: [ScreenGeometry]) -> CGRect? {
        guard let screen = screen(containing: mouse, in: screens) else { return nil }
        let vf = screen.visibleFrame
        let w = panelSize.width, h = panelSize.height
        switch placement {
        case .screenCenter:
            return CGRect(x: vf.midX - w / 2, y: vf.minY + vf.height * 0.6 - h / 2, width: w, height: h)
        case .mouseCursor:
            let x = clamp(mouse.x, length: w, min: vf.minX, max: vf.maxX, preferMin: true)
            let y = clamp(mouse.y - h, length: h, min: vf.minY, max: vf.maxY, preferMin: false)
            return CGRect(x: x.rounded(.down), y: y.rounded(.down), width: w, height: h)
        }
    }

    /// 長さ length の区間の始点 start を [min, max] に収める。区間の方が長いときは、preferMin なら始点を min に、
    /// そうでなければ終点を max にそろえる。
    static func clamp(_ start: CGFloat, length: CGFloat, min lo: CGFloat, max hi: CGFloat, preferMin: Bool) -> CGFloat {
        if length >= hi - lo { return preferMin ? lo : hi - length }
        return Swift.min(Swift.max(start, lo), hi - length)
    }

    static func contains(_ r: CGRect, _ p: CGPoint) -> Bool {
        p.x >= r.minX && p.x < r.maxX && p.y > r.minY && p.y <= r.maxY
    }

    static func distance(_ p: CGPoint, _ r: CGRect) -> CGFloat {
        let dx = Swift.max(r.minX - p.x, 0, p.x - r.maxX)
        let dy = Swift.max(r.minY - p.y, 0, p.y - r.maxY)
        return dx * dx + dy * dy
    }
}
