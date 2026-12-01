import CoreGraphics
import Foundation
import Testing
@testable import WorkKeyingCore

// v0.5: MacBook 実機のフィードバック（カーソル加速が効かない・パネルの外側のクリックで閉じない・音声入力のキー設定）と、
// 最大 3 キーの送出、Clipy 風のスニペットフォルダ（フォルダを開くショートカット・JSON / Clipy XML の入出力）。

private let fm = FileManager.default
private let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)

// MARK: - カーソル加速（実機で効かなかった原因の修正）

@Suite("v0.5 カーソル加速: 押下中の位置の追跡")
struct V05CursorBoostTests {
    /// 押す前に start を観測した追跡
    private func primed(_ start: CGPoint) -> CursorBoostTracker {
        var t = CursorBoostTracker()
        t.observe(start)
        return t
    }

    @Test("押し始めは、押す前に観測した位置 + delta × 倍率（観測が無ければ最初のイベントで基準を決めるだけ）")
    func firstEvent() {
        var t = primed(CGPoint(x: 100, y: 200))
        let p = t.next(location: CGPoint(x: 110, y: 200), delta: CGVector(dx: 10, dy: 0), multiplier: 2, displays: [screen])
        #expect(p == CGPoint(x: 120, y: 200))
        #expect(t.lastApplied == CGVector(dx: 20, dy: 0))
        var u = CursorBoostTracker()
        #expect(u.next(location: CGPoint(x: 110, y: 200), delta: CGVector(dx: 10, dy: 0), multiplier: 2, displays: [screen]) == nil)
        #expect(u.lastTarget == CGPoint(x: 110, y: 200))
        #expect(u.next(location: CGPoint(x: 120, y: 200), delta: CGVector(dx: 10, dy: 0), multiplier: 2, displays: [screen])
                == CGPoint(x: 130, y: 200))
    }

    @Test("ワープ後の位置が基準のイベントが続くと、2 倍の速さで進み続ける")
    func steadyBoost() {
        var t = primed(CGPoint(x: 100, y: 100))
        var placed = CGPoint(x: 100, y: 100)
        for _ in 0..<10 {
            let loc = CGPoint(x: placed.x + 5, y: placed.y + 3) // OS は前回ワープした位置から 5,3 動かす
            placed = t.next(location: loc, delta: CGVector(dx: 5, dy: 3), multiplier: 2, displays: [screen]) ?? loc
        }
        #expect(placed == CGPoint(x: 200, y: 160)) // 10 回 × (5,3) × 2
    }

    @Test("v0.4 では一致しなかった『ワープ前の位置が基準』のイベント（列に並んでいたもの）にも倍率を掛ける")
    func preWarpEventsAreBoosted() {
        var t = primed(CGPoint(x: 100, y: 100))
        _ = t.next(location: CGPoint(x: 110, y: 100), delta: CGVector(dx: 10, dy: 0), multiplier: 2, displays: [screen]) // → 120
        let p = t.next(location: CGPoint(x: 120, y: 100), delta: CGVector(dx: 10, dy: 0), multiplier: 2, displays: [screen])
        #expect(p == CGPoint(x: 140, y: 100))
        let old = CursorMath.target(previous: CGPoint(x: 120, y: 100), location: CGPoint(x: 120, y: 100), delta: CGVector(dx: 10, dy: 0),
                                    multiplier: 2, displays: [screen])
        #expect(old == CGPoint(x: 120, y: 100))
    }

    @Test("トラックパッドのゆっくりした動き（delta が 0 で位置だけ小数で動く）も、倍率どおりに動く（精密 ×0.4）")
    func fractionalTrackpad() {
        var t = primed(CGPoint(x: 100, y: 100))
        _ = t.next(location: CGPoint(x: 101, y: 100), delta: CGVector(dx: 1, dy: 0), multiplier: 0.4, displays: [screen]) // → 100.4
        let p = t.next(location: CGPoint(x: 100.7, y: 100), delta: CGVector(dx: 0, dy: 0), multiplier: 0.4, displays: [screen])
        #expect(abs((p?.x ?? 0) - (100.4 + 0.3 * 0.4)) < 0.0001)
    }

    @Test("中3: 画面の右端で外向きの最初の減速イベントでも逆行しない（押す前に観測した位置が基準）")
    func edgeFirstDecelerationDoesNotReverse() {
        let small = CGRect(x: 0, y: 0, width: 100, height: 100)
        var t = primed(CGPoint(x: 99, y: 50))
        // OS は端で位置を切り詰めて (99,50) のまま。v0.4/v0.5 初版は (96.6, 50) へ逆行した
        let p = t.next(location: CGPoint(x: 99, y: 50), delta: CGVector(dx: 4, dy: 0), multiplier: 0.4, displays: [small])
        #expect(p == CGPoint(x: 99, y: 50))
        for _ in 0..<5 {
            #expect(t.next(location: CGPoint(x: 99, y: 50), delta: CGVector(dx: 4, dy: 0), multiplier: 0.4, displays: [small])
                    == CGPoint(x: 99, y: 50))
        }
        // 加速でも同じ（左端）
        var u = primed(CGPoint(x: 0, y: 300))
        #expect(u.next(location: CGPoint(x: 0, y: 300), delta: CGVector(dx: -4, dy: 0), multiplier: 2, displays: [screen])
                == CGPoint(x: 0, y: 300))
    }

    @Test("中3: 段違いのディスプレイでは、移動の線分が接続面を通るときだけ移る（通らなければ元の画面に収める）")
    func staggeredDisplays() {
        let a = CGRect(x: 0, y: 0, width: 100, height: 100)
        let b = CGRect(x: 100, y: 0, width: 100, height: 40)
        // (95,41) から右へ ×4: 線分は y≈40.x で x=100 を越える（右の画面は y<40 だけ）→ 跳ばずに A の右端
        #expect(CursorMath.move(from: CGPoint(x: 95, y: 41), to: CGPoint(x: 103, y: 39), displays: [a, b]) == CGPoint(x: 99, y: 39))
        // 接続面（y<40）を通る移動は右の画面へ移る
        #expect(CursorMath.move(from: CGPoint(x: 95, y: 20), to: CGPoint(x: 103, y: 20), displays: [a, b]) == CGPoint(x: 103, y: 20))
        var t = primed(CGPoint(x: 95, y: 41))
        #expect(t.next(location: CGPoint(x: 97, y: 41), delta: CGVector(dx: 2, dy: 0), multiplier: 4, displays: [a, b]) == CGPoint(x: 99, y: 41))
    }

    @Test("中3: 押下の区切りでは最後に置いた位置が次の基準、ディスプレイの変更（reset）では基準も捨てる")
    func rebaseAndReset() {
        var t = primed(CGPoint(x: 100, y: 100))
        _ = t.next(location: CGPoint(x: 110, y: 100), delta: CGVector(dx: 10, dy: 0), multiplier: 2, displays: [screen]) // → 120
        t.rebase()
        #expect(t.anchor == CGPoint(x: 120, y: 100) && t.lastTarget == nil)
        t.reset()
        #expect(t.anchor == nil)
        #expect(t.next(location: CGPoint(x: 5, y: 5), delta: CGVector(dx: 1, dy: 0), multiplier: 2, displays: [screen]) == nil)
    }

    @Test("カーソルが飛んだ（ほかのアプリのワープなど）ときは、そのイベントは調整せず、その位置から測り直す")
    func jumpReanchors() {
        var t = primed(CGPoint(x: 100, y: 100))
        _ = t.next(location: CGPoint(x: 110, y: 100), delta: CGVector(dx: 10, dy: 0), multiplier: 2, displays: [screen])
        #expect(t.next(location: CGPoint(x: 900, y: 700), delta: CGVector(dx: 2, dy: 0), multiplier: 2, displays: [screen]) == nil)
        #expect(t.lastTarget == CGPoint(x: 900, y: 700))
        #expect(t.next(location: CGPoint(x: 902, y: 700), delta: CGVector(dx: 2, dy: 0), multiplier: 2, displays: [screen]) == CGPoint(x: 904, y: 700))
    }

    @Test("倍率 1・数でない値は調整しない（測り直しの状態に戻る）")
    func noOp() {
        var t = CursorBoostTracker()
        #expect(t.next(location: .init(x: 1, y: 1), delta: .init(dx: 1, dy: 1), multiplier: 1, displays: [screen]) == nil)
        #expect(t.next(location: .init(x: 1, y: 1), delta: CGVector(dx: CGFloat.nan, dy: 1), multiplier: 2, displays: [screen]) == nil)
        #expect(t.lastTarget == nil && t.lastRaw == nil)
    }

    @Test("ディスプレイの境目（2 枚目へ）も止まらずに移る")
    func multiDisplay() {
        let right = CGRect(x: 1512, y: 0, width: 1920, height: 1080)
        var t = primed(CGPoint(x: 1490, y: 400))
        _ = t.next(location: CGPoint(x: 1500, y: 400), delta: CGVector(dx: 10, dy: 0), multiplier: 2, displays: [screen, right]) // → 1510
        let p = t.next(location: CGPoint(x: 1520, y: 400), delta: CGVector(dx: 10, dy: 0), multiplier: 2, displays: [screen, right])
        #expect(p == CGPoint(x: 1530, y: 400))
    }
}

