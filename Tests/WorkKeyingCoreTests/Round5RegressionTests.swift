import Foundation
import Testing
@testable import WorkKeyingCore

// Codex レビュー Round 5（docs/codex-review-round5.md）への対応の回帰テスト。

private let fm = FileManager.default

private func pinnedImage(_ name: String) -> ClipboardItem {
    var i = ClipboardItem(kind: .image, imageFileName: name, contentHash: "i:\(name)", createdAt: Date(timeIntervalSince1970: 100))
    i.pinned = true
    return i
}

private func imageExists(_ root: URL, _ name: String) -> Bool {
    fm.fileExists(atPath: root.appendingPathComponent("images/\(name)").path)
}

/// 1回の起動に相当する処理: 開く → 起動時の方針を決める → 通常の取り込み → 保存 → 終了。
private func launch(_ root: URL, copy text: String?) -> (StartupState, Bool) {
    let store = DataStore(paths: DataPaths(root: root))
    var st = StartupState.resolve(settings: store.loadSettings(), history: store.loadHistory(), snippets: store.loadSnippets())
    var saved = true
    if let text, st.historyWritable {
        st.history.add(ClipboardItem.fromText(text, now: Date(timeIntervalSince1970: 200))!)
        let p = HistoryPersister(store: store, delay: 0)
        p.schedule(st.history)
        saved = p.flush()
    }
    return (st, saved)
}

@Suite("R5 重大1: 履歴 JSON が欠けても、通常の保存と次回起動で画像を失わない")
struct R5MissingHistoryTests {
    @Test("欠落 → 通常のコピーで保存 → 次回起動 → さらに次の起動でも、ピン留め画像は残り、旧履歴を戻せば表示できる")
    func missingThenSaveThenRelaunch() throws {
        let root = tempDir("wk-r5-missing")
        defer { try? fm.removeItem(at: root) }
        let png = "\(UUID().uuidString).png"
        let original = ClipboardHistory(items: [pinnedImage(png)])
        do {
            let s = DataStore(paths: DataPaths(root: root))
            try s.writeImage(Data([1, 2, 3]), fileName: png)
            #expect(s.saveHistory(original))
        }
        // 履歴 JSON が欠ける（ユーザーが別の場所へ退避した、など）
        let backup = root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-history-backup.json")
        defer { try? fm.removeItem(at: backup) }
        try fm.moveItem(at: root.appendingPathComponent("history.json"), to: backup)

        let (first, saved1) = launch(root, copy: "テキストを1件コピー")   // 初回扱いで通常の保存まで進む
        #expect(first.historyWritable && saved1)
        #expect(imageExists(root, png))
        let (second, saved2) = launch(root, copy: "もう1件")              // 次回起動（履歴は .loaded）
        #expect(saved2 && second.history.items.count == 2)
        #expect(imageExists(root, png))
        _ = launch(root, copy: nil)                                        // さらに次の起動
        #expect(imageExists(root, png))

        // 旧履歴を戻すと、画像の項目を表示できる
        try fm.removeItem(at: root.appendingPathComponent("history.json"))
        try fm.moveItem(at: backup, to: root.appendingPathComponent("history.json"))
        let s = DataStore(paths: DataPaths(root: root))
        #expect(s.loadHistory().value == original)
        #expect(s.readImage(png) == Data([1, 2, 3]))
    }

    @Test("壊れた履歴を退避して保存を再開した後の起動でも、画像は残る")
    func unreadableThenResumeThenRelaunch() throws {
        let root = tempDir("wk-r5-unreadable")
        defer { try? fm.removeItem(at: root) }
        let png = "\(UUID().uuidString).png"
        let s1 = DataStore(paths: DataPaths(root: root))
        try s1.writeImage(Data([1]), fileName: png)
        try Data("{broken".utf8).write(to: root.appendingPathComponent("history.json"))
        let (st, _) = launch(root, copy: "x")
        #expect(!st.historyWritable)
        #expect(s1.preserveUnreadable("history.json") != nil)
        _ = launch(root, copy: "after resume")
        _ = launch(root, copy: nil)
        #expect(imageExists(root, png))
    }
}

