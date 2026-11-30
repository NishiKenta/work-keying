import Foundation
import Testing
@testable import WorkKeyingCore

// Codex レビュー Round 4（docs/codex-review-round4.md）への対応の回帰テスト。

private let wrap = Snippet(title: "翻訳", body: "翻訳して: {{clipboard}}")
private let fm = FileManager.default

private func newRoot(_ name: String) -> (root: URL, store: DataStore) {
    let root = tempDir(name)
    return (root, DataStore(paths: DataPaths(root: root)))
}

private func imageItem(_ name: String, pinned: Bool = false) -> ClipboardItem {
    var i = ClipboardItem(kind: .image, imageFileName: name, contentHash: "i:\(name)", createdAt: Date(timeIntervalSince1970: 100))
    i.pinned = pinned
    return i
}

private func ready(_ o: CopyPrepareOutcome) -> PreparedCopy? {
    if case .ready(let p) = o { return p }
    return nil
}

@Suite("R4 重大1: 履歴を読めない・画像フォルダを一時的に使えないときに画像を失わない")
struct R4KeepImagesTests {
    @Test("壊れた history.json は .unreadable。ファイルを変えず、画像も消さない")
    func corruptHistoryKeepsImages() throws {
        let (root, store) = newRoot("wk-r4-corrupt")
        defer { try? fm.removeItem(at: root) }
        let png = "\(UUID().uuidString).png"
        try store.writeImage(Data([1]), fileName: png)
        let broken = Data("{ not json".utf8)
        try broken.write(to: root.appendingPathComponent("history.json"))
        let load = store.loadHistory()
        if case .unreadable = load {} else { Issue.record("読めない履歴を区別できていない: \(load)") }
        #expect(!load.writable)
        #expect(fm.fileExists(atPath: root.appendingPathComponent("images/\(png)").path))
        #expect(try Data(contentsOf: root.appendingPathComponent("history.json")) == broken)
    }

    @Test("履歴ファイルが無いとき（初回・消えたとき）も、既存の画像を孤立扱いで消さない")
    func missingHistoryKeepsImages() throws {
        let (root, store) = newRoot("wk-r4-missing")
        defer { try? fm.removeItem(at: root) }
        let png = "\(UUID().uuidString).png"
        try store.writeImage(Data([1]), fileName: png)
        let load = store.loadHistory()
        if case .missing = load {} else { Issue.record("\(load)") }
        #expect(load.writable)
        #expect(fm.fileExists(atPath: root.appendingPathComponent("images/\(png)").path))
    }