@Suite("v0.5 カーソル加速: トリガーの修飾キーの認識")
struct V05ModifierStateTests {
    let option: UInt64 = 0x80000, shift: UInt64 = 0x20000, command: UInt64 = 0x100000, control: UInt64 = 0x40000, fn: UInt64 = 0x800000

    @Test("左右のビットがあれば左右を区別する")
    func deviceBits() {
        #expect(ModifierKeyState.isDown(KeyCode.rightOption, flags: option | 0x40))
        #expect(!ModifierKeyState.isDown(KeyCode.rightOption, flags: option | 0x20)) // 左⌥ だけ
        #expect(ModifierKeyState.isDown(KeyCode.leftOption, flags: option | 0x20))
        #expect(ModifierKeyState.isDown(KeyCode.rightShift, flags: shift | 0x04))
        #expect(ModifierKeyState.isDown(KeyCode.rightCommand, flags: command | 0x10))
        #expect(ModifierKeyState.isDown(KeyCode.rightControl, flags: control | 0x2000))
        #expect(!ModifierKeyState.isDown(KeyCode.rightControl, flags: control | 0x01))
    }

    @Test("左右のビットが付かないキーボード・リマップツールでも認識する（v0.4 は認識できなかった）")
    func noDeviceBits() {
        #expect(ModifierKeyState.isDown(KeyCode.rightOption, flags: option))
        #expect(ModifierKeyState.isDown(KeyCode.rightShift, flags: shift))
        #expect(ModifierKeyState.isDown(KeyCode.rightCommand, flags: command))
    }

    @Test("離した（左右を区別しないフラグも無い）・修飾キーでないキーは false。fn は fn のフラグ")
    func released() {
        #expect(!ModifierKeyState.isDown(KeyCode.rightOption, flags: 0x40)) // 左右のビットだけ残っても、⌥ のフラグが無ければ離した
        #expect(!ModifierKeyState.isDown(KeyCode.rightOption, flags: 0))
        #expect(!ModifierKeyState.isDown(KeyCode.keypad0, flags: option | 0x40))
        #expect(ModifierKeyState.isDown(KeyCode.fn, flags: fn))
        #expect(!ModifierKeyState.isDown(KeyCode.fn, flags: option))
    }
}

// MARK: - パネルの外側のクリックで閉じる