@Suite("R5 中1: 画像の削除は履歴の保存が成功した後だけ")
struct R5SaveThenDeleteTests {
    @Test("保存に失敗している間は外れた画像を消さず、保存できたら消す")
    func deleteOnlyAfterSuccessfulSave() throws {
        let root = tempDir("wk-r5-savefail")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        let png = "\(UUID().uuidString).png"
        try store.writeImage(Data([1]), fileName: png)
        // history.json の位置に中身のあるディレクトリを置き、保存（名前の置き換え）を失敗させる
        let blocker = root.appendingPathComponent("history.json")
        try fm.createDirectory(at: blocker, withIntermediateDirectories: true)
        fm.createFile(atPath: blocker.appendingPathComponent("x").path, contents: Data([1]))

        let p = HistoryPersister(store: store, delay: 0)
        let results = ResultLog()
        p.onResult { results.add($0.saved) }
        p.schedule(ClipboardHistory(), deleting: [png])
        #expect(!p.flush())
        #expect(imageExists(root, png))
        #expect(p.pendingDeleteCount == 1)

        try fm.removeItem(at: blocker)
        p.schedule(ClipboardHistory())
        #expect(p.flush())
        #expect(!imageExists(root, png))
        #expect(p.pendingDeleteCount == 0)
        #expect(results.values == [false, true])
    }

    @Test("古い版の保存が成功しても、その版がまだ参照する画像は消さない")
    func olderSnapshotKeepsReferenced() throws {
        let root = tempDir("wk-r5-older")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        let png = "\(UUID().uuidString).png"
        try store.writeImage(Data([1]), fileName: png)
        let p = HistoryPersister(store: store, delay: 0)
        p.holdDeletes([png])                                      // 外したが、まだ保存していない
        p.schedule(ClipboardHistory(items: [pinnedImage(png)]))  // 古い版（画像を参照）
        #expect(p.flush())
        #expect(imageExists(root, png) && p.pendingDeleteCount == 1)
        p.schedule(ClipboardHistory())
        #expect(p.flush())
        #expect(!imageExists(root, png))
    }
}

/// 保存結果の記録（保存キューから呼ばれる）
final class ResultLog: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [Bool] = []
    func add(_ v: Bool) { lock.lock(); list.append(v); lock.unlock() }
    var values: [Bool] { lock.lock(); defer { lock.unlock() }; return list }
}

@Suite("R5 中2: 通常のファイル以外があっても開く時点で止まらない")
struct R5FifoTests {
    @Test("history.json・画像・保存先そのものが FIFO でも、止まらずに読めないものとして扱う")
    func fifo() throws {
        let root = tempDir("wk-r5-fifo")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        #expect(mkfifo(root.appendingPathComponent("history.json").path, 0o600) == 0)
        let png = "\(UUID().uuidString).png"
        #expect(mkfifo(root.appendingPathComponent("images/\(png)").path, 0o600) == 0)
        if case .unreadable = store.loadHistory() {} else { Issue.record("FIFO を読めるものとして扱った") }
        #expect(store.readImage(png) == nil)

        let fifoRoot = tempDir("wk-r5-fiforoot")
        defer { try? fm.removeItem(at: fifoRoot) }
        #expect(mkfifo(fifoRoot.path, 0o600) == 0)
        #expect(!DataStore(paths: DataPaths(root: fifoRoot)).isAvailable)
    }
}

