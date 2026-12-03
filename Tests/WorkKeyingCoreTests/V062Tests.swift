import CoreGraphics
import Foundation
import Testing
@testable import WorkKeyingCore

// v0.6.2: パネル（クリップボード・スニペット）を、画面の中央だけでなくマウスの位置でも開けるようにする

private let panel = CGSize(width: 760, height: 520)

/// メニューバー 25pt・下に Dock 70pt がある画面
private func screen(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, menu: CGFloat = 25, dock: CGFloat = 70) -> ScreenGeometry {
    ScreenGeometry(frame: CGRect(x: x, y: y, width: w, height: h),
                   visibleFrame: CGRect(x: x, y: y + dock, width: w, height: h - dock - menu))
}

private let main = screen(0, 0, 1920, 1080)

private func at(_ mouse: CGPoint, _ screens: [ScreenGeometry] = [main], size: CGSize = panel) -> CGRect? {
    PanelPlacementCalculator.frame(for: .mouseCursor, panelSize: size, mouse: mouse, screens: screens)
}

/// パネルが visibleFrame の中に収まっている
private func inside(_ r: CGRect, _ s: ScreenGeometry) -> Bool {
    s.visibleFrame.contains(r)
}

@Suite("v0.6.2 パネルを開く位置: マウスの位置の計算")
struct V062MouseCursorPlacementTests {
    @Test("画面の真ん中では、パネルの左上がマウスの位置に来る")
    func topLeftAtMouse() throws {
        let r = try #require(at(CGPoint(x: 600, y: 800)))
        #expect(r.origin == CGPoint(x: 600, y: 280))
        #expect(r.size == panel)
        #expect(inside(r, main))
    }

    @Test("右端の近くでは左へ寄せ、右端をそろえる")
    func rightEdge() throws {
        let r = try #require(at(CGPoint(x: 1900, y: 800)))
        #expect(r.maxX == main.visibleFrame.maxX)
        #expect(r.maxY == 800)
        #expect(inside(r, main))
    }

    @Test("左端（x = 画面の左端）ではそのまま左端から")
    func leftEdge() throws {
        let r = try #require(at(CGPoint(x: 0, y: 800)))
        #expect(r.minX == 0)
        #expect(inside(r, main))
    }

    @Test("下端（Dock の上）の近くでは上へ寄せ、パネルの下端を visibleFrame の下端にそろえる")
    func bottomEdge() throws {
        let r = try #require(at(CGPoint(x: 600, y: 100)))
        #expect(r.minY == main.visibleFrame.minY)
        #expect(inside(r, main))
    }

    @Test("Dock の上にマウスがあっても、パネルは Dock に重ならない")
    func overDock() throws {
        let r = try #require(at(CGPoint(x: 600, y: 10)))
        #expect(r.minY == main.visibleFrame.minY)
        #expect(inside(r, main))
    }

    @Test("メニューバーの上にマウスがあるときは、パネルの上端を visibleFrame の上端（メニューバーの下）にそろえる")
    func overMenuBar() throws {
        let r = try #require(at(CGPoint(x: 600, y: 1075)))
        #expect(r.maxY == main.visibleFrame.maxY)
        #expect(inside(r, main))
    }

    @Test("4 つの角のそれぞれで、パネル全体が visibleFrame に収まる")
    func corners() throws {
        let vf = main.visibleFrame
        for p in [CGPoint(x: 0, y: 1080), CGPoint(x: 1919, y: 1080), CGPoint(x: 0, y: 1), CGPoint(x: 1919, y: 1),
                  CGPoint(x: vf.minX, y: vf.maxY), CGPoint(x: vf.maxX - 1, y: vf.minY + 1)] {
            let r = try #require(at(p))
            #expect(inside(r, main), "\(p) → \(r)")
        }
    }

    @Test("小数の位置は整数に切り捨てる（にじまない）")
    func roundsDown() throws {
        let r = try #require(at(CGPoint(x: 600.75, y: 800.5)))
        #expect(r.origin == CGPoint(x: 600, y: 280))
    }
}

@Suite("v0.6.2 パネルを開く位置: 複数の画面と負の座標")
struct V062MultiDisplayPlacementTests {
    /// 右に置いたサブの画面（メニューバー・Dock 無し）
    let right = screen(1920, 0, 2560, 1440, menu: 0, dock: 0)
    /// 左に置いたサブの画面（x が負）
    let left = screen(-1440, 200, 1440, 900, menu: 0, dock: 0)
    /// 上に置いたサブの画面
    let above = screen(200, 1080, 1600, 900, menu: 0, dock: 0)
    /// 左下に置いたサブの画面（x・y とも負）
    let lowerLeft = screen(-1280, -1024, 1280, 1024, menu: 0, dock: 0)

    var all: [ScreenGeometry] { [main, right, left, above, lowerLeft] }

    @Test("マウスのある画面を選ぶ（右の画面）")
    func picksRight() throws {
        let r = try #require(at(CGPoint(x: 3000, y: 700), all))
        #expect(r.origin == CGPoint(x: 3000, y: 180))
        #expect(inside(r, right))
    }