@Suite("v0.5 パネルの外側のクリックで閉じる")
struct V05PanelDismissTests {
    @Test("パネルの中・パネルから開いたメニューでは閉じない。ほかのアプリ・自分のほかのウィンドウでは閉じる")
    func click() {
        #expect(!PanelDismissPolicy.shouldDismiss(click: .panel, eventTime: 5, shownAt: 1))
        #expect(!PanelDismissPolicy.shouldDismiss(click: .attachment, eventTime: 5, shownAt: 1))
        #expect(PanelDismissPolicy.shouldDismiss(click: .elsewhere, eventTime: 5, shownAt: 1))
        #expect(PanelDismissPolicy.shouldDismiss(click: .ownWindow, eventTime: 5, shownAt: 1))
    }

    @Test("中2: 開いた操作（表示より前のクリック）だけを除き、表示直後（0.12 秒以内）の本物の外側のクリックでも閉じる")
    func clickRightAfterShow() {
        #expect(!PanelDismissPolicy.shouldDismiss(click: .elsewhere, eventTime: 9.99, shownAt: 10))
        #expect(PanelDismissPolicy.shouldDismiss(click: .elsewhere, eventTime: 10.01, shownAt: 10))
        #expect(PanelDismissPolicy.shouldDismiss(click: .ownWindow, eventTime: 10.119, shownAt: 10))
    }

    @Test("中2: キーでなくなったのが表示直後なら、捨てずに残りの時間の後で確かめ直す")
    func resignKey() {
        #expect(PanelDismissPolicy.onResign(to: .elsewhere, sinceShown: 1) == .dismiss)
        #expect(PanelDismissPolicy.onResign(to: .ownWindow, sinceShown: 1) == .dismiss)
        #expect(PanelDismissPolicy.onResign(to: .attachment, sinceShown: 1) == .keep)
        #expect(PanelDismissPolicy.onResign(to: .panel, sinceShown: 0.01) == .keep)
        guard case .recheck(let after) = PanelDismissPolicy.onResign(to: .elsewhere, sinceShown: 0.02) else {
            Issue.record("表示直後は確かめ直す")
            return
        }
        #expect(abs(after - 0.10) < 0.0001)
    }

    @Test("中2: 表示の世代。閉じかけの間に開き直すと、古い閉じる処理の完了・遅れて届く判定は新しい表示に作用しない")
    func generation() {
        var g = PanelDismissPolicy.Generation()
        let first = g.show()
        #expect(g.isShown)
        let closing = g.hide()
        #expect(closing == first && !g.isShown)
        #expect(g.hide() == nil) // 閉じかけ（フェード中）は表示中ではない
        let second = g.show() // フェード中に開き直す（フォルダを直接開くショートカット）
        #expect(second != first && g.isShown)
        #expect(!g.isCurrent(first)) // 古い完了処理は orderOut しない
        #expect(g.isCurrent(second))
    }
}

// MARK: - 仮想キー（F13〜F20）・学習送信

@Suite("v0.5 仮想キーと相手のアプリへの学習送信")
struct V05VirtualKeyTests {
    @Test("F13〜F20 は仮想キー。名前は F13〜F20")
    func names() {
        #expect(VirtualKeys.functionKeys.map(KeyNames.name(for:)) == ["F13", "F14", "F15", "F16", "F17", "F18", "F19", "F20"])
        #expect(VirtualKeys.isVirtual(0x50))
        #expect(!VirtualKeys.isVirtual(0x7A)) // F1
        #expect(VirtualKeys.pickerGroups.first?.keys == VirtualKeys.functionKeys)
    }

    @Test("使っていない仮想キーを F19 から順に提案する")
    func suggested() {
        #expect(VirtualKeys.suggested(avoiding: []) == KeyCombo(keyCode: 0x50))
        #expect(VirtualKeys.suggested(avoiding: [KeyCombo(keyCode: 0x50)]) == KeyCombo(keyCode: 0x4F))
        let all = Set(VirtualKeys.functionKeys.map { KeyCombo(keyCode: $0) })
        #expect(VirtualKeys.suggested(avoiding: all) == KeyCombo(keyCode: 0x50))
    }

    @Test("修飾キーを切り替えて ⌃⌥⇧F19 のような 3 つ以上の同時押しを作れる。修飾キー単体には付けない")
    func toggling() {
        var k = KeyCombo(keyCode: 0x50)
        k = VirtualKeys.toggling(KeyCombo.control, in: k)
        k = VirtualKeys.toggling(KeyCombo.option, in: k)
        k = VirtualKeys.toggling(KeyCombo.shift, in: k)
        #expect(k.displayString == "⌃⌥⇧F19")
        #expect(k.keyCaps == ["⌃", "⌥", "⇧", "F19"])
        #expect(VirtualKeys.toggling(KeyCombo.shift, in: k).displayString == "⌃⌥F19")
        #expect(VirtualKeys.toggling(KeyCombo.cmd, in: .fnKey) == .fnKey)
        // 設定ファイルに書いて読み戻しても同じ（送出と照合で値がずれない）
        let data = try? JSONEncoder().encode(k)
        #expect(data.flatMap { try? JSONDecoder().decode(KeyCombo.self, from: $0) } == k)
    }

    @Test("カウントダウンは 3・2・1 と進み、時刻を過ぎたら一度だけ送る。取り消したら送らない")
    func countdown() {
        var c = TeachCountdown()
        #expect(c.tick(now: 0) == .idle)
        c.start(now: 100)
        #expect(c.isRunning)
        #expect(c.tick(now: 100.0) == .counting(remaining: 3))
        #expect(c.tick(now: 101.2) == .counting(remaining: 2))
        #expect(c.tick(now: 102.5) == .counting(remaining: 1))
        #expect(c.tick(now: 103.0) == .fire)
        #expect(c.tick(now: 103.1) == .idle) // 二度は送らない
        c.start(now: 200)
        c.cancel()
        #expect(c.tick(now: 205) == .idle)
    }
}

// MARK: - 最大 3 キーの送出

