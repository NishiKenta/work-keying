import Foundation
import Testing
@testable import WorkKeyingCore

// Round 1 で追加した回帰テスト（Round 2・Round 3 の API 変更に合わせて移行済み）。
// 自動ペースト（貼り付け先の確認）とスニペット後の自動復元は v0.1 から外したため、そのテストは削除した。

@Suite("R1 重大1: 除外判定と本文の世代ずれ・コピー元")
struct CaptureRaceTests {
    @Test("通常コピーを読み取り、同じ世代で確定する")
    func normal() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("hello"))
        let r = ClipboardCapture.capture(from: pb, lastChangeCount: 0, hints: SourceHints(frontmost: "com.apple.Safari"), options: opts)
        #expect(r == .captured(changeCount: 1, payload: .text("hello"), sourceBundleID: "com.apple.Safari"))
    }

    @Test("判定後・本文読み取り中に機密コピーへ差し替わったら保存しない（raced）")
    func raceToSecret() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("normal"))
        pb.onRead = { pb, n in
            if n == 1 { pb.externalCopy(FakePasteboard.text("p@ssw0rd", extra: concealed)) }
        }
        let r = ClipboardCapture.capture(from: pb, lastChangeCount: 0, hints: noHints, options: opts)
        #expect(r == .raced)
        #expect(r.settledChangeCount == nil)
        pb.onRead = nil
        pb.readTypes = []
        let r2 = ClipboardCapture.capture(from: pb, lastChangeCount: 0, hints: noHints, options: opts)
        #expect(r2 == .ignored(changeCount: 2, reason: "marker:\(ClipboardFilter.concealedType)"))
        #expect(pb.textReads == 0)
    }

    @Test("2つ目以降の項目にある機密型も検出する")
    func secondItemMarker() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("a") + [[ClipboardFilter.transientType: Data()]])
        let r = ClipboardCapture.capture(from: pb, lastChangeCount: 0, hints: noHints, options: opts)
        if case .ignored = r {} else { Issue.record("除外されていない: \(r)") }
        #expect(pb.textReads == 0)
    }

    @Test("org.nspasteboard.source の出所で除外する（前面アプリが別でも）")
    func sourceMarker() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("secret", extra: [ClipboardFilter.sourceType: Data("com.1password.1password".utf8)]))
        let r = ClipboardCapture.capture(from: pb, lastChangeCount: 0, hints: SourceHints(frontmost: "com.apple.Safari"), options: opts)
        #expect(r == .ignored(changeCount: 1, reason: "app:com.1password.1password"))
        #expect(pb.textReads == 0)
    }

    @Test("出所マーカーがあれば前面アプリより優先して記録する")
    func sourcePreferred() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("x", extra: [ClipboardFilter.sourceType: Data("com.apple.Notes".utf8)]))
        let r = ClipboardCapture.capture(from: pb, lastChangeCount: 0, hints: SourceHints(frontmost: "com.apple.Safari"), options: opts)
        #expect(r == .captured(changeCount: 1, payload: .text("x"), sourceBundleID: "com.apple.Notes"))
    }

    @Test("大きすぎる画像は保存しない")
    func tooLarge() {
        let pb = FakePasteboard()
        pb.externalCopy([[PasteboardType.png: Data(count: 100)]])
        var o = opts
        o.maxImageBytes = 10
        let r = ClipboardCapture.capture(from: pb, lastChangeCount: 0, hints: noHints, options: o)
        #expect(r == .ignored(changeCount: 1, reason: "tooLarge"))
    }

    @Test("変化がなければ何もしない")
    func unchanged() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("a"))
        #expect(ClipboardCapture.capture(from: pb, lastChangeCount: 1, hints: noHints, options: opts) == .unchanged)
    }

    @Test("1Password でコピー直後に別アプリへ切り替えても除外する")
    func switchedAfterCopy() {
        var tracker = RecentAppTracker(window: 1.5)
        tracker.didResignFront("com.1password.1password", at: 10.0)
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("p@ss"))
        let r = ClipboardCapture.capture(from: pb, lastChangeCount: 0,
                                         hints: SourceHints(frontmost: "com.apple.Safari", recent: tracker.recent(now: 10.3)), options: opts)
        #expect(r == .ignored(changeCount: 1, reason: "app:com.1password.1password"))
        #expect(pb.textReads == 0)
        #expect(tracker.recent(now: 12.0).isEmpty)
    }
}

@Suite("R1 重大2: スニペットで機密を表示・再掲しない")
struct SnippetSecretTests {
    let wrap = Snippet(title: "翻訳", body: "翻訳して: {{clipboard}}")