    @Test("右の画面の左端（境目）では、メインの画面にはみ出さない")
    func rightScreenBoundary() throws {
        let r = try #require(at(CGPoint(x: 1920, y: 700), all))
        #expect(inside(r, right))
        #expect(r.minX == 1920)
    }

    @Test("メインの画面の右端の近くでは、右の画面へはみ出さずメインの中に寄せる")
    func mainRightEdgeNextToSecondary() throws {
        let r = try #require(at(CGPoint(x: 1919, y: 700), all))
        #expect(inside(r, main))
    }

    @Test("左の画面（負の x）でも、その画面の中に収める")
    func leftNegativeX() throws {
        let mid = try #require(at(CGPoint(x: -1000, y: 900), all))
        #expect(mid.origin == CGPoint(x: -1000, y: 380))
        #expect(inside(mid, left))
        let edge = try #require(at(CGPoint(x: -100, y: 250), all))
        #expect(inside(edge, left))
        #expect(edge.maxX == 0)
        #expect(edge.minY == 200)
        let far = try #require(at(CGPoint(x: -1440, y: 1100), all))
        #expect(inside(far, left))
        #expect(far.minX == -1440)
        #expect(far.maxY == 1100)
    }

    @Test("上の画面（メインより上の y）でも、その画面の中に収める")
    func aboveScreen() throws {
        let r = try #require(at(CGPoint(x: 1700, y: 1100), all))
        #expect(inside(r, above))
        #expect(r.minY == 1080)
        #expect(r.maxX == 1800)
    }

    @Test("左下の画面（x・y とも負）でも、その画面の中に収める")
    func lowerLeftNegative() throws {
        for p in [CGPoint(x: -1280, y: -1), CGPoint(x: -1, y: -1000), CGPoint(x: -640, y: -500)] {
            let r = try #require(at(p, all))
            #expect(inside(r, lowerLeft), "\(p) → \(r)")
        }
    }

    @Test("画面の境目は NSMouseInRect と同じ（左端・上端は含み、右端・下端は含まない）")
    func boundaryRule() {
        #expect(PanelPlacementCalculator.screen(containing: CGPoint(x: 1920, y: 500), in: all) == right)
        #expect(PanelPlacementCalculator.screen(containing: CGPoint(x: 1919.5, y: 500), in: all) == main)
        #expect(PanelPlacementCalculator.screen(containing: CGPoint(x: 500, y: 1080), in: all) == main)
        #expect(PanelPlacementCalculator.screen(containing: CGPoint(x: 500, y: 1080.5), in: all) == above)
        #expect(PanelPlacementCalculator.screen(containing: CGPoint(x: -1, y: 0), in: all) == lowerLeft)
    }

    @Test("どの画面にも入っていない位置では、いちばん近い画面の中に収める")
    func outsideAllScreens() throws {
        let r = try #require(at(CGPoint(x: 5000, y: 700), all))
        #expect(inside(r, right))
        let below = try #require(at(CGPoint(x: 1000, y: -50), [main, right]))
        #expect(inside(below, main))
    }

    @Test("画面が1枚も無いときは nil（置き場所を変えない）")
    func noScreens() {
        #expect(at(CGPoint(x: 0, y: 0), []) == nil)
        #expect(PanelPlacementCalculator.frame(for: .screenCenter, panelSize: panel, mouse: .zero, screens: []) == nil)
    }
}

@Suite("v0.6.2 パネルを開く位置: パネルが画面より大きいとき")
struct V062OversizedPanelPlacementTests {
    let small = screen(0, 0, 640, 480, menu: 25, dock: 0)

    @Test("幅も高さも大きいときは、左端と上端（検索欄の側）をそろえる")
    func bothLarger() throws {
        for p in [CGPoint(x: 10, y: 10), CGPoint(x: 630, y: 470), CGPoint(x: 320, y: 240)] {
            let r = try #require(at(p, [small]))
            #expect(r.minX == small.visibleFrame.minX)
            #expect(r.maxY == small.visibleFrame.maxY)
            #expect(r.size == panel)
        }
    }

    @Test("幅だけ大きいときは、左端をそろえ、上下は収める")
    func widthOnly() throws {
        let narrow = screen(-700, 0, 700, 1080, menu: 0, dock: 0)
        let r = try #require(at(CGPoint(x: -300, y: 100), [narrow]))
        #expect(r.minX == -700)
        #expect(r.minY == 0)
        #expect(r.maxY <= narrow.visibleFrame.maxY)
    }

    @Test("高さだけ大きいときは、上端をそろえ、左右は収める")
    func heightOnly() throws {
        let short = screen(0, -400, 1920, 400, menu: 0, dock: 0)
        let r = try #require(at(CGPoint(x: 1900, y: -10), [short]))
        #expect(r.maxY == 0)
        #expect(r.maxX == 1920)
    }