@Suite("v0.5 最大 3 キーの送出（順番に送る・同時押し・後方互換）")
struct V05KeySequenceTests {
    let cmdA = KeyCombo(keyCode: 0x00, modifiers: KeyCombo.cmd)
    let cmdC = KeyCombo(keyCode: 0x08, modifiers: KeyCombo.cmd)
    let ctrlOptF19 = KeyCombo(keyCode: 0x50, modifiers: KeyCombo.control | KeyCombo.option)
    let cmdShift4 = KeyCombo(keyCode: 0x15, modifiers: KeyCombo.cmd | KeyCombo.shift)

    @Test("1 つなら従来の sendKeys、2〜3 つなら sendKeySequence。4 つ目以降は捨てる")
    func normalization() {
        #expect(ShortcutAction.sendKeys([cmdShift4]) == .sendKeys(cmdShift4))
        #expect(ShortcutAction.sendKeys([cmdA, cmdC]) == .sendKeySequence([cmdA, cmdC]))
        #expect(ShortcutAction.sendKeys([cmdA, cmdC, ctrlOptF19, cmdShift4]) == .sendKeySequence([cmdA, cmdC, ctrlOptF19]))
        #expect(ShortcutAction.sendKeySequence([cmdA, cmdC]).kind == .sendKeys)
        #expect(ShortcutAction.sendKeySequence([cmdA, cmdC, ctrlOptF19]).sendKeyList == [cmdA, cmdC, ctrlOptF19])
        #expect(ShortcutAction.sendKeySequence([cmdA, cmdC]).label() == "⌘A → ⌘C を順に送る")
    }

    @Test("順番どおりに保存・読み込みできる。v0.4 の sendKeys の形式もそのまま読める")
    func codable() throws {
        let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .sendKeySequence([cmdA, cmdC, ctrlOptF19]))
        let back = try JSONDecoder().decode(ShortcutBinding.self, from: JSONEncoder().encode(b))
        #expect(back == b)
        #expect(back.usesV05Features)
        let v04 = #"{"id":"6F1C2A40-5B0E-4E7B-9C61-0A5E57F0D0AA","combo":{"keyCode":105,"modifiers":0},"enabled":true,"action":{"sendKeys":{"_0":{"keyCode":21,"modifiers":768}}}}"#
        let old = try JSONDecoder().decode(ShortcutBinding.self, from: Data(v04.utf8))
        #expect(old.action == .sendKeys(cmdShift4))
        #expect(!old.usesV05Features)
        // 1 つのときは v0.4 と同じ形で書く
        let enc = String(data: try JSONEncoder().encode(ShortcutAction.sendKeys([cmdShift4])), encoding: .utf8) ?? ""
        #expect(enc.contains("\"sendKeys\"") && !enc.contains("sendKeySequence"))
    }

    @Test("上限（3 つ）を超える・予約キー（⌘V）を含む・トリガーと同じキーを含む並びはエラー（登録しない）")
    func issues() throws {
        let trigger = KeyCombo(keyCode: 0x69)
        let s = AppSettings(bindings: [])
        func errors(_ keys: [KeyCombo]) -> [String] {
            ShortcutValidator.issues(for: ShortcutBinding(combo: trigger, action: .sendKeySequence(keys)), in: s)
                .filter { $0.level == .error }.map(\.message)
        }
        #expect(errors([cmdA, cmdC, ctrlOptF19]).isEmpty)
        #expect(errors([cmdA, cmdC, ctrlOptF19, cmdShift4]).contains { $0.contains("3 つまで") })
        #expect(errors([cmdA, ShortcutValidator.manualPasteCombo]).contains { $0.contains("⌘V") })
        #expect(errors([cmdA, trigger]).contains { $0.contains("トリガーと同じ") })
        // 設定ファイルで 4 つに書き換えられても実行しない
        let four = ShortcutBinding(combo: trigger, action: .sendKeySequence([cmdA, cmdC, ctrlOptF19, cmdShift4]))
        #expect(!ShortcutValidator.isRunnable(four, in: AppSettings(bindings: [four])))
    }

    @Test("2 つ目・3 つ目に送るキーも、ほかのルールの再発火を防ぐ（同じキーのルールは無効）")
    func syntheticConflictsCoverAllKeys() {
        let sender = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .sendKeySequence([cmdA, cmdC, ctrlOptF19]))
        let victim = ShortcutBinding(combo: ctrlOptF19, action: .showPanel)
        let ids = ShortcutValidator.syntheticConflicts(bindings: [sender, victim], dictation: .doubleControl, commandKanaSwitch: false)
        #expect(ids == [victim.id])
        #expect(sender.action.sentCombos == [cmdA, cmdC, ctrlOptF19])
        let msg = ShortcutValidator.syntheticConflictMessage(for: victim, in: AppSettings(bindings: [sender, victim]))
        #expect(msg.contains("⌃⌥F19"))
    }

    @Test("音声入力のトグルは key のあとに最大 2 つ足せる（ホールドは 1 つだけ押し続ける）。足さなければ v0.4 と同じ形")
    func voiceExtraKeys() throws {
        var v = VoiceInputConfig(appName: "Typeless", method: .tap, key: KeyCombo(keyCode: 0x50), app: .typeless)
        let plain = String(data: try JSONEncoder().encode(v), encoding: .utf8) ?? ""
        #expect(!plain.contains("extraKeys"))
        v.extraKeys = [cmdA, cmdC]
        #expect(v.keysToSend == [KeyCombo(keyCode: 0x50), cmdA, cmdC])
        #expect(ShortcutAction.voiceInput(v).sentCombos.count == 3)
        let back = try JSONDecoder().decode(VoiceInputConfig.self, from: JSONEncoder().encode(v))
        #expect(back == v)
        v.method = .hold
        #expect(v.keysToSend == [KeyCombo(keyCode: 0x50)])
        // v0.4 の形式（extraKeys なし）を読める
        let v04 = #"{"appName":"Typeless","bundleID":"","method":"hold","key":{"keyCode":63,"modifiers":0},"launchIfNeeded":true,"app":"typeless"}"#
        #expect(try JSONDecoder().decode(VoiceInputConfig.self, from: Data(v04.utf8)).extraKeys.isEmpty)
    }

    @Test("並びの編集: 追加は 3 つまで・並べ替え・最後の 1 つは消さない")
    func editing() {
        var k = [cmdA]
        k = KeySequence.appending(cmdC, to: k)
        k = KeySequence.appending(ctrlOptF19, to: k)
        k = KeySequence.appending(cmdShift4, to: k)
        #expect(k == [cmdA, cmdC, ctrlOptF19])
        #expect(KeySequence.moving(k, at: 2, by: -1) == [cmdA, ctrlOptF19, cmdC])
        #expect(KeySequence.moving(k, at: 0, by: -1) == k)
        #expect(KeySequence.removing(k, at: 1) == [cmdA, ctrlOptF19])
        #expect(KeySequence.removing([cmdA], at: 0) == [cmdA])
        #expect(KeySequence.display(k) == "⌘A → ⌘C → ⌃⌥F19")
    }

    @Test("v0.5 の項目を使うルールがあれば書き出しは形式 3、v0.4 の項目だけなら 2、どちらも無ければ 1")
    func exportFormat() {
        let d = Date(timeIntervalSince1970: 0)
        #expect(SettingsExport(appVersion: "0.5.0", exportedAt: d, bindings: [ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .sendKeySequence([cmdA, cmdC]))],
                               snippets: []).formatVersion == 3)
        #expect(SettingsExport(appVersion: "0.5.0", exportedAt: d, bindings: [ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .showPanel, trigger: .doubleTap)],
                               snippets: []).formatVersion == 2)
        #expect(SettingsExport(appVersion: "0.5.0", exportedAt: d, bindings: [ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .showPanel)],
                               snippets: [], snippetFolders: SnippetFolder.defaults).formatVersion == 1)
    }
}

