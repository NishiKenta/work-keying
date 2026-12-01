import CoreGraphics
import Foundation
import Testing
@testable import WorkKeyingCore

// v0.4: アプリ巡回・カーソル速度・押し方（ダブルタップ / 長押し）・アプリ別の有効範囲・被りのヒント・音声入力の汎用化と
// v0.3 → v0.4 の設定の移行。

private let fm = FileManager.default

// MARK: - アプリの巡回

@Suite("v0.4 アプリの巡回（順番の決め方）")
struct V04AppCycleTests {
    private let apps = [
        CycleApp(bundleID: "com.apple.Safari", name: "Safari"),
        CycleApp(bundleID: "com.apple.Notes", name: "メモ"),
        CycleApp(bundleID: "com.apple.Terminal", name: "ターミナル"),
    ]

    @Test("前面のアプリが一覧にあれば次へ、最後の次は先頭へ戻る")
    func nextInList() {
        #expect(AppCycler.next(count: 3, current: 0) { _ in true } == 1)
        #expect(AppCycler.next(count: 3, current: 1) { _ in true } == 2)
        #expect(AppCycler.next(count: 3, current: 2) { _ in true } == 0)
    }

    @Test("前面のアプリが一覧に無ければ 1 番目へ")
    func outsideGoesFirst() {
        #expect(AppCycler.next(count: 3, current: nil) { _ in true } == 0)
        // 1 番目が使えなければ、その次の使えるもの
        #expect(AppCycler.next(count: 3, current: nil) { $0 != 0 } == 1)
    }

    @Test("使えない（起動中のみ巡回で未起動など）アプリは飛ばす。使えるものが今のアプリだけ・1 つも無ければ nil")
    func skipsUnavailable() {
        #expect(AppCycler.next(count: 3, current: 0) { $0 == 2 } == 2)
        #expect(AppCycler.next(count: 3, current: 2) { $0 != 0 } == 1)
        #expect(AppCycler.next(count: 3, current: 1) { $0 == 1 } == nil)
        #expect(AppCycler.next(count: 3, current: nil) { _ in false } == nil)
        #expect(AppCycler.next(count: 0, current: nil) { _ in true } == nil)
    }

    @Test("8 個を何周しても順番どおりに一巡する")
    func fullLoop() {
        var cur: Int? = nil
        var seen: [Int] = []
        for _ in 0..<16 {
            cur = AppCycler.next(count: 8, current: cur) { _ in true }
            seen.append(cur!)
        }
        #expect(seen == Array(0..<8) + Array(0..<8))
    }

    @Test("前面のアプリの照合: Bundle ID（大文字小文字を区別しない）→ 場所 → 名前")
    func matchFrontmost() {
        #expect(AppCycler.index(of: FrontmostApp(bundleID: "com.apple.notes"), in: apps) == 1)
        #expect(AppCycler.index(of: FrontmostApp(bundleID: "com.example.other"), in: apps) == nil)
        #expect(AppCycler.index(of: nil, in: apps) == nil)
        let byPath = [CycleApp(bundleID: "", name: "", path: "/Applications/Foo.app"), CycleApp(bundleID: "", name: "Bar")]
        #expect(AppCycler.index(of: FrontmostApp(bundleID: "x", path: "/Applications/./Foo.app"), in: byPath) == 0)
        #expect(AppCycler.index(of: FrontmostApp(bundleID: "y", path: "/Applications/Bar.app", name: "Bar"), in: byPath) == 1)
        // Bundle ID を指定したアプリは、名前が同じでも ID が違えば一致しない
        #expect(AppCycler.index(of: FrontmostApp(bundleID: "com.fake", name: "Safari"), in: apps) == nil)
    }

    @Test("連続して押している間（1.2 秒以内・同じルール）は、前面のアプリではなく直前に切り替えた位置から進める")
    func sessionWindow() {
        let id = UUID()
        var s = CycleSession()
        #expect(s.current(bindingID: id, frontIndex: 2, now: 10) == 2)
        s.record(bindingID: id, index: 1, now: 10)
        #expect(s.current(bindingID: id, frontIndex: 0, now: 10.5) == 1)  // 前面化がまだ終わっていなくても次へ
        #expect(s.current(bindingID: id, frontIndex: 0, now: 11.3) == 0)  // 時間切れ → 前面のアプリ
        #expect(s.current(bindingID: UUID(), frontIndex: nil, now: 10.5) == nil) // 別のルール
        s.reset()
        #expect(s.current(bindingID: id, frontIndex: 2, now: 10.1) == 2)
    }

