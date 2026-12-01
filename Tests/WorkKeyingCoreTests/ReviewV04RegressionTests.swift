import CoreGraphics
import Foundation
import Testing
@testable import WorkKeyingCore

// v0.4.0 独立レビュー（重大2・中7・軽微3）の回帰テスト。アプリ側（Carbon・イベントタップ・前面化）の判断は Core に出し、ここで確かめる。

@Suite("v0.4 R 重大1: ダブルタップ・長押しは Carbon に登録せず、押下を止めて1回だけ送り直す。単押しは排他で登録する")
struct ReviewV04Critical1Tests {
    private let opt = KeyCombo(keyCode: KeyCode.space, modifiers: KeyCombo.option)

    @Test("イベントタップで扱うのはダブルタップ・長押しだけ（単押しは Carbon）")
    func whichPath() {
        #expect(!ShortcutBinding(combo: opt, action: .showPanel).usesEventTap)
        #expect(ShortcutBinding(combo: opt, action: .showPanel, trigger: .doubleTap).usesEventTap)
        #expect(ShortcutBinding(combo: opt, action: .showPanel, trigger: .longPress).usesEventTap)
    }

    @Test("押したキーは修飾キーまで完全一致したルールだけに合う（⌥Space のルールは Space・⇧⌥Space では動かない）")
    func exactMatch() {
        let rule = ShortcutBinding(combo: opt, action: .showPanel, trigger: .doubleTap)
        let single = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .showPanel)
        let rules = [rule, single]
        #expect(GestureRuleMatcher.match(keyCode: KeyCode.space, modifiers: KeyCombo.option, frontmostBundleID: nil, rules: rules) == rule)
        #expect(GestureRuleMatcher.match(keyCode: KeyCode.space, modifiers: 0, frontmostBundleID: nil, rules: rules) == nil)
        #expect(GestureRuleMatcher.match(keyCode: KeyCode.space, modifiers: KeyCombo.option | KeyCombo.shift, frontmostBundleID: nil, rules: rules) == nil)
        // 単押しのルールはタップでは扱わない
        #expect(GestureRuleMatcher.match(keyCode: 0x69, modifiers: 0, frontmostBundleID: nil, rules: rules) == nil)
    }

    @Test("CGEventFlags の生の値から ⌘⇧⌥⌃ だけを取り出す（Fn・テンキー・Caps Lock は無視）")
    func flags() {
        #expect(KeyEventFlags.carbonModifiers(cgFlags: 0x0008_0000) == KeyCombo.option)
        #expect(KeyEventFlags.carbonModifiers(cgFlags: 0x0010_0000 | 0x0002_0000) == KeyCombo.cmd | KeyCombo.shift)
        #expect(KeyEventFlags.carbonModifiers(cgFlags: 0x0004_0000 | 0x0080_0000 | 0x0020_0000 | 0x0001_0000) == KeyCombo.control)
        #expect(KeyEventFlags.carbonModifiers(cgFlags: 0) == 0)
    }

    @Test("止めた押下は1回だけ取り込み、繰り返し（押しっぱなし）と、その離脱を止める。ほかのキーは通す")
    func captureOnce() {
        var c = KeyCaptureState<String>()
        guard case .captured("rule") = c.keyDown(0x31, enabled: true, match: { "rule" }) else { Issue.record("not captured"); return }
        guard case .swallow = c.keyDown(0x31, enabled: true, match: { "rule" }) else { Issue.record("repeat passed"); return }
        guard case .pass = c.keyDown(0x00, enabled: true, match: { nil }) else { Issue.record("other key swallowed"); return }
        guard case .pass = c.keyUp(0x00) else { Issue.record("other up swallowed"); return }
        guard case .released("rule") = c.keyUp(0x31) else { Issue.record("up not released"); return }
        guard case .pass = c.keyUp(0x31) else { Issue.record("second up swallowed"); return }
        #expect(c.isEmpty)
    }

    @Test("単押しは排他で登録する。失敗したら原因を出す（共有には切り替えない。第2回レビュー 中1）")
    func registrationResult() {
        #expect(ConflictHints.registrationFailure(status: 0) == nil)
        let exists = ConflictHints.registrationFailure(status: -9878)
        #expect(exists?.contains("専用で登録") == true && exists?.contains("キーを変更") == true)
        #expect(ConflictHints.registrationFailure(status: -9879)?.contains("使えません") == true)
    }
}