    @Test("読めない履歴は起動中に上書きしない。退避すると再開でき、画像は消えない")
    func preserveAndResume() throws {
        let (root, store) = newRoot("wk-r4-preserve")
        defer { try? fm.removeItem(at: root) }
        let png = "\(UUID().uuidString).png"
        try store.writeImage(Data([1]), fileName: png)
        let broken = Data("[broken".utf8)
        try broken.write(to: root.appendingPathComponent("history.json"))
        let st = StartupState.resolve(settings: store.loadSettings(), history: store.loadHistory(), snippets: store.loadSnippets())
        #expect(!st.historyWritable)
        #expect(st.unreadableFiles == ["history.json"])
        #expect(st.settingsWritable && st.saveSettingsNow) // 設定は初回なので保存してよい

        let backup = try #require(store.preserveUnreadable("history.json"))
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("history.json").path))
        #expect(try Data(contentsOf: root.appendingPathComponent(backup)) == broken)
        #expect(store.saveHistory(ClipboardHistory()))
        // 起動時に画像を消す処理は無いので、退避した履歴の画像も残る
        #expect(fm.fileExists(atPath: root.appendingPathComponent("images/\(png)").path))
    }

    @Test("設定を読めないときは、既定の件数で履歴（とその画像）を切り詰めない")
    func unreadableSettingsKeepsHistoryLimit() {
        var h = ClipboardHistory(limit: 1000)
        for i in 0..<500 { h.add(ClipboardItem.fromText("t\(i)", now: Date(timeIntervalSince1970: Double(i)))!) }
        h.add(imageItem("\(UUID().uuidString).png"))
        let st = StartupState.resolve(settings: .unreadable, history: .loaded(h), snippets: .missing)
        #expect(st.history.items.count == 501)
        #expect(st.settings.historyLimit == 1000)
        #expect(!st.settingsWritable && st.unreadableFiles == ["settings.json"])
        #expect(!st.saveSettingsNow)
    }

    @Test("画像フォルダを一時的に使えない間も画像の参照を保存し、戻った次の起動でピン留め画像を消さない")
    func imagesTemporarilyUnavailable() throws {
        let root = tempDir("wk-r4-imgtmp")
        let elsewhere = tempDir("wk-r4-elsewhere")
        defer { try? fm.removeItem(at: root); try? fm.removeItem(at: elsewhere) }
        let png = "\(UUID().uuidString).png"
        do {
            let s1 = DataStore(paths: DataPaths(root: root))
            try s1.writeImage(Data([1]), fileName: png)
            #expect(s1.saveHistory(ClipboardHistory(items: [imageItem(png, pinned: true)])))
        }
        // images が一時的に使えない（リンクに差し替わっている）状態で起動し、テキストを1件取り込んで保存する
        let images = root.appendingPathComponent("images"), parked = root.appendingPathComponent("images.parked")
        try fm.moveItem(at: images, to: parked)
        try fm.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: images, withDestinationURL: elsewhere)
        do {
            let s2 = DataStore(paths: DataPaths(root: root))
            #expect(s2.isAvailable && !s2.imagesAvailable)
            var st = StartupState.resolve(settings: s2.loadSettings(), history: s2.loadHistory(), snippets: s2.loadSnippets())
            #expect(st.history.items.count == 1)                                  // 画像の項目は残す
            #expect(st.history.visibleItems(imagesAvailable: false).isEmpty)      // 表示だけ隠す
            st.history.add(ClipboardItem.fromText("new text", now: Date(timeIntervalSince1970: 200))!)
            #expect(s2.saveHistory(st.history))
        }
        // images が戻った次の起動
        try fm.removeItem(at: images)
        try fm.moveItem(at: parked, to: images)
        let s3 = DataStore(paths: DataPaths(root: root))
        let load = s3.loadHistory()
        #expect(load.value?.items.contains { $0.imageFileName == png && $0.pinned } == true)
        #expect(fm.fileExists(atPath: images.appendingPathComponent(png).path))
    }
}

