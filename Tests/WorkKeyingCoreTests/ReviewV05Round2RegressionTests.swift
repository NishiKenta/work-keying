import CoreGraphics
import Foundation
import Testing
@testable import WorkKeyingCore

// v0.5.0 追加仕上げ: 選んだら即ペースト（Instant Paste）と、第2回独立レビュー（重大1・中7・軽微1）の回帰テスト。
// 中7（scripts/export-oss.sh のメール監査）はシェルの自己テスト（export-oss.sh の中）で確かめる。

// MARK: - Instant Paste

@Suite("v0.5 Instant Paste: 選んだら即ペースト（モード・パネルのキー操作）")
struct InstantPasteModeTests {
    @Test("自動ペーストが ON なら貼り付け、⌥（コピーのみ）・OFF ならコピーだけ")
    func mode() {
        #expect(InstantPaste.mode(autoPasteEnabled: true, copyOnlyRequested: false) == .paste)
        #expect(InstantPaste.mode(autoPasteEnabled: true, copyOnlyRequested: true) == .copyOnly)
        #expect(InstantPaste.mode(autoPasteEnabled: false, copyOnlyRequested: false) == .copyOnly)
    }

    @Test("設定の既定は ON。v0.5 より前の設定ファイル（項目なし）も ON として読み、OFF は保存して読み戻せる")
    func settingDefault() throws {
        #expect(AppSettings().autoPaste)
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"historyLimit": 100}"#.utf8))
        #expect(old.autoPaste)
        var s = AppSettings()
        s.autoPaste = false
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        #expect(!back.autoPaste)
    }

    @Test("↩ = 貼り付け、⌥↩ = コピーのみ、⇧↩ = 書式なしで貼り付け、⌃↩ = 空白を除いて貼り付け、⌘1〜9 = 即貼り付け、⌥⌘1〜9 = コピーのみ")
    func keys() {
        for code: UInt16 in [0x24, 0x4C] {
            #expect(PanelKeyCommand.from(keyCode: code, modifiers: []) == .commit(.none))
            #expect(PanelKeyCommand.from(keyCode: code, modifiers: .option) == .copyOnly(.none))
            #expect(PanelKeyCommand.from(keyCode: code, modifiers: [.shift, .option]) == .copyOnly(.plain))
            #expect(PanelKeyCommand.from(keyCode: code, modifiers: .shift) == .commit(.plain))
            #expect(PanelKeyCommand.from(keyCode: code, modifiers: .control) == .commit(.trimmed))
        }
        #expect(PanelKeyCommand.from(keyCode: 0x12, modifiers: .command) == .quickCopy(1))
        #expect(PanelKeyCommand.from(keyCode: 0x12, modifiers: [.command, .option]) == .quickCopyOnly(1))
        #expect(PanelKeyCommand.from(keyCode: UInt16(KeyCode.keypad9), modifiers: [.command, .option]) == .quickCopyOnly(9))
        // パネルの表示中は、同じキーのグローバルショートカットよりパネルの操作を優先する（⌥⌘3 も対象）
        #expect(PanelKeyCommand.from(combo: KeyCombo(keyCode: 0x14, modifiers: KeyCombo.cmd | KeyCombo.option)) == .quickCopyOnly(3))
    }

    @Test("HUD の完了メッセージ（貼り付けたとき）")
    func messages() {
        #expect(TextTransform.none.pastedMessage == "貼り付けました")
        #expect(TextTransform.plain.pastedMessage.contains("書式なし"))
        #expect(InstantPaste.Fallback.requested.message == nil)
    }

    @Test("⌘V は、キー送出のルール（トリガー・送るキー）では引き続き使えない。自動ペーストの ⌘V は予約キーそのもの")
    func reservedStays() {
        #expect(InstantPaste.combo == KeyCombo(keyCode: 0x09, modifiers: KeyCombo.cmd))
        #expect(ShortcutValidator.sendRejection(InstantPaste.combo) != nil)
        var s = AppSettings(bindings: [])
        let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x6A), action: .sendKeys(InstantPaste.combo))
        s.bindings = [b]
        #expect(!ShortcutValidator.isRunnable(b, in: s))
        let seq = ShortcutBinding(combo: KeyCombo(keyCode: 0x6A), action: .sendKeys([KeyCombo(keyCode: 0x00, modifiers: KeyCombo.cmd), InstantPaste.combo]))
        s.bindings = [seq]
        #expect(!ShortcutValidator.isRunnable(seq, in: s))
    }
}