    @Test("アプリの追加は 8 個まで・同じアプリは足さない。並び替え・範囲外は無視")
    func configEditing() {
        var c = CycleAppsConfig()
        let first = c.add(apps[0]), second = c.add(apps[1])
        let dup = c.add(CycleApp(bundleID: "COM.APPLE.SAFARI", name: "Safari 2"))
        let blank = c.add(CycleApp(bundleID: "", name: ""))
        #expect(first && second && !dup && !blank)
        for i in 0..<10 { c.add(CycleApp(bundleID: "com.example.\(i)", name: "A\(i)")) }
        #expect(c.apps.count == CycleAppsConfig.maxApps)
        c.move(from: 0, to: 1)
        #expect(c.apps[0].bundleID == "com.apple.Notes" && c.apps[1].bundleID == "com.apple.Safari")
        c.move(from: 0, to: 99)
        #expect(c.apps[0].bundleID == "com.apple.Notes")
    }

    @Test("巡回のルールは 2〜8 個で実行でき、1 個以下・名前の無いアプリはエラー")
    func issues() {
        var s = AppSettings()
        let ok = ShortcutBinding(combo: KeyCombo(keyCode: 0x6B), action: .cycleApps(CycleAppsConfig(apps: apps)))
        let one = ShortcutBinding(combo: KeyCombo(keyCode: 0x71), action: .cycleApps(CycleAppsConfig(apps: [apps[0]])))
        let blank = ShortcutBinding(combo: KeyCombo(keyCode: 0x6A), action: .cycleApps(CycleAppsConfig(apps: [apps[0], CycleApp(bundleID: "", name: "")])))
        s.bindings = [ok, one, blank]
        #expect(ShortcutValidator.isRunnable(ok, in: s))
        #expect(!ShortcutValidator.isRunnable(one, in: s))
        #expect(!ShortcutValidator.isRunnable(blank, in: s))
        let nine = CycleAppsConfig(apps: (0..<9).map { CycleApp(bundleID: "com.e.\($0)", name: "\($0)") })
        #expect(ShortcutValidator.cycleIssues(nine).contains { $0.level == .error })
    }

    @Test("保存形式: 往復しても同じ。path が空なら書かない")
    func codable() throws {
        let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x6B), action: .cycleApps(CycleAppsConfig(apps: apps + [CycleApp(bundleID: "a.b", name: "X", path: "/Applications/X.app")],
                                                                                              launchIfNeeded: false, showHUD: false)))
        let data = try JSONEncoder().encode(b)
        #expect(try JSONDecoder().decode(ShortcutBinding.self, from: data) == b)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.components(separatedBy: "\"path\"").count == 2) // path があるのは 1 つだけ
        // 項目が欠けていても既定値（起動して巡回・HUD を出す）
        let partial = #"{"cycleApps":{"_0":{"apps":[{"bundleID":"com.apple.Safari"}]}}}"#
        let a = try JSONDecoder().decode(ShortcutAction.self, from: Data(partial.utf8))
        guard case .cycleApps(let c) = a else { Issue.record("not cycleApps"); return }
        #expect(c.launchIfNeeded && c.showHUD && c.apps == [CycleApp(bundleID: "com.apple.Safari", name: "")])
    }
}

// MARK: - カーソル速度

@Suite("v0.4 押している間のカーソル速度（倍率・クランプ・押下状態）")
struct V04CursorSpeedTests {
    private let main = CGRect(x: 0, y: 0, width: 1440, height: 900)
    /// 右隣のディスプレイ（上端を 200 下げて置いたもの）
    private let right = CGRect(x: 1440, y: 200, width: 1920, height: 1080)

    /// 前回置いた位置 prev から、OS が delta だけ動かした（画面の中に収めた）位置のイベントに倍率を掛ける
    private func step(_ prev: CGPoint, _ dx: CGFloat, _ dy: CGFloat, _ m: Double, _ displays: [CGRect]) -> CGPoint {
        let loc = CursorMath.clamp(CGPoint(x: prev.x + dx, y: prev.y + dy), to: displays)
        return CursorMath.target(previous: prev, location: loc, delta: CGVector(dx: dx, dy: dy), multiplier: m, displays: displays)
    }

    @Test("倍率 2.0 なら前回の位置から移動量の 2 倍だけ動かす")
    func boost() {
        #expect(step(CGPoint(x: 490, y: 404), 10, -4, 2, [main]) == CGPoint(x: 510, y: 396))
        #expect(step(CGPoint(x: 490, y: 400), 10, 0, 3, [main]) == CGPoint(x: 520, y: 400))
    }

    @Test("倍率 0.4 なら合計の移動量が 0.4 倍")
    func slow() {
        let p = step(CGPoint(x: 500, y: 395), 10, 5, 0.4, [main])
        #expect(abs(p.x - 504) < 0.0001 && abs(p.y - 397) < 0.0001)
    }

