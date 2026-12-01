import CoreGraphics
import Foundation
import Testing
@testable import WorkKeyingCore

// v0.5.1: カーソル加速の実機バグ（2.0x が暴走・0.6x で止まる）の根本修正と、ショートカットの操作の追加
// （おりょうさん要望: コピー・ペースト・カット、ミッションコントロール）。

private let display = CGRect(x: 0, y: 0, width: 1512, height: 982)

// MARK: - macOS の振る舞いを真似た模擬環境

/// 実機（macOS 27・Apple Silicon）で確かめた / 知られている WindowServer の振る舞いを真似る。
/// - ハードウェアの移動は、今のカーソル位置に足される（画面の端で切り詰める）
/// - イベントの位置は「作られた時点」のカーソル位置。タップが遅れると、ワープより前に作られたイベントが列に残る
/// - イベントの移動量は整数に丸められ、ワープの直後のイベントにはワープで跳ばした距離が含まれる（SDL などが補正している挙動）
/// - CGWarpMouseCursorPosition は小数を切り捨てる（実機で確認: 907.75 → 907）
private struct SimulatedWindowServer {
    var cursor: CGPoint
    var displays: [CGRect] = [display]
    /// 次のイベントの移動量に混ざるワープの距離
    private var pendingWarp = CGVector.zero
    /// 作られたがタップがまだ処理していないイベント（位置・移動量）
    var queue: [(location: CGPoint, delta: CGVector)] = []
    private(set) var warps = 0

    init(cursor: CGPoint) { self.cursor = cursor }

    mutating func hardware(_ dx: CGFloat, _ dy: CGFloat) {
        cursor = CursorMath.clamp(CGPoint(x: cursor.x + dx, y: cursor.y + dy), to: displays)
        let delta = CGVector(dx: (dx + pendingWarp.dx).rounded(), dy: (dy + pendingWarp.dy).rounded())
        pendingWarp = .zero
        queue.append((cursor, delta))
    }

    mutating func warp(_ p: CGPoint) {
        let q = CGPoint(x: p.x.rounded(.down), y: p.y.rounded(.down))
        pendingWarp.dx += q.x - cursor.x
        pendingWarp.dy += q.y - cursor.y
        cursor = q
        warps += 1
    }
}

/// v0.5.1 の追跡でタップの処理を真似る（CursorSpeedEngine の移動イベントの処理と同じ順序）。
private func drainV051(_ ws: inout SimulatedWindowServer, _ t: inout CursorBoostTracker, multiplier: Double) {
    while !ws.queue.isEmpty {
        let e = ws.queue.removeFirst()
        guard let step = t.next(cursor: ws.cursor, delta: e.delta, multiplier: multiplier, displays: ws.displays) else { continue }
        if let place = step.warp {
            ws.warp(place)
            t.placed(actual: ws.cursor)
        }
    }
}

/// 1pt ずつの入力を count 回。lag 回分のイベントをためてからタップが処理する（列に並んだワープ前のイベントが混ざる）。
private func runV051(multiplier: Double, count: Int = 100, dx: CGFloat = 1, dy: CGFloat = 0, lag: Int = 1,
                     start: CGPoint = CGPoint(x: 700, y: 500)) -> (moved: CGVector, virtual: CGVector, warps: Int) {
    var ws = SimulatedWindowServer(cursor: start)
    var t = CursorBoostTracker()
    t.observe(start)
    for i in 1...count {
        ws.hardware(dx, dy)
        if i % lag == 0 { drainV051(&ws, &t, multiplier: multiplier) }
    }
    drainV051(&ws, &t, multiplier: multiplier)
    let v = t.virtual ?? start
    return (CGVector(dx: ws.cursor.x - start.x, dy: ws.cursor.y - start.y), CGVector(dx: v.x - start.x, dy: v.y - start.y), ws.warps)
}

