import Foundation
import Testing
@testable import WorkKeyingCore

// Codex レビュー Round 2（docs/codex-review-round2.md）の各指摘に対する回帰テスト。
// Round 3 で自動ペースト・スニペット後の自動復元・保存先の変更を v0.1 から外したため、
// それらを前提にしたテスト（貼り付け先の確認・復元・共有フォルダの子ディレクトリ）は削除し、残りを新しい API に移した。

private let wrap = Snippet(title: "翻訳", body: "翻訳して: {{clipboard}}")
private let plain = Snippet(title: "挨拶", body: "お世話になっております。")

private func prepare(_ tx: ClipboardCopier, _ content: CopyContent, hints: SourceHints = noHints,
                     excluded: Set<String> = []) -> CopyPrepareOutcome {
    tx.prepare(content, hints: hints, excluded: excluded)
}

private func ready(_ o: CopyPrepareOutcome) -> PreparedCopy? {
    if case .ready(let p) = o { return p }
    return nil
}

@Suite("R2 重大1: スニペットの判定と本文は同じ世代")
struct R2SnippetGenerationTests {
    @Test("本文を読んだ直後に機密コピーへ変わったら、読み直した新しい世代で判定して中止する")
    func secretArrivesDuringSnapshot() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("normal"))
        // 1回目の本文読み取りの直後に、1Password のコピー（Concealed 付き）に変わる
        var switched = false
        pb.onRead = { pb, _ in
            if !switched, pb.readTypes.last == PasteboardType.utf8Text {
                switched = true
                pb.externalCopy(FakePasteboard.text("p@ssw0rd", extra: concealed))
            }
        }
        let tx = ClipboardCopier(pasteboard: pb)
        let r = prepare(tx, .snippet(wrap))
        // 読み直した新しい世代は機密 → 中止。古い本文と新しい機密を混ぜた準備はできない
        if case .blocked = r {} else { Issue.record("機密の世代で準備できてしまった: \(r)") }
        #expect(pb.items == FakePasteboard.text("p@ssw0rd", extra: concealed)) // 原本はそのまま
        #expect(pb.changeCount == 2)
    }

    @Test("読み取り中に変わり続けたら中止し、何も書かない")
    func unstable() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("a"))
        pb.onRead = { pb, _ in pb.externalCopy(FakePasteboard.text("b\(pb.changeCount)")) }
        let r = prepare(ClipboardCopier(pasteboard: pb), .snippet(wrap))
        if case .blocked = r {} else { Issue.record("不安定なのに準備できた") }
    }

    @Test("直前に 1Password が前面だった場合（監視と同じ手掛かり）はスニペットもプレビューも機密扱い")
    func sameHintsAsMonitor() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("p@ss"))
        var tracker = RecentAppTracker()
        tracker.didResignFront("com.1password.1password", at: 5)
        let hints = SourceHints(frontmost: "com.apple.Notes", recent: tracker.recent(now: 5.2))
        let cap = ClipboardCapture.capture(from: pb, lastChangeCount: 0, hints: hints, options: opts)
        if case .ignored = cap {} else { Issue.record("監視が保存した") }
        if case .blocked = prepare(ClipboardCopier(pasteboard: pb), .snippet(wrap), hints: hints, excluded: defaultExcluded) {} else {
            Issue.record("スニペットが機密を使った")
        }
        #expect(ClipboardPreview.textState(pb, hints: hints, excluded: defaultExcluded) == .protected)
        #expect(pb.textReads == 0)
    }

    @Test("{{clipboard}} を使わない定型文でも、機密クリップボードなら中止して原本を上書きしない")
    func plainSnippetKeepsSecret() {
        let pb = FakePasteboard()
        let secret = FakePasteboard.text("p@ss", extra: concealed)
        pb.externalCopy(secret)
        if case .blocked = prepare(ClipboardCopier(pasteboard: pb), .snippet(plain)) {} else { Issue.record("上書きの準備をした") }
        #expect(pb.items == secret)
        #expect(pb.textReads == 0)
    }

    @Test("出所が分からないコピーは、履歴とスニペットで同じ扱い（型だけで判定）")
    func unknownSourceConsistent() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("hello"))
        if case .captured = ClipboardCapture.capture(from: pb, lastChangeCount: 0, hints: noHints, options: opts) {} else { Issue.record("履歴") }
        #expect(ready(prepare(ClipboardCopier(pasteboard: pb), .snippet(wrap), excluded: defaultExcluded)) != nil)
    }
}