// MARK: - スニペットフォルダ

@Suite("v0.5 スニペットフォルダ（作成・名前の変更・並び替え・削除・履歴からの保存）")
struct V05SnippetFolderTests {
    @Test("新規インストールは「定型文」「プロンプト」の 2 つ。見本のスニペットはフォルダに入っている")
    func defaults() {
        let s = AppSettings()
        #expect(s.snippetFolders.map(\.title) == ["定型文", "プロンプト"])
        #expect(Snippet.defaults.allSatisfy { $0.folderID != nil && s.snippetFolders.map(\.id).contains($0.folderID!) })
    }

    @Test("v0.4 の設定（フォルダの項目なし）は見本のフォルダで補い、v0.4 のスニペット（folderID なし）は未分類として読む")
    func migration() throws {
        let settings = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"version":4,"bindings":[]}"#.utf8))
        #expect(settings.snippetFolders == SnippetFolder.defaults)
        let sn = try JSONDecoder().decode([Snippet].self, from: Data(#"[{"id":"6F1C2A40-5B0E-4E7B-9C61-0A5E57F0D0AB","title":"a","body":"b"}]"#.utf8))
        #expect(sn[0].folderID == nil)
        #expect(SnippetLibrary.isUnfiled(sn[0], folders: settings.snippetFolders))
        // フォルダに入れないスニペットは v0.4 と同じ形で書く
        let enc = String(data: try JSONEncoder().encode(sn[0]), encoding: .utf8) ?? ""
        #expect(!enc.contains("folderID"))
    }

    @Test("v0.4 の設定は移行前に複製してから v0.5 の形式で保存する")
    func migratesFromV04() throws {
        let root = fm.temporaryDirectory.appendingPathComponent("wk-v05-migrate-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        try Data(#"{"version":4,"bindings":[],"historyLimit":400}"#.utf8).write(to: store.paths.settings)
        let st = StartupState.resolve(settings: store.loadSettings(), history: store.loadHistory(), snippets: store.loadSnippets())
        #expect(st.settingsMigratedFrom == 4)
        #expect(st.saveSettingsNow && st.settingsWritable)
        #expect(st.settings.version == 5 && st.settings.historyLimit == 400)
        #expect(st.settings.snippetFolders.count == 2)
    }

    @Test("作成は同じ名前を避けて番号を付け、上限（50 個）を超えない。名前は 1 行・60 文字まで")
    func addFolder() {
        var f = SnippetFolder.defaults
        #expect(SnippetLibrary.addFolder("プロンプト", to: &f)?.title == "プロンプト 2")
        #expect(SnippetLibrary.addFolder("ﾌﾟﾛﾝﾌﾟﾄ", to: &f)?.title == "ﾌﾟﾛﾝﾌﾟﾄ 3") // 全角半角は同じ名前として扱う
        #expect(SnippetLibrary.addFolder("  ", to: &f)?.title == "新しいフォルダ")
        #expect(SnippetLibrary.addFolder("社内\n連絡", to: &f)?.title == "社内 連絡")
        #expect(SnippetFolder(title: String(repeating: "あ", count: 80)).title.count == SnippetLibrary.maxFolderTitleLength)
        while f.count < SnippetLibrary.maxFolders { SnippetLibrary.addFolder("x", to: &f) }
        #expect(SnippetLibrary.addFolder("over", to: &f) == nil)
        #expect(f.count == SnippetLibrary.maxFolders)
    }

    @Test("名前の変更・並び替え・削除（中身は未分類へ移す / 一緒に消す）")
    func renameMoveDelete() {
        var folders = SnippetFolder.defaults
        let extra = SnippetLibrary.addFolder("返信", to: &folders)!
        #expect(SnippetLibrary.renameFolder(extra.id, to: "定型文", in: &folders))
        #expect(folders.last?.title == "定型文 2")
        #expect(!SnippetLibrary.renameFolder(extra.id, to: "   ", in: &folders))
        SnippetLibrary.moveFolder(extra.id, by: -2, in: &folders)
        #expect(folders.first?.id == extra.id)
        SnippetLibrary.moveFolder(extra.id, by: -1, in: &folders)
        #expect(folders.first?.id == extra.id)

        var sn = [Snippet(title: "a", body: "1", folderID: extra.id), Snippet(title: "b", body: "2", folderID: SnippetFolder.promptsID)]
        #expect(SnippetLibrary.deleteFolder(extra.id, folders: &folders, snippets: &sn, deletingSnippets: false).isEmpty)
        #expect(sn[0].folderID == nil && sn.count == 2)
        let removed = SnippetLibrary.deleteFolder(SnippetFolder.promptsID, folders: &folders, snippets: &sn, deletingSnippets: true)
        #expect(removed.count == 1 && sn.count == 1)
        #expect(folders.map(\.id) == [SnippetFolder.phrasesID])
    }

    @Test("読み込んだフォルダの一覧は ID の重複を除き、空の名前を補い、50 個までにする")
    func sanitized() {
        let id = UUID()
        var raw = [SnippetFolder(id: id, title: "a"), SnippetFolder(id: id, title: "b"), SnippetFolder(title: "")]
        raw += (0..<60).map { SnippetFolder(title: "f\($0)") }
        let s = SnippetLibrary.sanitized(raw)
        #expect(s.count == SnippetLibrary.maxFolders)
        #expect(s[0].title == "a" && s[1].title == "フォルダ")
        var settings = AppSettings()
        settings.snippetFolders = raw
        #expect(settings.validated().snippetFolders.count == SnippetLibrary.maxFolders)
    }

    @Test("履歴から保存（⌘S）: テキストはフォルダの末尾へ。同じフォルダに同じ本文があれば足さない。画像・空・大きすぎるものは保存しない")
    func promote() throws {
        var sn: [Snippet] = []
        let item = try #require(ClipboardItem.fromText("\n  お世話になっております。\n本文です"))
        guard case .added(let s) = SnippetLibrary.promote(item, to: SnippetFolder.phrasesID, snippets: &sn) else {
            Issue.record("保存されない")
            return
        }
        #expect(s.title == "お世話になっております。")
        #expect(s.body == item.text && s.folderID == SnippetFolder.phrasesID)
        #expect(SnippetLibrary.promote(item, to: SnippetFolder.phrasesID, snippets: &sn) == .existing(s))
        #expect(sn.count == 1)
        guard case .added = SnippetLibrary.promote(item, to: SnippetFolder.promptsID, snippets: &sn) else {
            Issue.record("別のフォルダには保存できる")
            return
        }
        let image = ClipboardItem(kind: .image, imageFileName: "x.png", contentHash: "i:x")
        #expect(SnippetLibrary.promote(image, to: nil, snippets: &sn) == .unsupported)
        #expect(SnippetLibrary.promotedTitle(for: String(repeating: "長", count: 50)).count == SnippetLibrary.promotedTitleLength + 1)
    }
}

@Suite("v0.5 パネルのタブ（すべて / 履歴 / ピン留め / 各フォルダ）とキー操作")
struct V05PanelTabTests {
    let folders = SnippetFolder.defaults
    let snippets: [Snippet] = [Snippet(title: "挨拶", body: "こんにちは", folderID: SnippetFolder.phrasesID),
                               Snippet(title: "翻訳", body: "translate", keyword: "yaku", folderID: SnippetFolder.promptsID),
                               Snippet(title: "迷子", body: "x", folderID: UUID())]
    let history: [ClipboardItem] = {
        var a = ClipboardItem.fromText("pinned text")!
        a.pinned = true
        return [a, ClipboardItem.fromText("recent text")!]
    }()

    @Test("タブはフォルダの順に並び、未分類のスニペットがあるときだけ「未分類」を出す")
    func tabs() {
        #expect(PanelTab.tabs(folders: folders, snippets: snippets)
                == [.all, .history, .pinned, .folder(SnippetFolder.phrasesID), .folder(SnippetFolder.promptsID), .unfiled])
        #expect(!PanelTab.tabs(folders: folders, snippets: Array(snippets.prefix(2))).contains(.unfiled))
        #expect(PanelTab.unfiled.label(folders: folders) == "未分類")
        #expect(PanelTab.folder(SnippetFolder.promptsID).label(folders: folders) == "プロンプト")
    }

    @Test("⇥・←→ は端で反対側へ回る。消えたフォルダのタブからは「すべて」へ")
    func shifting() {
        let tabs = PanelTab.tabs(folders: folders, snippets: snippets)
        #expect(PanelTab.all.shifted(by: -1, in: tabs) == .unfiled)
        #expect(PanelTab.unfiled.shifted(by: 1, in: tabs) == .all)
        #expect(PanelTab.pinned.shifted(by: 1, in: tabs) == .folder(SnippetFolder.phrasesID))
        #expect(PanelTab.folder(UUID()).shifted(by: 1, in: tabs) == .all)
    }

    @Test("タブごとの一覧と件数（フォルダ・未分類はスニペットだけ、履歴・ピン留めは履歴だけ）")
    func entries() {
        func ids(_ t: PanelTab, _ q: String = "") -> [String] {
            PanelSearch.entries(query: q, tab: t, snippets: snippets, folders: folders, history: history).map(\.id)
        }
        #expect(ids(.folder(SnippetFolder.phrasesID)) == ["s:" + snippets[0].id.uuidString])
        #expect(ids(.unfiled) == ["s:" + snippets[2].id.uuidString])
        #expect(ids(.history).count == 2 && ids(.history).allSatisfy { $0.hasPrefix("c:") })
        #expect(ids(.pinned) == ["c:" + history[0].id.uuidString])
        #expect(ids(.all).count == 5)
        #expect(ids(.folder(SnippetFolder.promptsID), "yaku").count == 1)
        #expect(ids(.folder(SnippetFolder.phrasesID), "yaku").isEmpty)
        #expect(PanelSearch.count(tab: .folder(SnippetFolder.promptsID), snippets: snippets, folders: folders, history: history) == 1)
        #expect(PanelSearch.count(tab: .all, snippets: snippets, folders: folders, history: history) == 5)
    }

    @Test("起動オプションの名前からタブを決める（folder:番号）")
    func parse() {
        #expect(PanelTab.parse("history", folders: folders) == .history)
        #expect(PanelTab.parse("folder:2", folders: folders) == .folder(SnippetFolder.promptsID))
        #expect(PanelTab.parse("folder:9", folders: folders) == nil)
    }

    @Test("⌘S は保存、⌃1〜⌃9 はタブへ直接、←→ は検索欄が空のときだけタブの切り替え")
    func keys() {
        #expect(PanelKeyCommand.from(keyCode: 0x01, modifiers: .command) == .saveToSnippets)
        #expect(PanelKeyCommand.from(keyCode: 0x12, modifiers: .control) == .selectTab(1))
        #expect(PanelKeyCommand.from(keyCode: 0x5C, modifiers: .control) == .selectTab(9)) // テンキーの 9
        #expect(PanelKeyCommand.from(keyCode: 0x7C, modifiers: [], queryEmpty: true) == .nextScope)
        #expect(PanelKeyCommand.from(keyCode: 0x7B, modifiers: [], queryEmpty: true) == .previousScope)
        #expect(PanelKeyCommand.from(keyCode: 0x7C, modifiers: [], queryEmpty: false) == nil) // 入力中は文字のカーソル移動
        #expect(PanelKeyCommand.from(keyCode: 0x12, modifiers: .command) == .quickCopy(1)) // ⌘1〜9 は従来どおり
    }

    @Test("フォルダを開くショートカット: フォルダが消えたら実行しない。表示名にフォルダ名を入れる")
    func openFolderAction() throws {
        var s = AppSettings(bindings: [])
        let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x6A), action: .openSnippetFolder(id: SnippetFolder.promptsID))
        s.bindings = [b]
        #expect(ShortcutValidator.isRunnable(b, in: s))
        #expect(b.action.label(folders: s.snippetFolders) == "スニペットフォルダ「プロンプト」を開く")
        #expect(b.usesV05Features)
        s.snippetFolders.removeAll { $0.id == SnippetFolder.promptsID }
        #expect(!ShortcutValidator.isRunnable(b, in: s))
        let back = try JSONDecoder().decode(ShortcutBinding.self, from: JSONEncoder().encode(b))
        #expect(back == b)
    }
}