    @Test("機密クリップボードは本文を読まず protected")
    func protectedState() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("p@ss", extra: concealed))
        #expect(ClipboardPreview.textState(pb, hints: noHints, excluded: []) == .protected)
        #expect(pb.textReads == 0)
    }

    @Test("{{clipboard}} を使うスニペットは機密なら中止し、原本を上書きしない")
    func blocked() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("p@ss", extra: concealed))
        let r = ClipboardCopier(pasteboard: pb).prepare(.snippet(wrap), hints: noHints, excluded: [])
        if case .blocked = r {} else { Issue.record("中止されていない: \(r)") }
        #expect(pb.changeCount == 1)
    }

    @Test("1Password が前面のときのコピーも機密扱い")
    func onePasswordFront() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("p@ss"))
        let r = ClipboardCopier(pasteboard: pb).prepare(.snippet(wrap), hints: SourceHints(frontmost: "com.1password.1password"),
                                                        excluded: defaultExcluded)
        if case .blocked = r {} else { Issue.record("中止されていない: \(r)") }
    }

    @Test("プレビューに機密本文を出さない")
    func preview() {
        let p = ClipboardPreview.snippet(wrap, state: .protected)
        #expect(!p.contains("p@ss"))
        #expect(p.contains("機密"))
        #expect(ClipboardPreview.snippet(wrap, state: .text("hi")) == "翻訳して: hi")
    }

    @Test("スニペットのコピーは 本文・内部識別子 の1項目で、監視は保存しない")
    func ownWrite() {
        let pb = FakePasteboard()
        let copier = ClipboardCopier(pasteboard: pb)
        guard case .ready(let p) = copier.prepare(.snippet(Snippet(title: "t", body: "abc")), hints: noHints, excluded: []) else {
            Issue.record("準備できない"); return
        }
        #expect(copier.write(p) == .copied(changeCount: 1))
        #expect(pb.items.count == 1)
        #expect(Set(pb.items[0].keys) == [PasteboardType.utf8Text, ClipboardFilter.ownMarkerType])
        if case .ignored = ClipboardCapture.capture(from: pb, lastChangeCount: 0, hints: noHints, options: opts) {} else {
            Issue.record("自分の書き込みが保存対象になった")
        }
    }
}

@Suite("R1 重大3: 古い処理の無効化")
struct OperationTokenTests {
    @Test("新しい処理が始まると古い遅延処理（画像の読み込み待ち）は無効")
    func token() {
        var tok = OperationToken()
        let a = tok.begin()
        let b = tok.begin()
        #expect(!tok.isCurrent(a))
        #expect(tok.isCurrent(b))
        tok.cancel()
        #expect(!tok.isCurrent(b))
    }
}

@Suite("R1 中2: 保存先はユーザー専用")
struct PermissionTests {
    @Test("新規作成したディレクトリ 0700・ファイル 0600（一時ファイルを残さない）")
    func modes() throws {
        let root = tempDir("wk-perm")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = DataPaths(root: root)
        DataDirectory.prepare(paths)
        try JSONStore<AppSettings>(url: paths.settings).save(AppSettings())
        try SecureFile.write(Data([1]), to: paths.images.appendingPathComponent("a.png"))
        #expect(fileMode(root) == 0o700)
        #expect(fileMode(paths.images) == 0o700)
        #expect(fileMode(paths.settings) == 0o600)
        #expect(fileMode(paths.images.appendingPathComponent("a.png")) == 0o600)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".tmp") }
        #expect(leftovers.isEmpty)
    }

    @Test("既存の親ディレクトリの権限は書き込みで変えない")
    func keepsExistingParent() throws {
        let parent = tempDir("wk-parent")
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try SecureFile.write(Data([1]), to: parent.appendingPathComponent("f.json"))
        #expect(fileMode(parent) == 0o755)
        #expect(fileMode(parent.appendingPathComponent("f.json")) == 0o600)
    }

    @Test("既存の自分の実ディレクトリ（旧版のデータ）は 0700 / 0600 に移行し、アプリ以外のファイルには触れない")
    func legacyMigration() throws {
        let root = tempDir("wk-mig")
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = DataPaths(root: root)
        try FileManager.default.createDirectory(at: paths.images, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let img = paths.images.appendingPathComponent("\(UUID().uuidString).png")
        let other = root.appendingPathComponent("my-notes.txt")
        for f in [img, paths.history, other] {
            FileManager.default.createFile(atPath: f.path, contents: Data([1]), attributes: [.posixPermissions: 0o644])
        }
        let own = DataDirectory.prepare(paths)
        #expect(own == DataOwnership(root: true, images: true))
        #expect(fileMode(root) == 0o700)
        #expect(fileMode(paths.images) == 0o700)
        #expect(fileMode(img) == 0o600)
        #expect(fileMode(paths.history) == 0o600)
        #expect(fileMode(other) == 0o644)
    }
}

@Suite("R1 中3: 画像の削除・孤立ファイル")
struct ImageJanitorTests {
    let a = "\(UUID().uuidString).png", b = "\(UUID().uuidString).png"