@Suite("R4 中1: 確認したディレクトリを fd で保持し、その中だけを操作する")
struct R4OwnedDirectoryTests {
    @Test("確認後に保存先のパスが別のディレクトリへ置き換えられても、置き換え先には書かない")
    func replacedPathNotUsed() throws {
        let (root, store) = newRoot("wk-r4-swap")
        let moved = root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + ".moved")
        defer { try? fm.removeItem(at: root); try? fm.removeItem(at: moved) }
        try fm.moveItem(at: root, to: moved)
        try fm.createDirectory(at: root, withIntermediateDirectories: true) // 同じ持ち主の別ディレクトリ
        #expect(store.saveHistory(ClipboardHistory()))
        try store.writeImage(Data([1]), fileName: "\(UUID().uuidString).png")
        #expect(try fm.contentsOfDirectory(atPath: root.path).isEmpty)
        #expect(fm.fileExists(atPath: moved.appendingPathComponent("history.json").path))
    }

    @Test("リンクになった JSON・画像はたどって読まない")
    func symlinkedFilesNotRead() throws {
        let (root, store) = newRoot("wk-r4-link")
        let outside = tempDir("wk-r4-outside")
        defer { try? fm.removeItem(at: root); try? fm.removeItem(at: outside) }
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        let secretJSON = outside.appendingPathComponent("h.json"), secretPNG = outside.appendingPathComponent("s.png")
        let h = ClipboardHistory(items: [ClipboardItem.fromText("x", now: Date(timeIntervalSince1970: 1))!])
        try JSONStore<ClipboardHistory>(url: secretJSON).save(h)
        try Data([9]).write(to: secretPNG)
        try fm.createSymbolicLink(at: root.appendingPathComponent("history.json"), withDestinationURL: secretJSON)
        let png = "\(UUID().uuidString).png"
        try fm.createSymbolicLink(at: root.appendingPathComponent("images/\(png)"), withDestinationURL: secretPNG)
        if case .unreadable = store.loadHistory() {} else { Issue.record("リンク先の履歴を読んだ") }
        #expect(store.readImage(png) == nil)
    }

    @Test("同名のディレクトリは削除しない（再帰削除をしない）・名前がアプリの形式でなければ触れない")
    func noRecursiveDelete() throws {
        let (root, store) = newRoot("wk-r4-dir")
        defer { try? fm.removeItem(at: root) }
        let name = "\(UUID().uuidString).png"
        let dir = root.appendingPathComponent("images/\(name)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        fm.createFile(atPath: dir.appendingPathComponent("keep.txt").path, contents: Data([1]))
        _ = store.removeImages([name, "../history.json"])
        #expect(fm.fileExists(atPath: dir.appendingPathComponent("keep.txt").path))
        #expect(fm.fileExists(atPath: dir.appendingPathComponent("keep.txt").path))
    }

    @Test("history.json がディレクトリなら読めないものとして扱い、消さない")
    func jsonIsDirectory() throws {
        let (root, store) = newRoot("wk-r4-jsondir")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root.appendingPathComponent("history.json"), withIntermediateDirectories: true)
        let load = store.loadHistory()
        if case .unreadable = load {} else { Issue.record("\(load)") }
        var isDir: ObjCBool = false
        #expect(fm.fileExists(atPath: root.appendingPathComponent("history.json").path, isDirectory: &isDir) && isDir.boolValue)
    }

    @Test("退避の名前変更は既存のファイルを上書きしない")
    func renameNoReplace() throws {
        let root = tempDir("wk-r4-rename")
        defer { try? fm.removeItem(at: root) }
        let dir = try #require(OwnedDirectory.open(path: root.path))
        try dir.write(Data("a".utf8), name: "a")
        try dir.write(Data("b".utf8), name: "b")
        #expect(!dir.renameNoReplace("a", to: "b"))
        #expect(try Data(contentsOf: root.appendingPathComponent("b")) == Data("b".utf8))
        #expect(fileMode(root) == 0o700)
        #expect(fileMode(root.appendingPathComponent("a")) == 0o600)
    }
}

@Suite("R4 中2: 起動時の世代の判定・機密型の例外をなくす")
struct R4StartupVerdictTests {
    @Test("起動時に既にあるコピーは、本文を読まずに機密判定だけ記録し、後で期限が切れても機密のまま")
    func primeAtStartup() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("p@ss")) // 印なし。1Password から離れた直後に起動
        let ledger = ProtectionLedger()
        let early = SourceHints(frontmost: "com.apple.Notes", recent: ["com.1password.1password"])
        let status = ClipboardJudgement.prime(pb, hints: early, excluded: defaultExcluded, ledger: ledger)
        if case .protected = status {} else { Issue.record("\(String(describing: status))") }
        #expect(pb.textReads == 0)
        let late = SourceHints(frontmost: "com.apple.Notes")
        #expect(ClipboardPreview.textState(pb, hints: late, excluded: defaultExcluded, ledger: ledger) == .protected)
        #expect(ready(ClipboardCopier(pasteboard: pb).prepare(.snippet(wrap), hints: late, excluded: defaultExcluded, ledger: ledger)) == nil)
    }

    @Test("起動時の判定は通常のコピーの本文も読まない")
    func primeReadsNoBody() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("hello", extra: [PasteboardType.png: Data([1])]))
        let status = ClipboardJudgement.prime(pb, hints: noHints, excluded: [], ledger: ProtectionLedger())
        #expect(status == .readable)
        #expect(pb.readTypes.isEmpty)
    }

    @Test("自分の印と Transient 型が両方付いた項目は機密扱い（自分の書き込みの例外にしない）")
    func transientWithOwnMarker() {
        let pb = FakePasteboard()
        pb.externalCopy([[PasteboardType.utf8Text: Data("old temp".utf8), ClipboardFilter.ownMarkerType: Data(),
                          ClipboardFilter.transientType: Data()]])
        #expect(ClipboardPreview.textState(pb, hints: noHints, excluded: []) == .protected)
        #expect(pb.textReads == 0)
    }
}