    @Test("倍率 1・不正な値（NaN・範囲外）は安全側に（1 は動かさない・範囲は 0.3〜3.0。v0.5.1）")
    func safeValues() {
        let loc = CGPoint(x: 100, y: 100)
        #expect(CursorMath.target(previous: CGPoint(x: 95, y: 95), location: loc, delta: CGVector(dx: 5, dy: 5), multiplier: 1, displays: [main]) == loc)
        #expect(CursorMath.target(previous: CGPoint(x: 95, y: 95), location: loc, delta: CGVector(dx: CGFloat.nan, dy: 5), multiplier: 2, displays: [main]) == loc)
        #expect(CursorSpeedRule.clamp(.infinity) == 1)
        #expect(CursorSpeedRule.clamp(10) == 3 && CursorSpeedRule.clamp(0) == 0.3) // v0.5.1 で 0.3〜3.0
        #expect(CursorSpeedRule(keyCode: KeyCode.rightOption, multiplier: 99).multiplier == 3)
    }

    @Test("画面の端の外には出さない（右端・下端は含めない）")
    func clampEdges() {
        #expect(step(CGPoint(x: 1415, y: 875), 20, 20, 3, [main]) == CGPoint(x: 1439, y: 899))
        #expect(step(CGPoint(x: 23, y: 22), -20, -20, 2.5, [main]) == CGPoint(x: 0, y: 0))
    }

    @Test("マルチディスプレイ: 隣のディスプレイへはそのまま移れる。すき間（どのディスプレイにも無い位置）は近いディスプレイへ寄せる")
    func multiDisplay() {
        // 左のディスプレイの右端から右へ加速 → 右のディスプレイの中
        #expect(step(CGPoint(x: 1400, y: 500), 30, 0, 2, [main, right]) == CGPoint(x: 1460, y: 500))
        // 右のディスプレイの上（y < 200）はすき間 → 右のディスプレイの上端へ
        #expect(step(CGPoint(x: 1500, y: 250), 0, -40, 2, [main, right]) == CGPoint(x: 1500, y: 200))
        // 右のディスプレイの下側から左へ加速 → 左のディスプレイの下はすき間なので、右のディスプレイの左端で止まる
        #expect(step(CGPoint(x: 1500, y: 950), -40, 0, 2, [main, right]) == CGPoint(x: 1440, y: 950))
        // 左のディスプレイの下のすき間（x < 1440, y >= 900）→ 左のディスプレイの下端へ
        let d = CursorMath.clamp(CGPoint(x: 700, y: 1000), to: [main, right])
        #expect(d == CGPoint(x: 700, y: 899))
        // 負の座標にあるディスプレイ（左に置いたもの）
        let left = CGRect(x: -1280, y: 0, width: 1280, height: 800)
        #expect(CursorMath.clamp(CGPoint(x: -1500, y: 10), to: [main, left]) == CGPoint(x: -1280, y: 10))
        // ディスプレイの情報が無ければそのまま
        #expect(CursorMath.clamp(CGPoint(x: -5, y: -5), to: []) == CGPoint(x: -5, y: -5))
    }

    @Test("押下状態: 最後に押したキーのルールが効く。離す・リセット・取りこぼしの補正で通常の速さに戻る")
    func state() {
        let boost = CursorSpeedRule(enabled: true, keyCode: KeyCode.rightOption, multiplier: 2)
        let slow = CursorSpeedRule(enabled: true, keyCode: KeyCode.rightShift, multiplier: 0.4)
        let off = CursorSpeedRule(enabled: false, keyCode: KeyCode.keypad0, multiplier: 3)
        let rules = [boost, slow, off]
        var s = CursorSpeedState()
        #expect(s.activeRule(in: rules) == nil)
        s.modifier(KeyCode.rightOption, isDown: true)
        #expect(s.activeRule(in: rules) == boost)
        s.modifier(KeyCode.rightShift, isDown: true)
        #expect(s.activeRule(in: rules) == slow)
        s.modifier(KeyCode.rightShift, isDown: false)
        #expect(s.activeRule(in: rules) == boost)
        s.keyDown(KeyCode.keypad0) // 無効のルールのキーは効かない
        #expect(s.activeRule(in: rules) == boost)
        // key-up を取りこぼした（実際には右⌥ も離されていた）→ 補正で外れる
        s.reconcile { $0 == KeyCode.keypad0 }
        #expect(s.activeRule(in: rules) == nil)
        s.keyDown(KeyCode.rightOption)
        s.reset()
        #expect(s.activeRule(in: rules) == nil && s.pressed.isEmpty)
    }

    @Test("初期設定はどれも OFF（右⌥ ×2.0・右⇧ ×0.4）。タップを入れるのは有効なルールがあるときだけ")
    func defaults() {
        let s = AppSettings()
        #expect(s.cursorSpeedRules.count == 2 && s.cursorSpeedRules.allSatisfy { !$0.enabled })
        #expect(!s.cursorSpeedActive)
        var t = s
        t.cursorSpeedRules[0].enabled = true
        #expect(t.cursorSpeedActive)
        #expect(CursorSpeedRule(keyCode: KeyCode.rightOption, multiplier: 2).isModifierKey)
        #expect(!CursorSpeedRule(keyCode: KeyCode.keypad0, multiplier: 2).isModifierKey)
    }