@Suite("v0.5 Instant Paste: 送る前の安全ガード（元のアプリへ戻ったことを確かめてから ⌘V。だめならコピーだけ）")
struct InstantPasteGuardTests {
    let own: Int32 = 500
    let a = InstantPaste.Origin(pid: 100, bundleID: "com.example.editor", name: "Editor")

    func snap(origin: InstantPaste.Origin?? = nil, running: Bool = true, bundleNow: String? = "com.example.editor",
              front: Int32? = 100, focused: Int32? = 100, ownKey: Bool = false, trusted: Bool = true, blocked: Bool = false,
              clipboard: Bool = true, window: Bool = true) -> InstantPaste.Snapshot {
        InstantPaste.Snapshot(origin: origin ?? a, originRunning: running, originBundleIDNow: bundleNow, frontPID: front,
                              focusedPID: focused, ownPID: own, ownWindowIsKey: ownKey, accessibilityTrusted: trusted, blocked: blocked,
                              clipboardUnchanged: clipboard, focusedWindowUnchanged: window)
    }

    @Test("元のアプリが前面のままで、キー入力も戻っていれば、そのアプリへ貼り付ける")
    func pastes() {
        #expect(InstantPaste.decide(snap(), attempt: 0) == .paste(pid: 100))
        // アクセシビリティでフォーカスが分からなくても、前面のアプリが元のアプリなら貼り付ける
        #expect(InstantPaste.decide(snap(focused: nil), attempt: 0) == .paste(pid: 100))
    }

    @Test("パネルを開く前の前面が分からない・Work Keying 自身（設定画面など）ならコピーだけ")
    func origin() {
        #expect(InstantPaste.decide(snap(origin: .some(nil)), attempt: 0) == .copyOnly(.noOrigin))
        let me = InstantPaste.Origin(pid: own, bundleID: "io.example.self")
        #expect(InstantPaste.decide(snap(origin: me, bundleNow: "io.example.self", front: own, focused: own), attempt: 0) == .copyOnly(.originIsSelf))
    }

    @Test("元のアプリが終了した・PID が別のアプリに使い回されたらコピーだけ")
    func terminated() {
        #expect(InstantPaste.decide(snap(running: false), attempt: 0) == .copyOnly(.originTerminated))
        #expect(InstantPaste.decide(snap(bundleNow: "com.example.other"), attempt: 0) == .copyOnly(.originTerminated))
        // Bundle ID の大文字・小文字の違いは同じアプリ
        #expect(InstantPaste.decide(snap(bundleNow: "COM.example.Editor"), attempt: 0) == .paste(pid: 100))
    }

    @Test("別のアプリへ切り替えた・キー入力の受け取り先が別のアプリならコピーだけ（誤爆しない）")
    func frontChanged() {
        #expect(InstantPaste.decide(snap(front: 200, focused: 200), attempt: 0) == .copyOnly(.frontChanged))
        #expect(InstantPaste.decide(snap(front: nil), attempt: 0) == .copyOnly(.frontChanged))
        // 前面は元のアプリのまま、入力は Spotlight など別のプロセス
        #expect(InstantPaste.decide(snap(focused: 300), attempt: 0) == .copyOnly(.frontChanged))
    }