@Suite("v0.4 R 重大2: 単押しの送り直しは、押したときの前面のアプリへだけ")
struct ReviewV04Critical2Tests {
    let id = UUID()

    @Test("送り直しには、1回目を押したときの前面のアプリ（プロセス ID）を付ける")
    func originIsFirstPress() {
        var m = TriggerGestureMachine()
        #expect(m.press(id, style: .doubleTap, now: 1, origin: 100) == [])
        #expect(m.expire(id, style: .doubleTap, now: 1.4) == [.passThrough(origin: 100)])
        #expect(m.press(id, style: .longPress, now: 2, origin: 200) == [])
        #expect(m.release(id, style: .longPress, now: 2.1) == [.passThrough(origin: 200)])
    }

    @Test("送るときの前面のアプリが違う・分からない・押したときが不明なら送らない")
    func policy() {
        #expect(PassThroughPolicy.shouldResend(origin: 100, currentFront: 100))
        #expect(!PassThroughPolicy.shouldResend(origin: 100, currentFront: 200))
        #expect(!PassThroughPolicy.shouldResend(origin: 100, currentFront: nil))
        #expect(!PassThroughPolicy.shouldResend(origin: 0, currentFront: 0))
    }
}

@Suite("v0.4 R 中1・中2: 取り込めないときはキーを止めない。止めた押下の離脱だけを止める")
struct ReviewV04CaptureTests {
    @Test("取り込みを止めている間（素通し・記録・一時停止・権限なし）は新しい押下を通す。既に止めた押下の離脱は止める")
    func disabledPasses() {
        var c = KeyCaptureState<Int>()
        guard case .pass = c.keyDown(0x31, enabled: false, match: { 1 }) else { Issue.record("captured while disabled"); return }
        guard case .pass = c.keyUp(0x31) else { Issue.record("up swallowed"); return }
        guard case .captured = c.keyDown(0x31, enabled: true, match: { 1 }) else { Issue.record("not captured"); return }
        // ここで素通しにした（enabled = false）。繰り返しは止め、離脱も止める（離脱だけが前面のアプリに届かないように）
        guard case .swallow = c.keyDown(0x31, enabled: false, match: { 1 }) else { Issue.record("repeat passed"); return }
        guard case .released(1) = c.keyUp(0x31) else { Issue.record("up passed"); return }
    }

    @Test("タップが無効化されたら、止めていた押下を捨てて返す（押していた扱いのルールを離す）")
    func resetReturnsHeld() {
        var c = KeyCaptureState<Int>()
        _ = c.keyDown(1, enabled: true, match: { 10 })
        _ = c.keyDown(2, enabled: true, match: { 20 })
        #expect(Set(c.reset()) == [10, 20])
        #expect(c.isEmpty)
        guard case .pass = c.keyUp(1) else { Issue.record("up after reset swallowed"); return }
    }
}

@Suite("v0.4 R 中3: 判定は押した・離した時刻で確定する（タイマーの遅れで入力を失わない）")
struct ReviewV04TimingTests {
    let id = UUID()

    @Test("302ms 間隔の2回の押下: タイマーより先に2回目が来ても、1回目を上書きせず送り直し、2回目は新しい1回目として待つ")
    func doubleTapLateTimer() {
        var m = TriggerGestureMachine()
        #expect(m.press(id, style: .doubleTap, now: 10.000, origin: 1) == [])
        #expect(m.press(id, style: .doubleTap, now: 10.302, origin: 1) == [.passThrough(origin: 1)])
        #expect(m.expire(id, style: .doubleTap, now: 10.7) == [.passThrough(origin: 1)]) // 2回目も送り直す（合計2回）
    }

    @Test("352ms の長押しをタイマーより先に離したら、単押しとして送り直さず長押しとして発動する")
    func longPressLateTimer() {
        var m = TriggerGestureMachine()
        #expect(m.press(id, style: .longPress, now: 5.000, origin: 1) == [])
        #expect(m.release(id, style: .longPress, now: 5.352) == [.fire, .release])
        #expect(m.expire(id, style: .longPress, now: 5.4) == [])
    }