@Suite("R5 中3: 保存した履歴が次回の起動で読める大きさに収まる")
struct R5JSONSizeTests {
    private func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return e
    }

    @Test("大きすぎるテキストは履歴に入れない（JSON に書いた大きさで判定）")
    func textCap() {
        let max = ClipboardItem.maxTextJSONBytes
        #expect(ClipboardItem.fromText(String(repeating: "a", count: max)) != nil)
        #expect(ClipboardItem.fromText(String(repeating: "a", count: max + 1)) == nil)
        #expect(ClipboardItem.fromText(String(repeating: "/", count: max / 2 + 1)) == nil)       // \/ で2倍
        #expect(ClipboardItem.fromText("x" + String(repeating: "\u{1}", count: max / 6 + 1)) == nil) // \u0001 で6倍
    }

    @Test("見積もりは実際の JSON の大きさ以上")
    func estimateIsUpperBound() throws {
        for s in ["あいう😀", "a/b\"c\\d", "\t\n\u{0}\u{1F}", "\u{2028}\u{7F}", String(repeating: "é", count: 100)] {
            let actual = try encoder().encode(s).count - 2 // 両端の引用符
            #expect(ClipboardItem.jsonEscapedLength(s) >= actual, "\(s.debugDescription)")
        }
    }

    @Test("件数の上限 × 1件の最大の大きさが、読み込みの上限に収まる")
    func historyFitsReadLimit() throws {
        let maxCount = AppSettings.historyLimitRange.upperBound
        let worst = String(repeating: "/", count: ClipboardItem.maxTextJSONBytes / 2) // 書くと上限ちょうど
        let item = try #require(ClipboardItem.fromText(worst, sourceBundleID: String(repeating: "b", count: 200)))
        let empty = try encoder().encode(ClipboardHistory(limit: maxCount)).count
        let one = try encoder().encode(ClipboardHistory(items: [item], limit: maxCount)).count
        let perItem = one - empty + 2 // 区切りの余裕
        #expect(empty + perItem * maxCount <= DataStore.maxJSONBytes)
    }

    @Test("上限を超える JSON は書かない（書いたものは必ず次回読める）・件数は範囲に収める")
    func saveRespectsLimit() throws {
        let root = tempDir("wk-r5-size")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root), jsonLimit: 2000)
        var h = ClipboardHistory(limit: 100)
        for i in 0..<50 { h.add(ClipboardItem.fromText("text number \(i) " + String(repeating: "z", count: 50), now: Date(timeIntervalSince1970: Double(i)))!) }
        #expect(!store.saveHistory(h))
        #expect(!fm.fileExists(atPath: root.appendingPathComponent("history.json").path))
        #expect(store.saveHistory(ClipboardHistory()))
        #expect(store.loadHistory().value == ClipboardHistory())
        var s = AppSettings()
        s.historyLimit = 100_000
        #expect(s.validated().historyLimit == 2000)
        s.historyLimit = 1
        #expect(s.validated().historyLimit == 50)
    }
}

@Suite("R5 中4: 設定ファイルから読んだキーも送出と同じ規則で正規化する")
struct R5DecodedKeyTests {
    let cmdV = KeyCombo(keyCode: KeyCode.v, modifiers: KeyCombo.cmd)

    private func decodedCombo(keyCode: UInt32, modifiers: UInt32) throws -> KeyCombo {
        try JSONDecoder().decode(KeyCombo.self, from: Data(#"{"keyCode": \#(keyCode), "modifiers": \#(modifiers)}"#.utf8))
    }

    @Test("対象外の修飾ビットや大きすぎるキーコードを含む値は、⌘V に正規化して予約キーとして扱う")
    func normalizeOnDecode() throws {
        let extraBits = try decodedCombo(keyCode: KeyCode.v, modifiers: KeyCombo.cmd | 0x8000 | 0x1)
        #expect(extraBits == cmdV)
        #expect(ShortcutValidator.isReserved(extraBits))
        let bigKey = try decodedCombo(keyCode: 0x1_0000 | KeyCode.v, modifiers: KeyCombo.cmd)
        #expect(bigKey == cmdV)
    }

    @Test("設定ファイルの音声入力コンボに余計なビットが付いた ⌘V は、読み込み時に Control 2回へ戻す")
    func dictationFromFile() throws {
        let enc = try JSONEncoder().encode(DictationTrigger.combo(cmdV))
        let tampered = String(decoding: enc, as: UTF8.self).replacingOccurrences(of: "\(KeyCombo.cmd)", with: "\(KeyCombo.cmd | 0x4000)")
        #expect(tampered != String(decoding: enc, as: UTF8.self))
        let trigger = try JSONDecoder().decode(DictationTrigger.self, from: Data(tampered.utf8))
        var s = AppSettings()
        s.dictationTrigger = trigger
        let st = StartupState.resolve(settings: .loaded(s), history: .missing, snippets: .missing)
        #expect(st.settings.dictationTrigger == .doubleControl)
    }

    @Test("余計なビット付きの ⌘V に割り当てたショートカットも登録しない")
    func bindingFromFile() throws {
        let combo = try decodedCombo(keyCode: KeyCode.v, modifiers: KeyCombo.cmd | 0x80)
        let b = ShortcutBinding(combo: combo, action: .showPanel)
        #expect(ShortcutValidator.syntheticConflicts(bindings: [b], dictation: .doubleControl, commandKanaSwitch: false) == [b.id])
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        #expect(try enc.encode(combo) == enc.encode(cmdV)) // 保存し直すと正規化された値になる
    }
}