    @Test("Work Keying が前面になった・パネルがキーのまま戻らないならコピーだけ。戻るまでは少し待つ")
    func selfFront() {
        #expect(InstantPaste.decide(snap(front: own, focused: own), attempt: 0) == .copyOnly(.selfFront))
        #expect(InstantPaste.decide(snap(focused: own, ownKey: true), attempt: 0) == .wait)
        #expect(InstantPaste.decide(snap(focused: own), attempt: 3) == .wait)
        #expect(InstantPaste.decide(snap(focused: own), attempt: InstantPaste.maxAttempts - 1) == .copyOnly(.selfFront))
        // 待っている間に戻れば貼り付ける
        #expect(InstantPaste.decide(snap(), attempt: 4) == .paste(pid: 100))
    }

    @Test("アクセシビリティ未許可・一時停止 / 素通し / 学習中はコピーだけ")
    func permissionAndPause() {
        #expect(InstantPaste.decide(snap(trusted: false), attempt: 0) == .copyOnly(.accessibility))
        #expect(InstantPaste.decide(snap(blocked: true), attempt: 0) == .copyOnly(.blocked))
    }

    @Test("書き込んだ後に別のコピーがあった・元のアプリのウィンドウが変わったら貼り付けない")
    func clipboardAndWindow() {
        #expect(InstantPaste.decide(snap(clipboard: false), attempt: 0) == .copyOnly(.clipboardChanged))
        #expect(InstantPaste.decide(snap(window: false), attempt: 0) == .copyOnly(.focusChanged))
    }

    @Test("コピーだけにした理由は、利用者が選んだとき以外すべて知らせる")
    func fallbackMessages() {
        let all: [InstantPaste.Fallback] = [.noOrigin, .originIsSelf, .originTerminated, .frontChanged, .selfFront, .accessibility,
                                            .blocked, .superseded, .sendFailed, .clipboardChanged, .focusChanged]
        #expect(all.allSatisfy { $0.message?.isEmpty == false })
    }

    @Test("貼り付けの待ちは、新しい操作・一時停止の取り消しで送らない（複数キーの送出と同じ枠で扱う）")
    func supersededByNewAction() {
        var g = KeySequenceGate()
        let paste = g.begin(bindingID: UUID(), destination: nil)
        #expect(g.isCurrent(paste))
        g.willSend(.newAction) // 例: 待っている間に別のショートカットで単発のキーを送った
        #expect(!g.isCurrent(paste))
        let again = g.begin(bindingID: UUID(), destination: nil)
        g.cancelAll() // 例: 一時停止
        #expect(!g.isCurrent(again))
    }
}

@Suite("v0.5 Instant Paste: 貼り付けたスニペットを履歴に重複して積まない")
struct InstantPasteHistoryTests {
    @Test("Work Keying が書いた世代は、履歴の取り込みで自分の書き込みとして読み飛ばす")
    func ownWriteSkipped() throws {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("before"))
        let copier = ClipboardCopier(pasteboard: pb)
        guard case .ready(let p) = copier.prepare(.snippet(Snippet(title: "挨拶", body: "こんにちは")), hints: noHints, excluded: []) else {
            Issue.record("準備できない")
            return
        }
        guard case .copied(let gen) = copier.write(p) else { Issue.record("書けない"); return }
        let outcome = ClipboardCapture.capture(from: pb, lastChangeCount: gen - 1, hints: noHints, options: CaptureOptions(excludedBundleIDs: []))
        #expect(outcome == .ignored(changeCount: gen, reason: "own"))
    }
}

// MARK: - 重大1 押下の宛先とアプリの範囲

@Suite("v0.5 第2回 重大1: 長押し・ダブルタップは、押下の宛先を発動まで保ち、発動時に宛先とアプリの範囲を照合する")
struct ReviewV05R2FireTests {
    let id = UUID()
    let appA: Int32 = 100
    let appB: Int32 = 200
    let onlyA = AppScope(mode: .only, apps: [ScopedApp(bundleID: "com.example.a", name: "A")])