    @Test("validated(): 倍率を範囲内に、件数は 4 件までに")
    func validated() {
        var s = AppSettings()
        s.cursorSpeedRules = (0..<6).map { _ in CursorSpeedRule(enabled: true, keyCode: KeyCode.rightOption, multiplier: 2) }
        s.cursorSpeedRules[0].multiplier = 50
        let v = s.validated()
        #expect(v.cursorSpeedRules.count == CursorSpeedRule.maxRules)
        #expect(v.cursorSpeedRules[0].multiplier == 3)
    }

    @Test("保存形式: 往復しても同じ。読み込み時も倍率を範囲内にする")
    func codable() throws {
        let r = CursorSpeedRule(enabled: true, keyCode: KeyCode.keypadEnter, multiplier: 0.6)
        #expect(try JSONDecoder().decode(CursorSpeedRule.self, from: JSONEncoder().encode(r)) == r)
        let raw = #"{"keyCode":61,"multiplier":12}"#
        let d = try JSONDecoder().decode(CursorSpeedRule.self, from: Data(raw.utf8))
        #expect(d.multiplier == 3 && !d.enabled && d.keyCode == KeyCode.rightOption)
        #expect(r.multiplierLabel == "×0.6" && CursorSpeedRule(keyCode: 0x3D, multiplier: 2).multiplierLabel == "×2.0")
    }
}

// MARK: - 押し方（単押し / ダブルタップ / 長押し）

@Suite("v0.4 押し方の状態機械（ダブルタップ・長押し）")
struct V04TriggerGestureTests {
    let id = UUID()

    @Test("単押し: 押したら発動、離したら離す（v0.3 までと同じ）")
    func single() {
        var m = TriggerGestureMachine()
        #expect(m.press(id, style: .single, now: 0) == [.fire])
        #expect(m.deadline(id, style: .single) == nil)
        #expect(m.release(id, style: .single, now: 0.1) == [.release])
        #expect(m.release(id, style: .single, now: 0.2) == []) // 2回目の離すは無視
    }

    @Test("ダブルタップ: 間隔内の2回目で発動。1回目だけなら時間切れで前面のアプリへ送り直す")
    func doubleTap() {
        var m = TriggerGestureMachine()
        #expect(m.press(id, style: .doubleTap, now: 1.0) == [])
        #expect(m.release(id, style: .doubleTap, now: 1.05) == [])
        #expect(m.deadline(id, style: .doubleTap) == 1.0 + TriggerTiming.doubleTapInterval)
        #expect(m.press(id, style: .doubleTap, now: 1.2) == [.fire])
        #expect(m.deadline(id, style: .doubleTap) == nil)
        #expect(m.release(id, style: .doubleTap, now: 1.4) == [.release]) // ホールド式の音声入力を離す

        // 1回だけ → 時間切れ前は何もしない、時間切れで送り直す
        #expect(m.press(id, style: .doubleTap, now: 5.0) == [])
        #expect(m.expire(id, style: .doubleTap, now: 5.1) == [])
        #expect(m.expire(id, style: .doubleTap, now: 5.0 + TriggerTiming.doubleTapInterval) == [.passThrough(origin: 0)])
        #expect(m.deadline(id, style: .doubleTap) == nil)
        // 間隔を過ぎた2回目は、新しい1回目として待つ
        #expect(m.press(id, style: .doubleTap, now: 9.0) == [])
        #expect(m.press(id, style: .doubleTap, now: 9.5) == [.passThrough(origin: 0)]) // 期限切れの1回目は先に送り直す
        #expect(m.press(id, style: .doubleTap, now: 9.6) == [.fire])
    }

    @Test("長押し: 0.35 秒たったら発動し、離したら離す。その前に離したら送り直す")
    func longPress() {
        var m = TriggerGestureMachine()
        #expect(m.press(id, style: .longPress, now: 2.0) == [])
        #expect(m.deadline(id, style: .longPress) == 2.0 + TriggerTiming.longPressDuration)
        #expect(m.expire(id, style: .longPress, now: 2.2) == [])
        #expect(m.expire(id, style: .longPress, now: 2.0 + TriggerTiming.longPressDuration) == [.fire])
        #expect(m.deadline(id, style: .longPress) == nil) // 発動後は待たない
        #expect(m.release(id, style: .longPress, now: 3.0) == [.release])
        // 短く押した
        #expect(m.press(id, style: .longPress, now: 4.0) == [])
        #expect(m.release(id, style: .longPress, now: 4.1) == [.passThrough(origin: 0)])
        #expect(m.expire(id, style: .longPress, now: 5.0) == []) // 離した後は発動しない
    }