/// v0.5.0 の追跡（イベントの位置と移動量から「OS が動かした量」を推定していた）をそのまま再現したもの。
/// 模擬環境が実機の症状（2.0x の暴走・0.6x の停止）を再現できていることを確かめるためだけに使う。
private struct LegacyV050Tracker {
    var lastTarget: CGPoint?
    var lastRaw: CGPoint?

    mutating func next(location: CGPoint, delta: CGVector, multiplier m: Double) -> CGPoint? {
        defer { lastRaw = location }
        guard let base = lastTarget, let raw = lastRaw else {
            lastTarget = location
            return nil
        }
        let candidates = [CGVector(dx: location.x - base.x, dy: location.y - base.y), CGVector(dx: location.x - raw.x, dy: location.y - raw.y)]
        func gap(_ v: CGVector) -> CGFloat { max(abs(v.dx - delta.dx), abs(v.dy - delta.dy)) }
        let tolerance = 2 + 0.25 * max(abs(delta.dx), abs(delta.dy))
        var move = delta
        if let best = candidates.min(by: { gap($0) < gap($1) }), gap(best) <= tolerance { move = best }
        let t = CursorMath.clamp(CGPoint(x: base.x + move.dx * CGFloat(m), y: base.y + move.dy * CGFloat(m)), to: [display])
        lastTarget = t
        return t
    }
}

private func runLegacy(multiplier: Double, count: Int = 100, dx: CGFloat) -> CGFloat {
    let start = CGPoint(x: 700, y: 500)
    var ws = SimulatedWindowServer(cursor: start)
    var t = LegacyV050Tracker()
    for _ in 0..<count {
        ws.hardware(dx, 0)
        while !ws.queue.isEmpty {
            let e = ws.queue.removeFirst()
            if let p = t.next(location: e.location, delta: e.delta, multiplier: multiplier) { ws.warp(p) }
        }
    }
    return ws.cursor.x - start.x
}

@Suite("v0.5.1 カーソル加速・減速: 実機バグ（2.0x が暴走・0.6x で止まる）の根本修正")
struct V051CursorSpeedTests {
    @Test("模擬環境は v0.5.0 の症状を再現する（2.0x は数倍以上に暴走・0.6x はほぼ進まない）")
    func legacyReproducesFieldBug() {
        // 1pt ずつ 100 回の入力。正しくは 200pt / 60pt。v0.5.0 は 2.0x が画面の右端（x=1511、+811pt）まで暴走し、
        // 0.6x は 1pt しか進まなかった（模擬環境で確認した値。実機の症状と一致）
        #expect(runLegacy(multiplier: 2.0, dx: 1) > 3 * 200)
        #expect(runLegacy(multiplier: 0.6, dx: 1) < 10)
        // v0.5.1 は同じ模擬環境で正しい距離
        #expect(abs(runV051(multiplier: 2.0).moved.dx - 200) <= 1 && abs(runV051(multiplier: 0.6).moved.dx - 60) <= 1)
    }

    @Test("0.6x: 1pt ずつ 100 回 → ちょうど 60pt 進む（止まらない）", arguments: [1, 2, 3, 5])
    func slowExact(lag: Int) {
        let r = runV051(multiplier: 0.6, lag: lag)
        #expect(abs(r.virtual.dx - 60) < 1e-6 && r.virtual.dy == 0)
        #expect(abs(r.moved.dx - 60) <= 1 && r.moved.dy == 0)
    }

    @Test("2.0x: 1pt ずつ 100 回 → ちょうど 200pt（暴走しない）", arguments: [1, 2, 3, 5])
    func boostExact(lag: Int) {
        let r = runV051(multiplier: 2.0, lag: lag)
        #expect(abs(r.virtual.dx - 200) < 1e-6)
        #expect(abs(r.moved.dx - 200) <= 1)
    }