    @Test("長押しを A で始めて 0.35 秒以内に B へ切り替えても、宛先は押した時点の A のまま")
    func originKept() {
        var m = TriggerGestureMachine()
        #expect(m.press(id, style: .longPress, now: 0, origin: appA).isEmpty)
        #expect(m.expire(id, style: .longPress, now: TriggerTiming.longPressDuration) == [.fire])
        #expect(m.origin(id) == appA)
    }

    @Test("A 専用のルールは、発動時に前面が B（範囲外）なら発動しない（以前は B へ 3 キーを送った）")
    func outOfScope() {
        #expect(FirePolicy.decide(style: .longPress, scope: onlyA, origin: appA, currentTarget: appB, frontmostBundleID: "com.example.b")
                == .outOfScope)
    }

    @Test("範囲内でも、押下の宛先と今の受け取り先が違えば発動しない。同じなら押下の宛先を送り先にする")
    func destination() {
        #expect(FirePolicy.decide(style: .longPress, scope: .all, origin: appA, currentTarget: appB, frontmostBundleID: "com.example.b")
                == .destinationChanged)
        #expect(FirePolicy.decide(style: .longPress, scope: onlyA, origin: appA, currentTarget: appA, frontmostBundleID: "com.example.a")
                == .fire(destination: appA))
        #expect(FirePolicy.decide(style: .doubleTap, scope: .all, origin: nil, currentTarget: appA, frontmostBundleID: nil)
                == .destinationChanged)
    }

    @Test("単押しは押した瞬間に発動するので、範囲だけを確かめる")
    func single() {
        #expect(FirePolicy.decide(style: .single, scope: .all, origin: nil, currentTarget: appA, frontmostBundleID: nil) == .fire(destination: appA))
        #expect(FirePolicy.decide(style: .single, scope: onlyA, origin: nil, currentTarget: appB, frontmostBundleID: "com.example.b") == .outOfScope)
    }

    @Test("ダブルタップの宛先は、発動した 2 回目の押下の宛先")
    func doubleTapOrigin() {
        var m = TriggerGestureMachine()
        _ = m.press(id, style: .doubleTap, now: 0, origin: appA)
        #expect(m.press(id, style: .doubleTap, now: 0.1, origin: appB) == [.fire])
        #expect(m.origin(id) == appB)
    }

    @Test("複数キーの送出は、押下の宛先（A）を送り先として固定する。始める時点で B なら 1 つ目も送らない")
    func sequenceFixedToOrigin() {
        var g = KeySequenceGate()
        let r = g.begin(bindingID: id, destination: appA)
        #expect(g.check(r, blocked: false, ruleCurrent: true, destination: appB) == .cancel(.destinationChanged))
        #expect(g.check(r, blocked: false, ruleCurrent: true, destination: appA) == .send)
        // 各ステップの「ルールが今も実行できるか」には範囲の判定も入る（範囲外へ移ったら ruleChanged で止まる）
        #expect(g.check(r, blocked: false, ruleCurrent: onlyA.allows(frontmostBundleID: "com.example.b"), destination: appA) == .cancel(.ruleChanged))
    }
}

// MARK: - 中1 新しい操作の入口での取り消し

@Suite("v0.5 第2回 中1: 単発の送出などの新しい操作は、実行中の複数キーの送出を取り消す")
struct ReviewV05R2NewActionTests {
    @Test("F13 → F14 → F15 の最初のキーの直後に単発の F19 を送ると、残りの F14・F15 は送らない")
    func singleCancelsSequence() {
        var g = KeySequenceGate()
        var sent: [String] = []
        let run = g.begin(bindingID: UUID(), destination: 1)
        if g.check(run, blocked: false, ruleCurrent: true, destination: 1) == .send { g.willSend(.step); sent.append("F13") }
        g.willSend(.newAction); sent.append("F19") // 単発の送出（KeyOutput.sendOnce の入口）
        for k in ["F14", "F15"] where g.check(run, blocked: false, ruleCurrent: true, destination: 1) == .send {
            g.willSend(.step)
            sent.append(k)
        }
        #expect(sent == ["F13", "F19"])
        #expect(g.check(run, blocked: false, ruleCurrent: true, destination: 1) == .cancel(.superseded))
    }