    @Test("ルールごとに独立。リセットで待っている判定を捨てる")
    func independentAndReset() {
        var m = TriggerGestureMachine()
        let other = UUID()
        #expect(m.press(id, style: .doubleTap, now: 0) == [])
        #expect(m.press(other, style: .doubleTap, now: 0.1) == []) // 別のルールの1回目
        #expect(m.press(id, style: .doubleTap, now: 0.2) == [.fire])
        m.reset(other)
        #expect(m.deadline(other, style: .doubleTap) == nil)
        #expect(m.press(other, style: .longPress, now: 1) == [])
        m.resetAll()
        #expect(m.release(other, style: .longPress, now: 1.1) == [])
    }

    @Test("押し方は保存し、単押し・すべてのアプリなら v0.3 と同じ形（項目を書かない）")
    func codable() throws {
        let plain = ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.space, modifiers: KeyCombo.option), action: .showPanel)
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(plain)) as? [String: Any])
        #expect(Set(json.keys) == ["id", "combo", "action", "enabled"])
        #expect(!plain.usesV04Features)
        let fancy = ShortcutBinding(combo: plain.combo, action: .showPanel, trigger: .doubleTap,
                                    scope: AppScope(mode: .exclude, apps: [ScopedApp(bundleID: "com.anthropic.claudefordesktop", name: "Claude")]))
        #expect(fancy.usesV04Features)
        #expect(try JSONDecoder().decode(ShortcutBinding.self, from: JSONEncoder().encode(fancy)) == fancy)
    }
}

// MARK: - アプリ別の有効範囲・被りのヒント

@Suite("v0.4 アプリ別の有効範囲と、他アプリ・macOS 標準との被り")
struct V04ScopeAndConflictTests {
    private let claude = ScopedApp(bundleID: "com.anthropic.claudefordesktop", name: "Claude")

    @Test("すべて / 除外 / 指定アプリだけ の判定（Bundle ID は大文字小文字を区別しない）")
    func allows() {
        #expect(AppScope.all.allows(frontmostBundleID: "x"))
        let ex = AppScope(mode: .exclude, apps: [claude])
        #expect(!ex.allows(frontmostBundleID: "com.anthropic.ClaudeForDesktop"))
        #expect(ex.allows(frontmostBundleID: "com.apple.Safari"))
        #expect(ex.allows(frontmostBundleID: nil))
        let only = AppScope(mode: .only, apps: [claude])
        #expect(only.allows(frontmostBundleID: "com.anthropic.claudefordesktop"))
        #expect(!only.allows(frontmostBundleID: "com.apple.Safari"))
        #expect(!only.allows(frontmostBundleID: nil))
        #expect(!AppScope(mode: .only).allows(frontmostBundleID: "any"))
        #expect(AppScope(mode: .exclude).allows(frontmostBundleID: "any"))
        let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .showPanel, scope: ex)
        #expect(!b.isActive(frontmostBundleID: claude.bundleID) && b.isActive(frontmostBundleID: "com.apple.Notes"))
    }

    @Test("一覧の短い説明")
    func summary() {
        #expect(AppScope.all.summary == nil)
        #expect(AppScope(mode: .exclude, apps: [claude]).summary == "Claude では無効")
        #expect(AppScope(mode: .only, apps: [claude, ScopedApp(bundleID: "a", name: "A"), ScopedApp(bundleID: "b", name: "B")]).summary == "Claude・A ほか だけ")
        #expect(AppScope(mode: .only).summary == "対象アプリ未指定")
    }

    @Test("指定アプリだけで、アプリが未指定ならエラー（実行しない）。除外のアプリ未指定はヒントだけ")
    func scopeIssues() {
        var s = AppSettings()
        let only = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .showPanel, scope: AppScope(mode: .only))
        let ex = ShortcutBinding(combo: KeyCombo(keyCode: 0x6B), action: .showPanel, scope: AppScope(mode: .exclude))
        s.bindings = [only, ex]
        #expect(!ShortcutValidator.isRunnable(only, in: s))
        #expect(ShortcutValidator.isRunnable(ex, in: s))
        #expect(ShortcutValidator.issues(for: ex, in: s).contains { $0.level == .info })
    }

    @Test("単押しの ⌥Space は「被る可能性」のヒント（エラーにはしない）。ダブルタップ・長押しなら出さない")
    func optionSpaceHint() {
        var s = AppSettings()
        let single = s.bindings[0]
        #expect(single.combo == KeyCombo(keyCode: KeyCode.space, modifiers: KeyCombo.option))
        let issues = ShortcutValidator.issues(for: single, in: s)
        #expect(issues.contains { $0.level == .info && $0.message.contains("Claude Desktop") && $0.message.contains("別のキー") })
        #expect(ShortcutValidator.isRunnable(single, in: s))
        s.bindings[0].trigger = .doubleTap
        #expect(!ShortcutValidator.issues(for: s.bindings[0], in: s).contains { $0.level == .info })
        s.bindings[0].trigger = .longPress
        #expect(!ShortcutValidator.issues(for: s.bindings[0], in: s).contains { $0.level == .info })
    }

    @Test("macOS 標準（⌘C・⌘Tab・⌘Space・⌃Space など）は「被ります」、関係ないキーは何も出さない")
    func systemHints() {
        let c = ConflictHints.hint(for: KeyCombo(keyCode: 0x08, modifiers: KeyCombo.cmd))
        #expect(c?.isSystem == true)
        #expect(ConflictHints.message(for: KeyCombo(keyCode: 0x30, modifiers: KeyCombo.cmd))?.contains("被ります") == true)
        #expect(ConflictHints.hint(for: KeyCombo(keyCode: KeyCode.space, modifiers: KeyCombo.cmd)) != nil)
        #expect(ConflictHints.hint(for: KeyCombo(keyCode: KeyCode.space, modifiers: KeyCombo.control)) != nil)
        #expect(ConflictHints.message(for: KeyCombo(keyCode: 0x69)) == nil) // F13
        #expect(ConflictHints.message(for: KeyCombo(keyCode: KeyCode.keypad1, modifiers: KeyCombo.shift)) == nil)
    }

    @Test("macOS がホットキーの登録を拒否したときの説明は、原因と「キーを変更」を示す")
    func registrationFailure() {
        #expect(ConflictHints.registrationFailureMessage(status: -9878).contains("専用で登録"))
        #expect(ConflictHints.registrationFailureMessage(status: -9879).contains("使えません"))
        let other = ConflictHints.registrationFailureMessage(status: -50)
        #expect(other.contains("-50") && other.contains("キーを変更"))
    }

    @Test("メニューバー: 一時停止 > 素通し > 録音中 の順")
    func menuBar() {
        #expect(MenuBarState.resolve(paused: false, holdingVoiceKey: false, passThrough: true) == .passThrough)
        #expect(MenuBarState.resolve(paused: true, holdingVoiceKey: true, passThrough: true) == .paused)
        #expect(MenuBarState.resolve(paused: false, holdingVoiceKey: true) == .recording)
        #expect(MenuBarState.passThrough.symbolName != MenuBarState.normal.symbolName)
        #expect(MenuBarState.passThrough.accessibilityLabel.contains("素通し"))
    }
}