    @Test("1.5x（既定）: 1pt ずつ 100 回 → 150pt", arguments: [1, 3])
    func defaultBoostExact(lag: Int) {
        let r = runV051(multiplier: CursorSpeedRule.defaultBoost, lag: lag)
        #expect(abs(r.virtual.dx - 150) < 1e-6)
        #expect(abs(r.moved.dx - 150) <= 1)
    }

    @Test("左・上向き（ワープの切り捨てが逆に効く向き）でも同じ距離", arguments: [0.3, 0.6, 1.5, 2.0, 3.0])
    func negativeDirections(m: Double) {
        let r = runV051(multiplier: m, dx: -1, dy: -1, lag: 2)
        #expect(abs(r.virtual.dx + 100 * m) < 1e-6 && abs(r.virtual.dy + 100 * m) < 1e-6)
        #expect(abs(r.moved.dx + 100 * m) <= 1 && abs(r.moved.dy + 100 * m) <= 1)
    }

    @Test("倍率の範囲の両端と、速い動き（1 イベント 7pt）・斜め", arguments: [0.3, 0.4, 0.6, 1.5, 2.0, 2.5, 3.0])
    func largeAndDiagonal(m: Double) {
        let r = runV051(multiplier: m, count: 40, dx: 7, dy: 3, lag: 2, start: CGPoint(x: 300, y: 300))
        #expect(abs(r.virtual.dx - 280 * m) < 1e-6 && abs(r.virtual.dy - 120 * m) < 1e-6)
        #expect(abs(r.moved.dx - 280 * m) <= 1 && abs(r.moved.dy - 120 * m) <= 1)
    }

    @Test("トラックパッドのゆっくりした小数の動き（0.3pt ずつ）でも 0.6x で止まらない")
    func fractionalTrackpad() {
        let r = runV051(multiplier: 0.6, count: 200, dx: 0.3)
        #expect(abs(r.virtual.dx - 36) < 1e-6)
        #expect(abs(r.moved.dx - 36) <= 1)
    }

    @Test("減速では、すでにその位置にあるときはワープしない（毎イベントのワープを避ける）")
    func fewerWarps() {
        #expect(runV051(multiplier: 0.6).warps < 100)
        #expect(runV051(multiplier: 0.6, dx: 0.3).warps < 100)
    }

    @Test("ワープの丸め・置いた直後の手の動きは読み直した本物の位置で測るので、二度数えも取りこぼしも無い")
    func placedUsesActual() {
        var t = CursorBoostTracker()
        t.observe(CGPoint(x: 100, y: 100))
        let s = t.next(cursor: CGPoint(x: 101, y: 100), delta: CGVector(dx: 1, dy: 0), multiplier: 2, displays: [display])
        #expect(s?.warp == CGPoint(x: 102, y: 100))
        // 置いた直後に手が 1pt 動いていた（読み直した位置は 103）
        t.placed(actual: CGPoint(x: 103, y: 100))
        let s2 = t.next(cursor: CGPoint(x: 104, y: 100), delta: CGVector(dx: 3, dy: 0), multiplier: 2, displays: [display])
        // 次の手の動きは 103 → 104 の 1pt だけ（移動量 3 にはワープの距離が混ざっているが使わない）
        #expect(t.virtual == CGPoint(x: 104, y: 100) && s2?.applied == CGVector(dx: 2, dy: 0))
    }

    @Test("ほかのアプリが押下中にカーソルを跳ばしても、その距離に倍率を掛けない")
    func externalWarp() {
        var ws = SimulatedWindowServer(cursor: CGPoint(x: 200, y: 200))
        var t = CursorBoostTracker()
        t.observe(ws.cursor)
        for _ in 0..<10 { ws.hardware(1, 0) }
        drainV051(&ws, &t, multiplier: 2)
        ws.cursor = CGPoint(x: 1200, y: 800) // ほかのアプリのワープ
        ws.hardware(1, 0)
        drainV051(&ws, &t, multiplier: 2)
        #expect(ws.cursor == CGPoint(x: 1201, y: 800))
        for _ in 0..<10 { ws.hardware(1, 0) }
        drainV051(&ws, &t, multiplier: 2)
        #expect(ws.cursor == CGPoint(x: 1221, y: 800))
    }