    @Test("ちょうど間隔内（300ms）の2回目は発動")
    func boundary() {
        var m = TriggerGestureMachine()
        _ = m.press(id, style: .doubleTap, now: 0, origin: 1)
        #expect(m.press(id, style: .doubleTap, now: TriggerTiming.doubleTapInterval, origin: 1) == [.fire])
    }
}

@Suite("v0.4 R 中4: カーソル速度のキーは、修飾キーなしの押下だけを止める。素通し・記録の間は止めない")
struct ReviewV04CursorCaptureTests {
    private let space = CursorSpeedRule(enabled: true, keyCode: KeyCode.space, multiplier: 2)
    private let rightOpt = CursorSpeedRule(enabled: true, keyCode: KeyCode.rightOption, multiplier: 2)

    @Test("Space のルールでも ⌥Space・⇧Space は止めない。修飾キーなしの Space だけ止める")
    func modifiedPasses() {
        let rules = [space, rightOpt]
        #expect(CursorKeyCapture.shouldCapture(keyCode: KeyCode.space, modifiers: 0, rules: rules, keyCapture: true))
        #expect(!CursorKeyCapture.shouldCapture(keyCode: KeyCode.space, modifiers: KeyCombo.option, rules: rules, keyCapture: true))
        #expect(!CursorKeyCapture.shouldCapture(keyCode: KeyCode.space, modifiers: KeyCombo.shift, rules: rules, keyCapture: true))
    }

    @Test("素通し・キーの記録の間は止めない。無効のルール・修飾キーのルールは押下を止めない")
    func disabled() {
        #expect(!CursorKeyCapture.shouldCapture(keyCode: KeyCode.space, modifiers: 0, rules: [space], keyCapture: false))
        var off = space
        off.enabled = false
        #expect(!CursorKeyCapture.shouldCapture(keyCode: KeyCode.space, modifiers: 0, rules: [off], keyCapture: true))
        #expect(!CursorKeyCapture.shouldCapture(keyCode: KeyCode.rightOption, modifiers: 0, rules: [rightOpt], keyCapture: true))
    }
}

@Suite("v0.4 R 中5: カーソル減速で画面の端から逆向きに動かない")
struct ReviewV04CursorEdgeTests {
    private let screen = CGRect(x: 0, y: 0, width: 100, height: 100)

    @Test("右端（x=99）で外向きに delta +10・倍率 0.4 → 端に留まる（以前は x=93 へ戻った）")
    func noReverseAtEdge() {
        let prev = CGPoint(x: 99, y: 50)
        let loc = CursorMath.clamp(CGPoint(x: 109, y: 50), to: [screen]) // OS が端で切り詰めた位置
        #expect(loc == CGPoint(x: 99, y: 50))
        let t = CursorMath.target(previous: prev, location: loc, delta: CGVector(dx: 10, dy: 0), multiplier: 0.4, displays: [screen])
        #expect(t == CGPoint(x: 99, y: 50))
        // 加速でも端に留まる
        #expect(CursorMath.target(previous: prev, location: loc, delta: CGVector(dx: 10, dy: 0), multiplier: 3, displays: [screen]) == loc)
    }

    @Test("端の手前から外向きに減速 → 内側の正しい位置（前回の位置 + delta × 倍率）")
    func slowTowardEdge() {
        let prev = CGPoint(x: 95, y: 50)
        let loc = CursorMath.clamp(CGPoint(x: 105, y: 50), to: [screen])
        let t = CursorMath.target(previous: prev, location: loc, delta: CGVector(dx: 10, dy: 0), multiplier: 0.4, displays: [screen])
        #expect(t == CGPoint(x: 99, y: 50)) // 95 + 4
    }

    @Test("前回の位置が無い・合わない（ほかの要因で動いた）ときは、そのイベントは OS の位置のまま")
    func rebase() {
        let loc = CGPoint(x: 50, y: 50)
        #expect(CursorMath.target(previous: nil, location: loc, delta: CGVector(dx: 10, dy: 0), multiplier: 2, displays: [screen]) == loc)
        #expect(CursorMath.target(previous: CGPoint(x: 10, y: 10), location: loc, delta: CGVector(dx: 10, dy: 0), multiplier: 2, displays: [screen]) == loc)
    }