// MARK: - 音声入力の汎用化と v0.3 → v0.4 の移行

@Suite("v0.4 音声入力の汎用化（Typeless・Aqua Voice・Superwhisper・macOS 標準・任意）と設定の移行")
struct V04VoiceAndMigrationTests {
    @Test("アプリごとの既定: Typeless・Aqua Voice は Fn ホールド、Superwhisper は ⌥Space トグル、macOS は Control 2回")
    func defaults() {
        #expect(VoiceApp.typeless.defaultConfig.method == .hold && VoiceApp.typeless.defaultConfig.key == .fnKey)
        #expect(VoiceApp.typeless.defaultConfig.appName == "Typeless" && VoiceApp.typeless.defaultConfig.app == .typeless)
        #expect(VoiceApp.aquaVoice.defaultConfig.appName == "Aqua Voice")
        #expect(VoiceApp.superwhisper.defaultConfig.key == KeyCombo(keyCode: KeyCode.space, modifiers: KeyCombo.option))
        #expect(VoiceApp.macOS.defaultConfig.method == .systemDictation)
        #expect(VoiceApp.custom.defaultConfig.appName.isEmpty)
        for a in VoiceApp.allCases { #expect(a.defaultConfig.app == a) }
        // プリセットに Typeless・Superwhisper が入り、すべての呼び出し方を含む
        let apps = Set(VoiceInputConfig.presets.map(\.config.app))
        #expect(apps.isSuperset(of: [.typeless, .aquaVoice, .superwhisper, .macOS, .custom]))
        #expect(Set(VoiceInputConfig.presets.map(\.id)).count == VoiceInputConfig.presets.count)
    }

    @Test("v0.3 の音声入力（app の項目なし）は、アプリ名・呼び出し方から種類を推定する")
    func inferOnDecode() throws {
        func decode(_ json: String) throws -> VoiceInputConfig { try JSONDecoder().decode(VoiceInputConfig.self, from: Data(json.utf8)) }
        #expect(try decode(#"{"appName":"Aqua Voice","method":"hold"}"#).app == .aquaVoice)
        #expect(try decode(#"{"appName":"","method":"systemDictation"}"#).app == .macOS)
        #expect(try decode(#"{"appName":"superwhisper","method":"tap"}"#).app == .superwhisper)
        #expect(try decode(#"{"appName":"Typeless","method":"hold"}"#).app == .typeless)
        #expect(try decode(#"{"appName":"My Dictation","method":"tap"}"#).app == .custom)
        #expect(try decode(#"{"appName":"","bundleID":"com.example.typeless-mac","method":"tap"}"#).app == .typeless)
        #expect(try decode("{}").app == .aquaVoice) // 項目が無ければ v0.3 の既定（Aqua Voice）のまま
        // 保存した種類は推定より優先
        #expect(try decode(#"{"appName":"Aqua Voice","method":"hold","app":"custom"}"#).app == .custom)
    }

    /// v0.3.0 が保存した形の settings.json（version 3）
    private func v03JSON() throws -> Data {
        let obj: [String: Any] = [
            "version": 3,
            "bindings": [
                ["id": UUID().uuidString, "combo": ["keyCode": 0x31, "modifiers": 2048], "action": ["showPanel": [String: Any]()], "enabled": true],
                ["id": UUID().uuidString, "combo": ["keyCode": 0x53, "modifiers": 512],
                 "action": ["voiceInput": ["_0": ["appName": "Aqua Voice", "bundleID": "", "method": "hold",
                                                  "key": ["keyCode": 0x3F, "modifiers": 0], "launchIfNeeded": true]]], "enabled": true],
                ["id": UUID().uuidString, "combo": ["keyCode": 0x69, "modifiers": 0],
                 "action": ["voiceInput": ["_0": ["appName": "", "bundleID": "", "method": "systemDictation",
                                                  "key": ["keyCode": 0x3F, "modifiers": 0], "launchIfNeeded": false]]], "enabled": true],
                ["id": UUID().uuidString, "combo": ["keyCode": 0x6B, "modifiers": 0],
                 "action": ["activateApp": ["bundleID": "com.apple.Safari", "name": "Safari"]], "enabled": false],
            ],
            "commandKanaSwitch": true, "historyLimit": 400, "excludedBundleIDs": ["com.example.vault"],
            "dictationTrigger": ["doubleControl": [String: Any]()], "saveImages": true, "urlSchemeApprovals": [Any](),
            "onboardingCompleted": true, "showsHUD": false,
        ]
        return try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
    }

    @Test("v0.3 の設定は、移行前のファイルを複製してから v0.4 の形式で保存する。既存の値・ルールは変えない")
    func migratesFromV03() throws {
        let root = tempDir("wk-v04-migrate")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        let raw = try v03JSON()
        try raw.write(to: store.paths.settings)
        let st = StartupState.resolve(settings: store.loadSettings(), history: store.loadHistory(), snippets: store.loadSnippets())
        #expect(st.settingsMigratedFrom == 3)
        #expect(st.saveSettingsNow && st.settingsWritable && !st.settingsFromNewerVersion)
        #expect(st.settings.version == AppSettings.currentVersion) // v0.5 では 5（v0.3 → 最新へ一度に移行）
        // 既存の値はそのまま
        #expect(st.settings.commandKanaSwitch && st.settings.historyLimit == 400 && !st.settings.showsHUD && st.settings.onboardingCompleted)
        #expect(st.settings.excludedBundleIDs == ["com.example.vault"])
        #expect(st.settings.bindings.count == 4 && !st.settings.bindings[3].enabled)
        // 新しい項目は既定値（単押し・すべてのアプリ・カーソル速度は OFF）
        #expect(st.settings.bindings.allSatisfy { $0.trigger == .single && $0.scope.isAll })
        #expect(!st.settings.cursorSpeedActive && st.settings.cursorSpeedRules.count == 2)
        // 音声入力アプリの種類を推定（Aqua Voice・macOS 標準）。送るキー・呼び出し方は変えない
        guard case .voiceInput(let aqua) = st.settings.bindings[1].action, case .voiceInput(let mac) = st.settings.bindings[2].action else {
            Issue.record("voiceInput が読めない"); return
        }
        #expect(aqua.app == .aquaVoice && aqua.method == .hold && aqua.key == .fnKey && aqua.appName == "Aqua Voice")
        #expect(mac.app == .macOS && mac.method == .systemDictation)
        // 実行できるかも v0.3 と同じ
        #expect(st.settings.bindings.prefix(3).allSatisfy { ShortcutValidator.isRunnable($0, in: st.settings) })
        // 起動時と同じ順序: 複製 → 保存。2 回目は移行しない
        let backup = try #require(store.backupFile(DataPaths.settingsName, label: "v3"))
        #expect(backup.hasPrefix("settings.json.backup-v3-"))
        #expect(store.saveSettings(st.settings))
        #expect(try Data(contentsOf: root.appendingPathComponent(backup)) == raw)
        let again = StartupState.resolve(settings: store.loadSettings(), history: store.loadHistory(), snippets: store.loadSnippets())
        #expect(again.settingsMigratedFrom == nil && !again.saveSettingsNow)
        #expect(again.settings == st.settings)
    }

    @Test("v0.3 から見ると v0.4 の設定は新しい版（上書きされない）。v0.4 より新しい版の設定も上書きしない")
    func newerVersionGuard() throws {
        #expect(AppSettings.currentVersion >= 4) // v0.5 で 5
        var s = AppSettings()
        s.version = AppSettings.currentVersion + 1
        let data = try JSONEncoder().encode(s)
        let loaded = try JSONDecoder().decode(AppSettings.self, from: data)
        let st = StartupState.resolve(settings: .loaded(loaded), history: .missing, snippets: .missing)
        #expect(st.settingsFromNewerVersion && !st.settingsWritable)
    }
}

// MARK: - 設定の書き出し・読み込み（v0.4 の項目）

@Suite("v0.4 設定の書き出し・読み込み")
struct V04TransferTests {
    @Test("v0.4 の項目を使っていなければ形式 1（v0.3 でも読める）、使っていれば形式 2")
    func formatVersion() throws {
        var s = AppSettings()
        let v1 = try SettingsTransfer.export(settings: s, snippets: [], appVersion: "0.4.0")
        #expect(try SettingsTransfer.parse(v1).get().formatVersion == 1)
        s.bindings[0].trigger = .doubleTap
        let v2 = try SettingsTransfer.export(settings: s, snippets: [], appVersion: "0.4.0")
        let parsed = try SettingsTransfer.parse(v2).get()
        #expect(parsed.formatVersion == 2 && parsed.bindings[0].trigger == .doubleTap)
    }