@Suite("R2 重大3: アプリ外の PNG を消さない")
struct R2DataOwnershipTests {
    @Test("保存が成功したら外れた UUID.png だけを消し、まだ参照される画像とアプリ以外の名前は消さない")
    func ownedCleanup() throws {
        let root = tempDir("wk-owned")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        let kept = "\(UUID().uuidString).png", removed = "\(UUID().uuidString).png"
        for n in [kept, removed] { try store.writeImage(Data([1]), fileName: n) }
        FileManager.default.createFile(atPath: root.appendingPathComponent("images/notes.png").path, contents: Data([1]))
        let persister = HistoryPersister(store: store, delay: 0)
        let h = ClipboardHistory(items: [ClipboardItem(kind: .image, imageFileName: kept, contentHash: "k")])
        persister.schedule(h, deleting: [removed, kept, "notes.png"])
        #expect(persister.flush())
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("images").path)) == [kept, "notes.png"])
    }
}

@Suite("R2 中1: 判定した世代の項目から本文を読む")
struct R2SameItemsTests {
    @Test("出所マーカーを読んでいる間に変わったら、本文を読まずに取り直す")
    func changeDuringMarkerRead() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("a", extra: [ClipboardFilter.sourceType: Data("com.apple.Notes".utf8)]))
        pb.onRead = { pb, n in if n == 1 { pb.externalCopy(FakePasteboard.text("p@ss", extra: concealed)) } }
        #expect(ClipboardCapture.capture(from: pb, lastChangeCount: 0, hints: noHints, options: opts) == .raced)
        #expect(pb.textReads == 0)
    }

    @Test("プレビューも同じ読み取りで、途中で機密に変わったら本文を返さない")
    func previewRace() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("normal"))
        var switched = false
        pb.onRead = { pb, _ in
            if !switched { switched = true; pb.externalCopy(FakePasteboard.text("p@ss", extra: concealed)) }
        }
        #expect(ClipboardPreview.textState(pb, hints: noHints, excluded: []) == .protected)
    }
}

@Suite("R2 中2: 待機中の新しいコピー・連続スニペット・書き込み失敗")
struct R2TransactionTests {
    @Test("画像の読み込みを待つ間に新しいコピーがあったら書き込まない")
    func copyDuringWait() throws {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("old"))
        let copier = ClipboardCopier(pasteboard: pb)
        let baseline = pb.changeCount  // 項目を選んだ時点
        pb.externalCopy(FakePasteboard.text("new copy while loading"))
        let p = try #require(ready(copier.prepare(.item([PasteboardType.png: Data([1])]), baselineChangeCount: baseline,
                                                  hints: noHints, excluded: [])))
        #expect(copier.write(p) == .clipboardChanged)
        #expect(pb.items == FakePasteboard.text("new copy while loading"))
    }

    @Test("連続スニペット: 前回のコピー結果（自分の書き込み）は機密扱いにせず、その本文を包む")
    func consecutiveSnippets() throws {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("A"))
        let copier = ClipboardCopier(pasteboard: pb)
        let p1 = try #require(ready(prepare(copier, .snippet(wrap))))
        guard case .copied = copier.write(p1) else { Issue.record("1回目"); return }
        let p2 = try #require(ready(prepare(copier, .snippet(wrap))))
        #expect(p2.representations[PasteboardType.utf8Text] == Data("翻訳して: 翻訳して: A".utf8))
    }

    @Test("書き込みに失敗したら .failed を返し、書き戻し（2回目の書き込み）はしない")
    func writeFailureReported() throws {
        final class CountingPB: PasteboardAccess {
            let inner = FakePasteboard()
            var replaces = 0
            var changeCount: Int { inner.changeCount }
            func currentItems() -> [PasteboardItemAccess] { inner.currentItems() }
            func replace(with items: [[String: Data]], ifChangeCount expected: Int) -> ReplaceResult {
                replaces += 1
                return inner.replace(with: items, ifChangeCount: expected)
            }
        }
        let pb = CountingPB()
        pb.inner.externalCopy(FakePasteboard.text("keep me"))
        let copier = ClipboardCopier(pasteboard: pb)
        let p = try #require(ready(copier.prepare(.snippet(wrap), hints: noHints, excluded: [])))
        pb.inner.failWrites = true
        #expect(copier.write(p) == .failed)
        #expect(pb.replaces == 1)
    }
}

@Suite("R2 中3: 画像の上限・取り込み順・無効化")
struct R2ImageTests {
    @Test("待ちの合計量の上限を超える画像は受け付けない・完了で枠が空く")
    func budget() {
        var q = ImageIngestQueue(maxPendingBytes: 100)
        let a = q.admit(bytes: 60)
        let over = q.admit(bytes: 50)
        let done = q.complete(a!)
        let after = q.admit(bytes: 50)
        #expect(a != nil && over == nil && done && after != nil)
    }