    @Test("削除した項目の画像は、更新後の履歴で参照がなければ消す")
    func deleteAfterRemove() {
        let ia = ClipboardItem(kind: .image, imageFileName: a, contentHash: "a")
        let ib = ClipboardItem(kind: .image, imageFileName: b, contentHash: "b")
        #expect(ImageJanitor.filesToDelete(removed: [ia], remaining: [ib]) == [a])
        #expect(ImageJanitor.filesToDelete(removed: [ia], remaining: [ia]).isEmpty)
    }
}

@Suite("R1 中5: 履歴の保存順")
struct CoalescingWriterTests {
    final class Sink: @unchecked Sendable {
        let lock = NSLock()
        var written: [Int] = []
        func add(_ v: Int) { lock.lock(); written.append(v); lock.unlock() }
    }

    @Test("古いスナップショットが最新の後に書かれない・flush で最新が確定")
    func ordering() {
        let sink = Sink()
        let w = CoalescingWriter<Int>(label: "test", delay: 0.05) { v in
            if v == 1 { Thread.sleep(forTimeInterval: 0.1) }
            sink.add(v)
        }
        for v in 1...5 { w.schedule(v) }
        w.flush()
        Thread.sleep(forTimeInterval: 0.2)
        #expect(sink.written.last == 5)
        #expect(sink.written == sink.written.sorted())
    }

    @Test("flush は未保存の最新値を同期で書く")
    func flushWritesLatest() {
        let sink = Sink()
        let w = CoalescingWriter<Int>(label: "test2", delay: 10) { sink.add($0) }
        w.schedule(7)
        w.schedule(8)
        w.flush()
        #expect(sink.written == [8])
    }
}

@Suite("R1 中6: イベントタップ復帰・合成キーの再発火")
struct TapSafetyTests {
    let L = KeyCode.leftCommand, R = KeyCode.rightCommand

    @Test("無効化・再開で reset したら、取りこぼした解放で誤切替しない")
    func resetAfterDisable() {
        var d = CommandKanaDetector()
        _ = d.flagsChanged(keyCode: L, leftDown: true, rightDown: false, otherModifiers: false, time: 0)
        _ = d.handle(.tapDisabled, time: 0.05)
        let out = d.flagsChanged(keyCode: L, leftDown: false, rightDown: false, otherModifiers: false, time: 0.1)
        #expect(out == nil)
    }

    @Test("両押し中に片側を離しても押下扱いせず、切り替えない")
    func bothCommands() {
        var d = CommandKanaDetector()
        _ = d.flagsChanged(keyCode: L, leftDown: true, rightDown: false, otherModifiers: false, time: 0)
        _ = d.flagsChanged(keyCode: R, leftDown: true, rightDown: true, otherModifiers: false, time: 0.05)
        #expect(d.flagsChanged(keyCode: L, leftDown: false, rightDown: true, otherModifiers: false, time: 0.1) == nil)
        #expect(d.flagsChanged(keyCode: R, leftDown: false, rightDown: false, otherModifiers: false, time: 0.15) == nil)
    }

    @Test("音声入力の送出コンボ・英数/かなと同じホットキーを検出する")
    func syntheticConflict() {
        let combo = KeyCombo(keyCode: 0x02, modifiers: KeyCombo.option)
        let b1 = ShortcutBinding(combo: combo, action: .showPanel)
        let b2 = ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.jisEisu), action: .toggleDictation)
        let b3 = ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.home), action: .toggleDictation)
        #expect(ShortcutValidator.syntheticConflicts(bindings: [b1, b2, b3], dictation: .combo(combo), commandKanaSwitch: false) == [b1.id])
        #expect(Set(ShortcutValidator.syntheticConflicts(bindings: [b1, b2, b3], dictation: .combo(combo), commandKanaSwitch: true)) == [b1.id, b2.id])
        #expect(ShortcutValidator.syntheticConflicts(bindings: ShortcutBinding.flowLite84Preset(), dictation: .doubleControl, commandKanaSwitch: true).isEmpty)
    }

    @Test("同じキーの連打を間引く")
    func debounce() {
        var d = ActionDebouncer(interval: 0.25)
        let a = d.shouldRun("dictation", now: 1.0)
        let b = d.shouldRun("dictation", now: 1.1)
        let c = d.shouldRun("panel", now: 1.1)
        let e = d.shouldRun("dictation", now: 1.3)
        #expect(a && !b && c && e)
    }
}