// MARK: - JSON / Clipy XML の入出力

@Suite("v0.5 スニペットの書き出し・取り込み（JSON・Clipy の snippets.xml・XXE の防止）")
struct V05SnippetTransferTests {
    static let clipy = """
    <?xml version="1.0" encoding="UTF-8"?>
    <folders>
      <folder>
        <title>メール</title>
        <snippets>
          <snippet><title>お礼</title><content>ありがとうございます &amp; よろしく</content></snippet>
          <snippet><title></title><content><![CDATA[<b>太字</b>
    2 行目]]></content></snippet>
        </snippets>
      </folder>
      <folder>
        <title>定型文</title>
        <snippets><snippet><title>住所</title><content>東京都</content></snippet></snippets>
      </folder>
    </folders>
    """

    @Test("Clipy の snippets.xml を、フォルダとスニペットとして読む（エンティティ・CDATA・空のタイトル）")
    func clipyParse() throws {
        let p = try ClipyXML.parse(Data(Self.clipy.utf8)).get()
        #expect(p.source == .clipy)
        #expect(p.folders.map(\.title) == ["メール", "定型文"])
        #expect(p.snippets.count == 3)
        #expect(p.snippets[0].body == "ありがとうございます & よろしく")
        #expect(p.snippets[1].body == "<b>太字</b>\n2 行目")
        #expect(p.snippets[1].title == "<b>太字</b>") // 空のタイトルは本文の最初の行
        #expect(p.snippets[0].folderID == p.folders[0].id && p.snippets[2].folderID == p.folders[1].id)
        // 種類を見分ける入口からも読める
        #expect(try SnippetTransfer.parse(Data(Self.clipy.utf8)).get().snippets.count == 3)
    }

