import CoreGraphics
import Foundation
import Testing
@testable import WorkKeyingCore

// v0.4.0 第2回独立レビュー（重大1・中6・軽微3）の回帰テスト。

@Suite("v0.4 R2 重大1: 単押しの送り直しは、押したときのアプリのプロセスにだけ直接届ける")
struct ReviewV04R2Critical1Tests {
    @Test("送り先は押したときのプロセス。送るときの前面と違う・不明・押したときが不明なら送らない")
    func target() {
        #expect(PassThroughPolicy.target(origin: 321, currentFront: 321) == 321)
        #expect(PassThroughPolicy.target(origin: 321, currentFront: 654) == nil)
        #expect(PassThroughPolicy.target(origin: 321, currentFront: nil) == nil)
        #expect(PassThroughPolicy.target(origin: 0, currentFront: 0) == nil)
        #expect(PassThroughPolicy.target(origin: -1, currentFront: -1) == nil)
    }

    @Test("ほかのアプリのグローバルショートカット（⌥Space など）には、ダブルタップではなく別のキーをすすめる")
    func hintRecommendsOtherKey() {
        let m = ConflictHints.message(for: KeyCombo(keyCode: KeyCode.space, modifiers: KeyCombo.option))
        #expect(m?.contains("別のキー") == true)
        #expect(m?.contains("ダブルタップ") == false)
    }
}

@Suite("v0.4 R2 中1: 排他で登録できないときは「両方が反応」と出さず、届かないことと原因を出す")
struct ReviewV04R2SharedTests {
    @Test("ほかのアプリが専用で登録済み（-9878）なら、Work Keying に届かないこと・自動で使えるようになることを示す")
    func existsMessage() {
        let m = ConflictHints.registrationFailure(status: -9878)
        #expect(m?.contains("届きません") == true)
        #expect(m?.contains("自動で使えるようになります") == true)
        #expect(m?.contains("同時に反応") == false)
    }
}

@Suite("v0.4 R2 中2: 無効化・削除・変更した古いルールの押下・タイマーでは発動しない")
struct ReviewV04R2StaleRuleTests {
    @Test("今の設定に同じ内容で残っていて実行できるときだけ")
    func stillCurrent() {
        var s = AppSettings()
        let rule = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .showPanel, trigger: .longPress)
        s.bindings = [rule]
        #expect(rule.isStillCurrent(in: s))
        // 無効化
        var disabled = s
        disabled.bindings[0].enabled = false
        #expect(!rule.isStillCurrent(in: disabled))
        // 削除
        var removed = s
        removed.bindings = []
        #expect(!rule.isStillCurrent(in: removed))
        // 押し方・操作の変更（同じ ID でも内容が違えば古いルール）
        var changed = s
        changed.bindings[0].trigger = .doubleTap
        #expect(!rule.isStillCurrent(in: changed))
        var changedAction = s
        changedAction.bindings[0].action = .screenshotToClipboard
        #expect(!rule.isStillCurrent(in: changedAction))
        // 実行できない（同じキーの上のルールに負けた）
        var shadowed = s
        shadowed.bindings.insert(ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .showPanel), at: 0)
        #expect(!rule.isStillCurrent(in: shadowed))
    }
}

@Suite("v0.4 R2 中3: 押下・離脱はイベントの発生時刻で判定し、時間切れの処理は少し待ってから行う")
struct ReviewV04R2EventTimeTests {
    let now: TimeInterval = 1000

    @Test("ナノ秒で届いた時刻・mach_absolute_time の単位（Apple シリコンは 125/3）で届いた時刻のどちらも秒に直す")
    func conversion() {
        let ns = UInt64(999.66 * 1e9)
        #expect(abs(EventTime.seconds(fromTimestamp: ns, now: now, machNumer: 125, machDenom: 3) - 999.66) < 0.001)
        let mach = UInt64(999.66 * 1e9 * 3 / 125)
        #expect(abs(EventTime.seconds(fromTimestamp: mach, now: now, machNumer: 125, machDenom: 3) - 999.66) < 0.001)
        // Intel（1/1）ならナノ秒と同じ
        #expect(abs(EventTime.seconds(fromTimestamp: ns, now: now, machNumer: 1, machDenom: 1) - 999.66) < 0.001)
    }

    @Test("時刻が無い（0）・未来・古すぎるときは、処理した時刻を使う")
    func fallback() {
        #expect(EventTime.seconds(fromTimestamp: 0, now: now, machNumer: 125, machDenom: 3) == now)
        #expect(EventTime.seconds(fromTimestamp: UInt64(1200 * 1e9), now: now, machNumer: 1, machDenom: 1) == now)
        #expect(EventTime.seconds(fromTimestamp: UInt64(10 * 1e9), now: now, machNumer: 1, machDenom: 1) == now)
    }