    @Test("減速を続けても、各イベントの移動は delta と同じ向き")
    func monotonic() {
        var p = CGPoint(x: 80, y: 50)
        for _ in 0..<20 {
            let loc = CursorMath.clamp(CGPoint(x: p.x + 3, y: p.y), to: [screen])
            let t = CursorMath.target(previous: p, location: loc, delta: CGVector(dx: 3, dy: 0), multiplier: 0.4, displays: [screen])
            #expect(t.x >= p.x)
            p = t
        }
        #expect(p.x == 99)
    }
}

@Suite("v0.4 R 中6: 巡回先はアプリのバンドルだけ。選んだ場所で前面の位置を照合する")
struct ReviewV04AppBundleTests {
    private func resolver(existing: Set<String>, ids: [String: String], ls: URL? = nil) -> AppResolver {
        AppResolver(lookupBundleID: { _ in ls }, bundleIDAt: { ids[$0.path] }, exists: { existing.contains($0.path) },
                    searchDirectories: [URL(fileURLWithPath: "/Applications")])
    }

    @Test(".app 以外（.bundle など）の場所は、ID の有無にかかわらず使わない")
    func rejectsNonApp() {
        let bundle = "/Library/Foo/Plugin.bundle"
        let r = resolver(existing: [bundle], ids: [bundle: "com.example.plugin"])
        #expect(r.resolve(bundleID: "", name: "", path: bundle) == nil)
        #expect(r.resolve(bundleID: "com.example.plugin", name: "", path: bundle) == nil)
        #expect(!r.prefersPickedPath(bundleID: "", path: bundle))
        // Launch Services が .app 以外を返しても使わない
        let ls = resolver(existing: [bundle], ids: [bundle: "com.example.plugin"], ls: URL(fileURLWithPath: bundle))
        #expect(ls.resolve(bundleID: "com.example.plugin", name: "", path: "") == nil)
        #expect(!AppResolver.isAppBundle(URL(fileURLWithPath: bundle)))
        #expect(AppResolver.isAppBundle(URL(fileURLWithPath: "/Applications/Safari.APP")))
    }

    @Test(".app ならこれまでどおり使う")
    func acceptsApp() {
        let app = "/Applications/Foo.app"
        let r = resolver(existing: [app], ids: [app: "com.example.foo"])
        #expect(r.resolve(bundleID: "com.example.foo", name: "", path: app)?.path == app)
        #expect(r.resolve(bundleID: "", name: "", path: app)?.path == app)
    }

    @Test("選んだ場所があれば、同じ Bundle ID の別のコピーが前面でも同じ巡回先とみなさない")
    func pathPrecedence() {
        let apps = [CycleApp(bundleID: "com.example.foo", name: "Foo", path: "/Volumes/Tools/Foo.app"),
                    CycleApp(bundleID: "com.example.bar", name: "Bar")]
        #expect(AppCycler.index(of: FrontmostApp(bundleID: "com.example.foo", path: "/Applications/Foo.app"), in: apps) == nil)
        #expect(AppCycler.index(of: FrontmostApp(bundleID: "com.example.foo", path: "/Volumes/Tools/Foo.app"), in: apps) == 0)
        // 場所を選んでいなければ Bundle ID で
        #expect(AppCycler.index(of: FrontmostApp(bundleID: "com.example.bar", path: "/Applications/Bar.app"), in: apps) == 1)
    }
}

@Suite("v0.4 R 中7: 巡回の前面化は最新の要求だけ。起動中のみ巡回なら、終了していても起動しない")
struct ReviewV04CycleActivationTests {
    @Test("起動中 → 前面に、未起動 → 自動で起動のときだけ起動、起動中のみ巡回なら何もしない")
    func decide() {
        #expect(CycleActivation.decide(isRunning: true, launchIfNeeded: false) == .activateRunning)
        #expect(CycleActivation.decide(isRunning: true, launchIfNeeded: true) == .activateRunning)
        #expect(CycleActivation.decide(isRunning: false, launchIfNeeded: true) == .launch)
        #expect(CycleActivation.decide(isRunning: false, launchIfNeeded: false) == .skipNotRunning)
    }

    @Test("後から別の巡回を要求したら、先に起動を始めたアプリは前面にしない（最新の要求だけ）")
    func latestOnly() {
        var t = OperationToken()
        let launchA = t.begin()
        let activateB = t.begin()
        #expect(!t.isCurrent(launchA) && t.isCurrent(activateB))
    }
}