    @Test("外部エンティティ（XXE）・エンティティの宣言・DOCTYPE を含む XML は読まない（小文字・空白入りも）")
    func xxe() {
        let xxe = """
        <?xml version="1.0"?>
        <!DOCTYPE folders [<!ENTITY xxe SYSTEM "file:///etc/passwd">]>
        <folders><folder><title>&xxe;</title><snippets/></folder></folders>
        """
        #expect(ClipyXML.parse(Data(xxe.utf8)) == .failure(.unsafeXML))
        let laughs = """
        <?xml version="1.0"?>
        <!doctype lolz [<!entity lol "lol"><!entity lol2 "&lol;&lol;&lol;&lol;">]>
        <folders><folder><title>&lol2;</title></folder></folders>
        """
        #expect(ClipyXML.parse(Data(laughs.utf8)) == .failure(.unsafeXML))
        #expect(SnippetTransfer.parse(Data(xxe.utf8)) == .failure(.unsafeXML))
        // UTF-16（NUL を含む）は宣言の検査をすり抜けうるので読まない
        let utf16 = Self.clipy.data(using: .utf16) ?? Data()
        #expect(ClipyXML.parse(utf16) == .failure(.unsafeXML))
    }

    @Test("壊れた XML・Clipy の形でない XML・知らない JSON は読まない")
    func invalid() {
        #expect(ClipyXML.parse(Data("<folders><folder>".utf8)) == .failure(.invalidContent))
        #expect(ClipyXML.parse(Data("<plist><dict/></plist>".utf8)) == .failure(.invalidContent))
        #expect(SnippetTransfer.parse(Data(#"{"format":"other"}"#.utf8)) == .failure(.unknownFormat))
        #expect(SnippetTransfer.parse(Data(#"{"format":"work-keying.snippets","formatVersion":9}"#.utf8)) == .failure(.unsupportedVersion(9)))
        let deep = String(repeating: "<a>", count: 20) + String(repeating: "</a>", count: 20)
        #expect(ClipyXML.parse(Data(("<folders>" + deep + "</folders>").utf8)) == .failure(.tooMany))
        #expect(SnippetTransfer.parse(Data(count: SettingsTransfer.maxFileBytes + 1)) == .failure(.tooLarge))
    }