    @Test("ステップの送出は、自分の送出を取り消さない")
    func stepKeeps() {
        var g = KeySequenceGate()
        let run = g.begin(bindingID: UUID(), destination: 1)
        g.willSend(.step)
        #expect(g.isCurrent(run))
    }
}

// MARK: - 中2 学習送信

@Suite("v0.5 第2回 中2: 学習送信は、一時停止・素通し・録音中に始めず、宛先が分からなければ送らない")
struct ReviewV05R2TeachTests {
    let f19 = KeyCombo(keyCode: 0x50)
    let owner = UUID()

    func context(front: Int32? = 100, bundle: String? = "com.example.voice", stopped: Bool = false, expected: String? = nil) -> TeachSession.Context {
        TeachSession.Context(frontPID: front, frontBundleID: bundle, ownPID: 500, stopped: stopped, expectedBundleID: expected)
    }

    @Test("一時停止・素通し・キーの記録の間は始めない")
    func doesNotStart() {
        var t = TeachSession()
        let refused = t.start(owner: owner, combo: f19, now: 0, stopped: true)
        #expect(!refused && !t.isRunning)
        let started = t.start(owner: owner, combo: f19, now: 0, stopped: false)
        #expect(started && t.isRunning)
    }

    @Test("カウントダウン中に一時停止したら、時刻になっても送らない")
    func stoppedAtFire() {
        var t = TeachSession()
        t.start(owner: owner, combo: f19, now: 0, stopped: false)
        #expect(!t.isDue(now: 1))
        #expect(t.isDue(now: 3))
        #expect(t.tick(now: 3, context: context(stopped: true)) == .skippedStopped(f19))
        #expect(!t.isRunning)
    }

    @Test("前面の PID が分からない（nil）ときは送らない。前面が Work Keying 自身でも送らない")
    func unknownTarget() {
        var t = TeachSession()
        t.start(owner: owner, combo: f19, now: 0, stopped: false)
        #expect(t.tick(now: 3, context: context(front: nil)) == .skippedUnknownTarget(f19))
        t.start(owner: owner, combo: f19, now: 0, stopped: false)
        #expect(t.tick(now: 3, context: context(front: 500)) == .skippedSelf(f19))
    }

    @Test("音声入力の相手が決まっていれば、前面がそのアプリのときだけ送る")
    func expectedApp() {
        var t = TeachSession()
        t.start(owner: owner, combo: f19, now: 0, stopped: false)
        #expect(t.tick(now: 3, context: context(bundle: "com.example.other", expected: "com.example.voice")) == .skippedOtherApp(f19))
        t.start(owner: owner, combo: f19, now: 0, stopped: false)
        #expect(t.tick(now: 3, context: context(bundle: "com.example.Voice", expected: "com.example.voice")) == .fire(f19))
        t.start(owner: owner, combo: f19, now: 0, stopped: false)
        #expect(t.tick(now: 3, context: context(expected: nil)) == .fire(f19))
    }
}

// MARK: - 中3 セッション由来の修飾キー

@Suite("v0.5 第2回 中3: HID 状態を持たないリマップの修飾キーは、セッションのフラグで押下を追跡する")
struct ReviewV05R2SessionModifierTests {
    let rOpt = KeyCode.rightOption