    @Test("巡回するアプリの場所（ユーザー名を含みうる）は書き出さず、読み込みでも取り込まない")
    func cyclePaths() throws {
        var s = AppSettings()
        let cfg = CycleAppsConfig(apps: [CycleApp(bundleID: "com.apple.Safari", name: "Safari", path: "/Applications/Safari.app"),
                                         CycleApp(bundleID: "com.apple.Notes", name: "Notes", path: "/System/Applications/Notes.app")])
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: 0x6B), action: .cycleApps(cfg)))
        let data = try SettingsTransfer.export(settings: s, snippets: [], appVersion: "0.4.0")
        #expect(!String(decoding: data, as: UTF8.self).contains("/Applications"))
        // 手で作ったファイルに場所があっても取り込まない
        var e = try SettingsTransfer.parse(data).get()
        e.bindings[1].action = .cycleApps(cfg)
        let plan = SettingsTransfer.plan(e, current: AppSettings(), currentSnippets: [], mode: .replace)
        guard case .cycleApps(let imported) = plan.bindings[1].action else { Issue.record("not cycle"); return }
        #expect(imported.apps.allSatisfy { $0.path.isEmpty })
        #expect(plan.report.clearedAppPaths == 2)
    }

    @Test("巡回のアプリ・範囲のアプリが多すぎる・長すぎるファイルは読まない")
    func limits() throws {
        var e = SettingsExport(appVersion: "0.4.0", exportedAt: Date(), bindings: [], snippets: [])
        e.bindings = [ShortcutBinding(combo: KeyCombo(keyCode: 0x6B),
                                      action: .cycleApps(CycleAppsConfig(apps: (0..<9).map { CycleApp(bundleID: "a.\($0)", name: "\($0)") })))]
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        #expect(throws: Never.self) { _ = try enc.encode(e) }
        if case .failure(.fieldTooLong) = SettingsTransfer.parse(try enc.encode(e)) {} else { Issue.record("9 個の巡回を読んだ") }
        e.bindings = [ShortcutBinding(combo: KeyCombo(keyCode: 0x6B), action: .showPanel,
                                      scope: AppScope(mode: .exclude, apps: [ScopedApp(bundleID: String(repeating: "x", count: 2000), name: "")]))]
        if case .failure(.fieldTooLong) = SettingsTransfer.parse(try enc.encode(e)) {} else { Issue.record("長い Bundle ID を読んだ") }
    }

    @Test("テンプレート（サンプル）の巡回は 2 個以上のアプリで、すぐ実行できる")
    func sampleTemplates() {
        var s = AppSettings()
        for t in ShortcutTemplate.all { _ = ShortcutTemplate.append(t.make(), to: &s.bindings) }
        let cycles = s.bindings.filter { if case .cycleApps = $0.action { return true } else { return false } }
        #expect(cycles.count == 1)
        #expect(cycles.allSatisfy { ShortcutValidator.isRunnable($0, in: s) })
        #expect(ShortcutAction.Kind.allCases.contains(.cycleApps))
    }
}