    @Test("ちょうど同じ大きさなら、画面にぴったり重ねる")
    func exactFit() throws {
        let fit = ScreenGeometry(frame: CGRect(x: 100, y: 100, width: 760, height: 520),
                                 visibleFrame: CGRect(x: 100, y: 100, width: 760, height: 520))
        let r = try #require(at(CGPoint(x: 500, y: 300), [fit]))
        #expect(r == fit.visibleFrame)
    }
}

@Suite("v0.6.2 パネルを開く位置: 画面の中央（既定・これまでと同じ）")
struct V062ScreenCenterPlacementTests {
    @Test("マウスのある画面の visibleFrame の中央やや上（v0.6.1 までと同じ計算）")
    func sameAsBefore() throws {
        let right = screen(1920, -200, 2560, 1440, menu: 0, dock: 0)
        for (mouse, s) in [(CGPoint(x: 10, y: 10), main), (CGPoint(x: 3000, y: 0), right)] {
            let r = try #require(PanelPlacementCalculator.frame(for: .screenCenter, panelSize: panel, mouse: mouse, screens: [main, right]))
            let vf = s.visibleFrame
            #expect(r.origin == CGPoint(x: vf.midX - panel.width / 2, y: vf.minY + vf.height * 0.6 - panel.height / 2))
        }
    }

    @Test("マウスの位置には依らない（同じ画面のどこでも同じ位置）")
    func independentOfMouse() {
        let a = PanelPlacementCalculator.frame(for: .screenCenter, panelSize: panel, mouse: CGPoint(x: 1, y: 1), screens: [main])
        let b = PanelPlacementCalculator.frame(for: .screenCenter, panelSize: panel, mouse: CGPoint(x: 1900, y: 1070), screens: [main])
        #expect(a == b)
    }
}

@Suite("v0.6.2 パネルを開く位置: 設定の保存と互換")
struct V062PanelPlacementSettingsTests {
    private func decode(_ json: String) throws -> AppSettings {
        try JSONDecoder().decode(AppSettings.self, from: Data(json.utf8))
    }

    @Test("新しい設定の既定は画面の中央")
    func defaultIsCenter() {
        #expect(AppSettings().panelPlacement == .screenCenter)
        #expect(PanelPlacement.default == .screenCenter)
    }

    @Test("v0.6.1 までの設定（項目が無い）は画面の中央として読む")
    func oldSettingsReadAsCenter() throws {
        #expect(AppSettings.currentVersion >= 7)
        let s = try decode(#"{"version":7,"bindings":[],"autoPaste":false}"#)
        #expect(s.panelPlacement == .screenCenter)
        #expect(s.autoPaste == false)
        let v1 = try decode(#"{"bindings":[]}"#)
        #expect(v1.panelPlacement == .screenCenter)
    }

    @Test("保存して読み直すと、マウスの位置の選択が残る")
    func roundTrip() throws {
        var s = AppSettings()
        s.panelPlacement = .mouseCursor
        let data = try JSONEncoder().encode(s)
        #expect(String(decoding: data, as: UTF8.self).contains(#""panelPlacement":"mouseCursor""#))
        let back = try JSONDecoder().decode(AppSettings.self, from: data)
        #expect(back.panelPlacement == .mouseCursor)
        #expect(back == s)
    }

    @Test("知らない値・壊れた値は画面の中央として読み、ほかの設定は捨てない")
    func unknownOrBrokenValue() throws {
        let future = try decode(#"{"version":7,"bindings":[],"panelPlacement":"textCaret","autoPaste":false}"#)
        #expect(future.panelPlacement == .screenCenter)
        #expect(future.autoPaste == false)
        let broken = try decode(#"{"version":7,"bindings":[],"panelPlacement":42,"historyLimit":500}"#)
        #expect(broken.panelPlacement == .screenCenter)
        #expect(broken.historyLimit == 500)
    }

    @Test("ディスクの設定（StoredLoad）でも、項目の無い形式 7 の設定はそのまま読める")
    func storeLoadsWithoutField() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wk-v062-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("settings.json")
        try Data(#"{"version":7,"bindings":[],"historyLimit":800}"#.utf8).write(to: url)
        let s = try #require(JSONStore<AppSettings>(url: url).load())
        #expect(s.panelPlacement == .screenCenter)
        #expect(s.historyLimit == 800)
    }

    @Test("書き出し（SettingsTransfer）には入れず、形式の番号も変わらない（このマシンでの好みの設定のため）")
    func notExported() throws {
        var s = AppSettings()
        s.panelPlacement = .mouseCursor
        let data = try SettingsTransfer.export(settings: s, snippets: [], appVersion: "0.6.2", now: Date(timeIntervalSince1970: 0))
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("panelPlacement"))
        #expect(SettingsExport.currentFormatVersion == 6)
        guard case .success(let e) = SettingsTransfer.parse(data) else { Issue.record("parse failed"); return }
        #expect(e.formatVersion == SettingsExport.baseFormatVersion)
    }
}