    @Test("既定の倍率は 1.5x・範囲は 0.3〜3.0（範囲外の保存値は読み込みで収める）")
    func defaultsAndRange() throws {
        #expect(CursorSpeedRule.multiplierRange == 0.3...3.0)
        #expect(CursorSpeedRule.defaults().map(\.multiplier) == [1.5, 0.4])
        #expect(CursorSpeedRule.presets.allSatisfy { CursorSpeedRule.multiplierRange.contains($0) })
        let noMultiplier = try JSONDecoder().decode(CursorSpeedRule.self, from: Data(#"{"keyCode":61}"#.utf8))
        #expect(noMultiplier.multiplier == 1.5)
        let old = try JSONDecoder().decode(CursorSpeedRule.self, from: Data(#"{"keyCode":61,"multiplier":4,"enabled":true}"#.utf8))
        #expect(old.multiplier == 3.0)
        let tiny = try JSONDecoder().decode(CursorSpeedRule.self, from: Data(#"{"keyCode":61,"multiplier":0.2}"#.utf8))
        #expect(tiny.multiplier == 0.3)
    }
}

// MARK: - コピー・ペースト・カット・ミッションコントロール

@Suite("v0.5.1 ショートカットの操作: コピー・ペースト・カット・ミッションコントロール")
struct V051ShortcutActionTests {
    private let newActions: [ShortcutAction] = [.copy, .paste, .cut, .missionControl]

    @Test("保存形式: 往復しても同じ。値の無い操作として {\"copy\":{}} の形で書く")
    func codable() throws {
        for a in newActions {
            let data = try JSONEncoder().encode(a)
            #expect(try JSONDecoder().decode(ShortcutAction.self, from: data) == a)
        }
        let json = String(data: try JSONEncoder().encode(ShortcutAction.missionControl), encoding: .utf8)
        #expect(json == #"{"missionControl":{}}"#)
        #expect(try JSONDecoder().decode(ShortcutAction.self, from: Data(#"{"paste":{}}"#.utf8)) == .paste)
        // 既存の操作は今までどおり読める（後方互換）
        #expect(try JSONDecoder().decode(ShortcutAction.self, from: Data(#"{"showPanel":{}}"#.utf8)) == .showPanel)
        let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .cut)
        #expect(try JSONDecoder().decode(ShortcutBinding.self, from: JSONEncoder().encode(b)) == b)
    }

    @Test("種類・ラベル・アイコン・初期値")
    func labels() {
        #expect(ShortcutAction.copy.kind == .copy && ShortcutAction.paste.kind == .paste)
        #expect(ShortcutAction.cut.kind == .cut && ShortcutAction.missionControl.kind == .missionControl)
        #expect(ShortcutAction.copy.label() == "コピー（⌘C）")
        #expect(ShortcutAction.paste.label() == "ペースト（⌘V）")
        #expect(ShortcutAction.cut.label() == "カット（⌘X）")
        #expect(ShortcutAction.missionControl.label() == "ミッションコントロールを開く")
        #expect(ShortcutAction.Kind.missionControl.symbol == "rectangle.3.group" && ShortcutAction.Kind.cut.symbol == "scissors")
        for a in newActions {
            #expect(a.kind.defaultAction(snippets: [], folders: []) == a)
            #expect(!a.shortLabel().isEmpty)
        }
    }

    @Test("送るキー: コピー ⌘C・ペースト ⌘V・カット ⌘X。ミッションコントロールはキーを送らない")
    func editCombos() {
        #expect(ShortcutAction.copy.editCombo == KeyCombo(keyCode: 0x08, modifiers: KeyCombo.cmd))
        #expect(ShortcutAction.paste.editCombo == ShortcutValidator.manualPasteCombo)
        #expect(ShortcutAction.cut.editCombo == KeyCombo(keyCode: 0x07, modifiers: KeyCombo.cmd))
        #expect(ShortcutAction.missionControl.editCombo == nil)
        // 「キーを送る」の送出キー（sentCombos）には入れない（⌘V の予約の規則を変えない）
        #expect(newActions.allSatisfy { $0.sentCombos.isEmpty })
    }

    @Test("「キーを送る」からの ⌘V は今までどおり拒否する（専用のペーストだけが送れる）")
    func sendKeysStillRejectsPaste() {
        var s = AppSettings()
        let viaSendKeys = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .sendKeys(ShortcutValidator.manualPasteCombo))
        let viaPaste = ShortcutBinding(combo: KeyCombo(keyCode: 0x6B), action: .paste)
        s.bindings = [viaSendKeys, viaPaste]
        #expect(!ShortcutValidator.isRunnable(viaSendKeys, in: s))
        #expect(ShortcutValidator.isRunnable(viaPaste, in: s))
        #expect(ShortcutValidator.sendRejection(ShortcutValidator.manualPasteCombo) != nil)
    }

    @Test("自己再発火の防止: コピー・カットが送る ⌘C・⌘X をトリガーにしたルールは無効、⌘V のトリガーは予約のまま")
    func refire() {
        var s = AppSettings()
        let copy = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .copy)
        let onCmdC = ShortcutBinding(combo: KeyCombo(keyCode: 0x08, modifiers: KeyCombo.cmd), action: .showPanel)
        s.bindings = [copy, onCmdC]
        #expect(ShortcutValidator.isRunnable(copy, in: s))
        #expect(!ShortcutValidator.isRunnable(onCmdC, in: s))
        #expect(ShortcutValidator.issues(for: onCmdC, in: s).contains { $0.level == .error && $0.message.contains("コピー") })
        // 送るキーと同じトリガー（⌘X → カット）は繰り返し発火するので実行しない
        let selfCut = ShortcutBinding(combo: KeyCombo(keyCode: 0x07, modifiers: KeyCombo.cmd), action: .cut)
        s.bindings = [selfCut]
        #expect(!ShortcutValidator.isRunnable(selfCut, in: s))
        // ⌘V をトリガーにしたペーストは予約キーのエラー
        let selfPaste = ShortcutBinding(combo: ShortcutValidator.manualPasteCombo, action: .paste)
        s.bindings = [selfPaste]
        #expect(!ShortcutValidator.isRunnable(selfPaste, in: s))
        // ミッションコントロールはキーを送らないので、どのトリガーも塞がない
        let mc = ShortcutBinding(combo: KeyCombo(keyCode: 0x7E, modifiers: KeyCombo.control), action: .missionControl)
        s.bindings = [mc]
        #expect(ShortcutValidator.isRunnable(mc, in: s))
    }

    @Test("設定の書き出し: 新しい操作を使うと形式 4（v0.5.0 までの版は読まない）。使わなければ今までどおり")
    func exportFormat() throws {
        let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .missionControl)
        #expect(SettingsExport(appVersion: "0.5.1", exportedAt: Date(), bindings: [b], snippets: []).formatVersion == 4)
        #expect(SettingsExport(appVersion: "0.5.1", exportedAt: Date(),
                               bindings: [ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .showPanel)], snippets: []).formatVersion == 1)
        var s = AppSettings()
        s.bindings = [b, ShortcutBinding(combo: KeyCombo(keyCode: 0x6B), action: .paste)]
        let data = try SettingsTransfer.export(settings: s, snippets: [], appVersion: "0.5.1")
        let parsed = try SettingsTransfer.parse(data).get()
        #expect(parsed.bindings.map(\.action) == [.missionControl, .paste])
    }
}