    @Test("JSON に書き出して読み戻すと同じフォルダとスニペット")
    func jsonRoundTrip() throws {
        let sn = [Snippet(title: "a", body: "1", tags: ["x"], folderID: SnippetFolder.phrasesID), Snippet(title: "b", body: "2")]
        let data = try SnippetTransfer.export(folders: SnippetFolder.defaults, snippets: sn, appVersion: "0.5.0")
        let p = try SnippetTransfer.parse(data).get()
        #expect(p.source == .workKeying)
        #expect(p.folders == SnippetFolder.defaults)
        #expect(p.snippets == sn)
    }

    @Test("取り込みは追加だけ: 同じ名前のフォルダへ入れ、同じ内容は足さず、ID が重なれば振り直す。今のものは変えない")
    func plan() throws {
        let p = try ClipyXML.parse(Data(Self.clipy.utf8)).get()
        let existing = Snippet(title: "住所", body: "東京都", folderID: SnippetFolder.phrasesID)
        let plan = SnippetTransfer.plan(p, currentFolders: SnippetFolder.defaults, currentSnippets: [existing])
        #expect(plan.folders.map(\.title) == ["定型文", "プロンプト", "メール"])
        #expect(plan.report.addedFolders == 1)
        #expect(plan.report.addedSnippets == 2)
        #expect(plan.report.skippedDuplicates == 1) // 定型文の「住所」は既にある
        #expect(plan.snippets.first == existing)
        #expect(plan.snippets.dropFirst().allSatisfy { $0.folderID == plan.folders[2].id })
        // 同じファイルをもう一度読んでも増えない
        let again = SnippetTransfer.plan(p, currentFolders: plan.folders, currentSnippets: plan.snippets)
        #expect(again.report.addedSnippets == 0 && again.report.addedFolders == 0)
        // 設定の取り込みと同じ確定の仕組みへ渡す計画（ルールは変えない）
        let rules = [ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .showPanel)]
        let ip = SnippetTransfer.importPlan(plan, currentBindings: rules)
        var s = AppSettings(bindings: rules)
        var sn: [Snippet] = []
        SettingsTransfer.apply(ip, to: &s, snippets: &sn)
        #expect(s.bindings == rules && s.snippetFolders == plan.folders && sn == plan.snippets)
    }

    @Test("Work Keying の設定ファイルからもスニペットとフォルダを読める")
    func fromSettingsExport() throws {
        var s = AppSettings(bindings: [])
        s.snippetFolders = SnippetFolder.defaults
        let data = try SettingsTransfer.export(settings: s, snippets: Snippet.defaults, appVersion: "0.5.0")
        let p = try SnippetTransfer.parse(data).get()
        #expect(p.source == .workKeyingSettings)
        #expect(p.folders.count == 2 && p.snippets.count == Snippet.defaults.count)
    }

    @Test("設定の書き出し・取り込みもフォルダを運ぶ。追加では同じ名前のフォルダに合わせ、フォルダを開くルールの参照も付け替える")
    func settingsTransferFolders() throws {
        var src = AppSettings(bindings: [])
        let team = SnippetFolder(title: "社内")
        src.snippetFolders = [team]
        src.bindings = [ShortcutBinding(combo: KeyCombo(keyCode: 0x6A), action: .openSnippetFolder(id: team.id))]
        let data = try SettingsTransfer.export(settings: src, snippets: [Snippet(title: "a", body: "b", folderID: team.id)], appVersion: "0.5.0")
        let e = try SettingsTransfer.parse(data).get()
        #expect(e.formatVersion == 3)
        // 取り込む側に同じ名前（大文字小文字・全角半角違い）のフォルダがある
        var dst = AppSettings(bindings: [])
        let mine = SnippetFolder(title: "社内")
        dst.snippetFolders = [mine]
        let plan = SettingsTransfer.plan(e, current: dst, currentSnippets: [], mode: .merge)
        #expect(plan.snippetFolders == [mine])
        #expect(plan.snippets.first?.folderID == mine.id)
        #expect(plan.bindings.first?.action == .openSnippetFolder(id: mine.id))
        #expect(plan.bindings.first?.enabled == true)
        // 置き換えでは、ファイルのフォルダに置き換わる
        let replaced = SettingsTransfer.plan(e, current: dst, currentSnippets: [], mode: .replace)
        #expect(replaced.snippetFolders.map(\.title) == ["社内"])
    }

    @Test("v0.4 の書き出しファイル（フォルダの項目なし）を置き換えで読んでも、今のフォルダは残る")
    func v04ExportKeepsFolders() throws {
        let old = SettingsExport(appVersion: "0.4.0", exportedAt: Date(timeIntervalSince1970: 0), bindings: [], snippets: [Snippet(title: "a", body: "b")])
        let plan = SettingsTransfer.plan(old, current: AppSettings(), currentSnippets: [], mode: .replace)
        #expect(plan.snippetFolders == SnippetFolder.defaults)
        #expect(plan.snippets.first?.folderID == nil)
    }

    @Test("形式 4 以降（未来の版）の設定ファイルは読まない")
    func futureFormat() {
        let json = #"{"format":"work-keying.settings-export","formatVersion":4,"appVersion":"9","exportedAt":"2026-12-01T00:00:00Z","bindings":[],"snippets":[]}"#
        #expect(SettingsTransfer.parse(Data(json.utf8)) == .failure(.unsupportedVersion(4)))
    }
}