    @Test("履歴の消去・設定変更で無効化した後に終わった処理は取り込まない")
    func invalidate() {
        var q = ImageIngestQueue()
        let t = q.admit(bytes: 10)!
        q.invalidate()
        let accepted = q.complete(t)
        #expect(!accepted)
        #expect(q.pendingBytes == 0)
    }

    @Test("変換に時間がかかった画像も、コピーした時刻の順に並ぶ")
    func capturedOrder() {
        var h = ClipboardHistory()
        let imageCopiedAt = Date(timeIntervalSince1970: 100)
        h.add(ClipboardItem.fromText("text copied later", now: Date(timeIntervalSince1970: 101))!)
        h.add(ClipboardItem(kind: .image, imageFileName: "\(UUID().uuidString).png", contentHash: "i", createdAt: imageCopiedAt))
        #expect(h.items.first?.kind == .text)
    }

    @Test("画素数の上限（約5000万画素・1辺65535）と、掛け算の桁あふれでのすり抜け防止")
    func pixelCap() {
        #expect(ImagePolicy.pixelsAllowed(width: 7000, height: 7000))
        #expect(!ImagePolicy.pixelsAllowed(width: 8000, height: 8000))
        #expect(!ImagePolicy.pixelsAllowed(width: 0, height: 10))
        #expect(!ImagePolicy.pixelsAllowed(width: -1, height: -1))
        #expect(!ImagePolicy.pixelsAllowed(width: 70_000, height: 1))
        // 桁あふれで小さな値に巻き戻る組み合わせでも拒否する
        #expect(!ImagePolicy.pixelsAllowed(width: Int.max, height: 2))
        #expect(!ImagePolicy.pixelsAllowed(width: 1 << 32, height: 1 << 32))
        #expect(ImagePolicy.maxPendingImageBytes > ImagePolicy.maxImageBytes)
    }
}

@Suite("R2 中5: 合成キーとの衝突と、先に押していたキーの解放")
struct R2SyntheticTests {
    @Test("⌘V に割り当てたショートカットは、手動の貼り付け用の予約キーとして常に無効（R4 中4 で再予約）")
    func commandV() {
        let cmdV = KeyCombo(keyCode: KeyCode.v, modifiers: KeyCombo.cmd)
        let b = ShortcutBinding(combo: cmdV, action: .showPanel)
        #expect(ShortcutValidator.syntheticConflicts(bindings: [b], dictation: .doubleControl, commandKanaSwitch: false) == [b.id])
    }

    @Test("先に押していた別のキーを Command 押下中に離したら、空打ちにしない")
    func keyUpCancels() {
        var d = CommandKanaDetector()
        _ = d.handle(.keyDown, time: 0)                // A を押す
        _ = d.handle(.flagsChanged(keyCode: KeyCode.leftCommand, leftDown: true, rightDown: false, otherModifiers: false), time: 0.1)
        _ = d.handle(.keyUp, time: 0.15)               // A を離す
        let out = d.handle(.flagsChanged(keyCode: KeyCode.leftCommand, leftDown: false, rightDown: false, otherModifiers: false), time: 0.2)
        #expect(out == nil)
    }

    @Test("クリックやスクロールを挟んでも空打ちにしない・何も挟まなければ切り替える")
    func pointerCancels() {
        var d = CommandKanaDetector()
        _ = d.handle(.flagsChanged(keyCode: KeyCode.rightCommand, leftDown: false, rightDown: true, otherModifiers: false), time: 0)
        _ = d.handle(.pointer, time: 0.05)
        let o1 = d.handle(.flagsChanged(keyCode: KeyCode.rightCommand, leftDown: false, rightDown: false, otherModifiers: false), time: 0.1)
        _ = d.handle(.flagsChanged(keyCode: KeyCode.rightCommand, leftDown: false, rightDown: true, otherModifiers: false), time: 1)
        let o2 = d.handle(.flagsChanged(keyCode: KeyCode.rightCommand, leftDown: false, rightDown: false, otherModifiers: false), time: 1.1)
        #expect(o1 == nil && o2 == .kana)
    }
}

@Suite("R2 軽微1: 連打の間引きは同じバインディングだけ")
struct R2DebounceTests {
    @Test("Home の直後の PgUp（どちらもアプリ前面化）は間引かない")
    func differentBindings() {
        let home = ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.home), action: .activateApp(bundleID: "a", name: "A"))
        let pgup = ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.pageUp), action: .activateApp(bundleID: "b", name: "B"))
        var d = ActionDebouncer(interval: 0.25)
        let r1 = d.shouldRun(home.id.uuidString, now: 1.0)
        let r2 = d.shouldRun(pgup.id.uuidString, now: 1.05)
        let r3 = d.shouldRun(home.id.uuidString, now: 1.1)
        #expect(r1 && r2 && !r3)
    }
}