    @Test("セッションの段階だけで押された右⌥ は、HID が 0 でも最初の確認で切れない。セッションでも離されたら外す")
    func sessionOnly() {
        var s = CursorSpeedState()
        s.modifier(rOpt, isDown: true, hidBacked: false)
        #expect(s.sessionOnly == [rOpt])
        s.reconcile(hidDown: { _ in false }, sessionDown: { _ in true })
        #expect(s.pressed == [rOpt])
        s.reconcile(hidDown: { _ in false }, sessionDown: { _ in false })
        #expect(s.pressed.isEmpty && s.sessionOnly.isEmpty)
    }

    @Test("HID 由来の押下は、従来どおり HID の状態で取りこぼしを確かめる（合成の印の除外も維持）")
    func hidBacked() {
        var s = CursorSpeedState()
        s.modifier(rOpt, isDown: true, hidBacked: true)
        s.reconcile(hidDown: { _ in false }, sessionDown: { _ in true }) // Work Keying 自身の合成ホールドでセッションが立っていても
        #expect(s.pressed.isEmpty)
    }

    @Test("離した flagsChanged・リセットで、セッション由来の記録も消える")
    func cleared() {
        var s = CursorSpeedState()
        s.modifier(rOpt, isDown: true, hidBacked: false)
        s.modifier(rOpt, isDown: false)
        #expect(s.sessionOnly.isEmpty)
        s.modifier(rOpt, isDown: true, hidBacked: false)
        s.reset()
        #expect(s.sessionOnly.isEmpty && s.pressed.isEmpty)
    }

    @Test("セッションのフラグの読み取り（左右のビットで判定）")
    func sessionFlags() {
        let rightOptionFlags: UInt64 = 0x80000 | 0x40
        #expect(ModifierKeyState.isDown(rOpt, flags: rightOptionFlags))
        #expect(!ModifierKeyState.isDown(rOpt, flags: 0))
    }
}

// MARK: - 中4 遅れて届いた離脱

@Suite("v0.5 第2回 中4: 取りこぼし回復の後に遅れて届いた本来の key-up は、前面のアプリへ通さない")
struct ReviewV05R2StaleReleaseTests {
    let code = KeyCode.keypad0

    @Test("押下を捕捉 → 物理の離脱を照会して解除 → 遅れて届いた key-up は止める（以前は .pass で前面へ届いた）")
    func staleReleaseSwallowed() {
        var c = KeyCaptureState<UInt32>()
        guard case .captured = c.keyDown(code, enabled: true, match: { code }) else { Issue.record("取り込む"); return }
        let freed = c.forget { _ in true }
        #expect(freed == [code])
        #expect(c.isEmpty)
        #expect(c.staleCodes == [code])
        guard case .staleRelease = c.keyUp(code) else { Issue.record("遅れた離脱を通した"); return }
        // 2 回目以降の離脱（対になる押下が無い）は、元どおり通す
        guard case .pass = c.keyUp(code) else { Issue.record("通すはず"); return }
        #expect(c.staleCodes.isEmpty)
    }

    @Test("離脱を待っている間の新しい押下は、新しい押下として扱う（古い押下の離脱と混同しない）")
    func newPressIsNew() {
        var c = KeyCaptureState<UInt32>()
        _ = c.keyDown(code, enabled: true, match: { code })
        c.forget { _ in true }
        guard case .captured = c.keyDown(code, enabled: true, match: { code }) else { Issue.record("新しい押下を取り込む"); return }
        guard case .released = c.keyUp(code) else { Issue.record("新しい押下の離脱"); return }
        // 取り込まない設定（素通しなど）での新しい押下は通し、その離脱も通す
        _ = c.keyDown(code, enabled: true, match: { code })
        c.forget { _ in true }
        guard case .pass = c.keyDown(code, enabled: false, match: { nil }) else { Issue.record("通す"); return }
        guard case .pass = c.keyUp(code) else { Issue.record("通した押下の離脱は通す"); return }
    }