    @Test("期限の直前に離した長押しは、離した時刻で判定すれば単押し（時間切れの処理より先に届けば発動しない）")
    func longPressReleasedBeforeDeadline() {
        let id = UUID()
        var m = TriggerGestureMachine()
        _ = m.press(id, style: .longPress, now: 10, origin: 7)
        // 期限 10.35 の直前（10.34）に離したイベントが、期限を少し過ぎてから届いた
        #expect(m.release(id, style: .longPress, now: 10.34) == [.passThrough(origin: 7)])
        // 時間切れの処理は期限 + 猶予の後。もう何もしない
        #expect(m.expire(id, style: .longPress, now: 10.35 + GestureTiming.expiryGrace) == [])
        #expect(GestureTiming.expiryGrace > 0 && GestureTiming.expiryGrace < 0.1)
    }

    @Test("期限の直前に押したダブルタップの2回目は、押した時刻で判定すれば発動")
    func secondTapBeforeDeadline() {
        let id = UUID()
        var m = TriggerGestureMachine()
        _ = m.press(id, style: .doubleTap, now: 20, origin: 7)
        #expect(m.press(id, style: .doubleTap, now: 20.29, origin: 7) == [.fire])
        #expect(m.expire(id, style: .doubleTap, now: 20.3 + GestureTiming.expiryGrace) == [])
    }
}

@Suite("v0.4 R2 中4: カーソル速度は押しっぱなしの繰り返しを取り込まない")
struct ReviewV04R2CursorRepeatTests {
    @Test("⌥Space を通した後に ⌥ を離しても、続く Space の繰り返しは取り込まない（通した押下の離脱を止めない）")
    func repeatNotCaptured() {
        let rules = [CursorSpeedRule(enabled: true, keyCode: KeyCode.space, multiplier: 2)]
        #expect(!CursorKeyCapture.shouldCapture(keyCode: KeyCode.space, modifiers: KeyCombo.option, rules: rules, keyCapture: true))
        #expect(!CursorKeyCapture.shouldCapture(keyCode: KeyCode.space, modifiers: 0, isRepeat: true, rules: rules, keyCapture: true))
        #expect(CursorKeyCapture.shouldCapture(keyCode: KeyCode.space, modifiers: 0, isRepeat: false, rules: rules, keyCapture: true))
        // 通した押下の離脱は通す（取り込んでいないキーの離脱）
        var c = KeyCaptureState<UInt32>()
        guard case .pass = c.keyDown(KeyCode.space, enabled: false, match: { KeyCode.space }) else { Issue.record("captured"); return }
        guard case .pass = c.keyUp(KeyCode.space) else { Issue.record("up swallowed"); return }
    }

    @Test("ルールを外した後も、止めた押下の離脱は止める（取り込みの記録は残る）")
    func pendingUpStillSwallowed() {
        var c = KeyCaptureState<UInt32>()
        _ = c.keyDown(KeyCode.keypad0, enabled: true, match: { KeyCode.keypad0 })
        // ここでルールを外した（新しい押下は取り込まない）
        guard case .pass = c.keyDown(KeyCode.keypad1, enabled: false, match: { KeyCode.keypad1 }) else { Issue.record("captured"); return }
        #expect(!c.isEmpty)
        guard case .released = c.keyUp(KeyCode.keypad0) else { Issue.record("up passed"); return }
        #expect(c.isEmpty)
    }
}

@Suite("v0.4 R2 中6: 名前で探した候補・中身のない .app も使わない。前面の照合は実行時に解決したアプリで")
struct ReviewV04R2AppResolveTests {
    @Test("バンドルの実体でない候補（.bundle を指すリンク・中身のないファイル）は、名前検索でも選んだ場所でも使わない")
    func bundleCheckEverywhere() {
        let fake = "/Applications/Fake.app"
        let real = "/Applications/Real.app"
        let r = AppResolver(lookupBundleID: { _ in nil }, bundleIDAt: { _ in nil },
                            exists: { [fake, real].contains($0.path) },
                            searchDirectories: [URL(fileURLWithPath: "/Applications")],
                            isBundle: { $0.path == real })
        #expect(r.resolve(bundleID: "", name: "Fake", path: "") == nil)
        #expect(r.resolve(bundleID: "", name: "", path: fake) == nil)
        #expect(r.resolve(bundleID: "", name: "Real", path: "")?.path == real)
        #expect(!r.prefersPickedPath(bundleID: "", path: fake))
    }

    @Test("選んだ場所から移動していても、実行時に解決したアプリの場所で前面の位置を照合する")
    func resolvedMatching() {
        let apps = [CycleApp(bundleID: "com.example.a", name: "A", path: "/Volumes/Old/A.app"),
                    CycleApp(bundleID: "com.example.b", name: "B")]
        let front = FrontmostApp(bundleID: "com.example.a", path: "/Applications/A.app")
        // 選んだ場所（旧）で比べると一致しない
        #expect(AppCycler.index(of: front, in: apps) == nil)
        // 実行時に Bundle ID で /Applications/A.app に解決した → 一致（毎回 1 番目に戻らない）
        let resolved: [URL?] = [URL(fileURLWithPath: "/Applications/A.app"), nil]
        #expect(AppCycler.index(of: front, in: apps, resolved: resolved) == 0)
        #expect(AppCycler.index(of: FrontmostApp(bundleID: "com.example.b", path: "/x/B.app"), in: apps, resolved: resolved) == 1)
    }
}