@Suite("R4 中3: コピー直後の競合で別の世代の本文を読まない")
struct R4CopyRaceTests {
    @Test("書く前に世代が変わっていたら消去しない（項目の用意の後、消去の直前に確認）")
    func checkBeforeClear() throws {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("A"))
        let copier = ClipboardCopier(pasteboard: pb)
        let p = try #require(ready(copier.prepare(.snippet(wrap), hints: noHints, excluded: [])))
        pb.externalCopy(FakePasteboard.text("B"))
        #expect(copier.write(p) == .clipboardChanged)
        #expect(pb.replaceCount == 0)
        #expect(pb.items == FakePasteboard.text("B"))
    }

    @Test("書き込み直後に機密のコピーが来たら、その本文を読まずに .superseded")
    func secretAfterWrite() throws {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("A"))
        let copier = ClipboardCopier(pasteboard: pb)
        let p = try #require(ready(copier.prepare(.snippet(wrap), hints: noHints, excluded: [])))
        pb.onReplace = { $0.externalCopy(FakePasteboard.text("p@ss", extra: concealed)); $0.onReplace = nil }
        pb.readTypes = []
        #expect(copier.write(p) == .superseded)
        #expect(pb.textReads == 0)
    }

    @Test("別の書き込みの印（値が違う）なら、自分のコピーとみなさず本文を読まない")
    func foreignMarker() throws {
        let pb = FakePasteboard()
        let copier = ClipboardCopier(pasteboard: pb)
        let p = try #require(ready(copier.prepare(.item([PasteboardType.utf8Text: Data("mine".utf8)]), hints: noHints, excluded: [])))
        pb.onReplace = { pb in
            pb.onReplace = nil
            pb.externalCopy([[PasteboardType.utf8Text: Data("other".utf8), ClipboardFilter.ownMarkerType: Data("someone-else".utf8)]])
        }
        pb.readTypes = []
        #expect(copier.write(p) == .superseded)
        #expect(pb.textReads == 0)
    }

    @Test("成功時に返す世代は自分の書き込みの世代")
    func ownGeneration() throws {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("A"))
        let copier = ClipboardCopier(pasteboard: pb)
        let p = try #require(ready(copier.prepare(.item([PasteboardType.utf8Text: Data("x".utf8)]), hints: noHints, excluded: [])))
        #expect(copier.write(p) == .copied(changeCount: 2))
        #expect(pb.items[0][ClipboardFilter.ownMarkerType]?.isEmpty == false) // 一回限りの印
    }
}

@Suite("R4 中4: 手動の貼り付け用 ⌘V を予約する")
struct R4ReservedKeyTests {
    let cmdV = KeyCombo(keyCode: KeyCode.v, modifiers: KeyCombo.cmd)

    @Test("⌘V は予約キー。ほかのキーは予約しない")
    func reserved() {
        #expect(ShortcutValidator.isReserved(cmdV))
        #expect(!ShortcutValidator.isReserved(KeyCombo(keyCode: KeyCode.v, modifiers: KeyCombo.cmd | KeyCombo.shift)))
        #expect(!ShortcutValidator.isReserved(KeyCombo(keyCode: KeyCode.space, modifiers: KeyCombo.option)))
    }

    @Test("読み込んだ設定の音声入力 ⌘V は Control 2回に戻し、ほかのコンボは変えない")
    func loadedSettingsValidated() {
        var s = AppSettings()
        s.dictationTrigger = .combo(cmdV)
        let st = StartupState.resolve(settings: .loaded(s), history: .missing, snippets: .missing)
        #expect(st.settings.dictationTrigger == .doubleControl)
        let other = KeyCombo(keyCode: 0x02, modifiers: KeyCombo.option)
        s.dictationTrigger = .combo(other)
        #expect(s.validated().dictationTrigger == .combo(other))
    }

    @Test("⌘V のバインディングは無効化される（ほかの設定に関係なく）")
    func bindingBlocked() {
        let b = ShortcutBinding(combo: cmdV, action: .toggleDictation)
        for kana in [true, false] {
            #expect(ShortcutValidator.syntheticConflicts(bindings: [b], dictation: .doubleControl, commandKanaSwitch: kana) == [b.id])
        }
    }
}