    @Test("タップの無効化（reset）の後の離脱は通す（無効化の間の押下がアプリへ届いているかもしれず、止めると押しっぱなしになる）")
    func resetThenRelease() {
        var c = KeyCaptureState<UInt32>()
        _ = c.keyDown(code, enabled: true, match: { code })
        c.forget { _ in true }
        let lost = c.reset()
        #expect(lost.isEmpty && c.staleCodes.isEmpty)
        guard case .pass = c.keyUp(code) else { Issue.record("通す"); return }
    }
}

// MARK: - 中5 XML 宣言

@Suite("v0.5 第2回 中5: XML 宣言は固定長に頼らず終端まで調べ、終端なし・UTF-8 以外を拒否する")
struct ReviewV05R2XMLDeclarationTests {
    let body = "<folders><folder><title>F</title><snippets><snippet><title>挨拶</title><content>こんにちは</content></snippet></snippets></folder></folders>"

    @Test("512 バイトを超える長い宣言でも、ISO-8859-1 なら拒否する（以前は文字化けしたまま成功した）")
    func longDeclaration() {
        let pad = String(repeating: " ", count: 700)
        let xml = "<?xml version=\"1.0\"\(pad)encoding=\"ISO-8859-1\"?>\n" + body
        #expect(ClipyXML.parse(Data(xml.utf8)) == .failure(.unsupportedEncoding("ISO-8859-1")))
        let utf8 = "<?xml version=\"1.0\"\(pad)encoding=\"UTF-8\"?>\n" + body
        #expect((try? ClipyXML.parse(Data(utf8.utf8)).get().snippets.first?.body) == "こんにちは")
    }

    @Test("宣言の終端（?>）が無い・encoding の書き方が壊れている XML は拒否する")
    func malformed() {
        #expect(ClipyXML.parse(Data("<?xml version=\"1.0\" encoding=\"UTF-8\"".utf8)) == .failure(.invalidContent))
        #expect(ClipyXML.declaration(Data("<?xml version=\"1.0\" encoding=ISO-8859-1?><a/>".utf8)) == .malformed)
        #expect(ClipyXML.parse(Data(("<?xml version=\"1.0\" encoding=ISO-8859-1?>" + body).utf8)) == .failure(.invalidContent))
    }

    @Test("UTF-8 でないバイト列は拒否する")
    func nonUTF8() {
        var d = Data("<?xml version=\"1.0\"?>".utf8)
        d.append(contentsOf: [0x3C, 0x61, 0x3E, 0xFF, 0xFE, 0x3C, 0x2F, 0x61, 0x3E])
        #expect(ClipyXML.parse(d) == .failure(.unsafeXML))
        #expect(ClipyXML.declaration(d) == .malformed)
    }

    @Test("宣言と処理命令（<?xml-stylesheet …?>）を区別する。宣言なし・encoding なしの宣言は UTF-8 として読む")
    func processingInstruction() {
        #expect(ClipyXML.declaration(Data("<?xml-stylesheet href=\"a.css\"?><a/>".utf8)) == .none)
        #expect(ClipyXML.declaration(Data("<?xml version=\"1.0\"?><a/>".utf8)) == .declared(encoding: nil))
        #expect(ClipyXML.declaration(Data("<?xml version='1.0' encoding = 'utf-8' ?><a/>".utf8)) == .declared(encoding: "utf-8"))
        #expect(ClipyXML.declaration(Data("<a/>".utf8)) == .none)
    }
}

// MARK: - 中6 JSON の復元

@Suite("v0.5 第2回 中6: 同じタイトル・本文でキーワード・タグが違う項目も、書き出し → 取り込みで落ちない")
struct ReviewV05R2RestoreTests {
    let folder = SnippetFolder(title: "返信")

    @Test("2 件とも書き出せて、空のライブラリへの取り込み計画でも 2 件とも戻る")
    func distinctMetadata() throws {
        let a = Snippet(title: "挨拶", body: "こんにちは", keyword: "aisatsu", tags: ["社外"], folderID: folder.id)
        let b = Snippet(title: "挨拶", body: "こんにちは", keyword: "hello", tags: ["社内"], folderID: folder.id)
        let data = try SnippetTransfer.export(folders: [folder], snippets: [a, b], appVersion: "0.5.0")
        let parsed = try SnippetTransfer.parse(data).get()
        let plan = SnippetTransfer.plan(parsed, currentFolders: [], currentSnippets: [])
        #expect(plan.report.addedSnippets == 2 && plan.report.skippedDuplicates == 0)
        #expect(Set(plan.snippets.map(\.keyword)) == ["aisatsu", "hello"])
        // 同じファイルをもう一度取り込むと、どちらも既にあるので足さない（追加モードの重複判定）
        let again = SnippetTransfer.plan(parsed, currentFolders: plan.folders, currentSnippets: plan.snippets)
        #expect(again.report.addedSnippets == 0 && again.report.skippedDuplicates == 2)
    }

    @Test("まったく同じ内容の 2 件（ID だけ違う）も、書き出して取り込めば 2 件に戻る（ファイルの中の別々の項目は両方残す）")
    func identicalPair() throws {
        let a = Snippet(title: "定型", body: "よろしくお願いします")
        let b = Snippet(title: "定型", body: "よろしくお願いします")
        let data = try SnippetTransfer.export(folders: [], snippets: [a, b], appVersion: "0.5.0")
        let plan = SnippetTransfer.plan(try SnippetTransfer.parse(data).get(), currentFolders: [], currentSnippets: [])
        #expect(plan.snippets.map(\.id) == [a.id, b.id])
    }

    @Test("削除済みのフォルダを指すスニペットがあっても書き出せる（取り込むと未分類として戻る）")
    func orphanFolderExport() throws {
        let orphan = Snippet(title: "古い", body: "本文", folderID: UUID())
        let data = try SnippetTransfer.export(folders: [folder], snippets: [orphan], appVersion: "0.5.0")
        let plan = SnippetTransfer.plan(try SnippetTransfer.parse(data).get(), currentFolders: [], currentSnippets: [])
        #expect(plan.report.addedSnippets == 1)
        #expect(SnippetLibrary.effectiveFolderID(plan.snippets[0].folderID, folders: plan.folders) == nil)
    }
}

// MARK: - 軽微1 残っている削除済みフォルダの ID

@Suite("v0.5 第2回 軽微1: 削除済みのフォルダ ID が残る未分類のスニペットは、同じ ID のフォルダを取り込んでも移らない")
struct ReviewV05R2OrphanFolderTests {
    @Test("取り込むフォルダの ID が既存の項目の残留 ID と同じなら、新しい ID を振る")
    func reassigned() {
        let leftover = UUID()
        let existing = Snippet(title: "未分類のまま", body: "x", folderID: leftover) // フォルダは削除済み
        let incomingFolder = SnippetFolder(id: leftover, title: "取り込んだフォルダ")
        let parsed = SnippetTransfer.Parsed(source: .workKeying, folders: [incomingFolder],
                                            snippets: [Snippet(title: "新規", body: "y", folderID: leftover)], skippedTooLarge: 0)
        let plan = SnippetTransfer.plan(parsed, currentFolders: [], currentSnippets: [existing])
        let added = plan.folders.first { $0.title == "取り込んだフォルダ" }
        #expect(added != nil && added?.id != leftover)
        // 既存の項目は未分類のまま、取り込んだ項目は取り込んだフォルダへ入る
        #expect(SnippetLibrary.effectiveFolderID(plan.snippets[0].folderID, folders: plan.folders) == nil)
        #expect(plan.snippets[1].folderID == added?.id)
    }

    @Test("残留 ID と衝突しないフォルダは、元の ID のまま取り込む")
    func keepsID() {
        let f = SnippetFolder(title: "そのまま")
        var folders: [SnippetFolder] = []
        let map = SnippetTransfer.mergeFolders([f], into: &folders, reserved: [UUID()])
        #expect(map[f.id] == f.id)
    }
}
