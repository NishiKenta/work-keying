import Foundation
import Testing
@testable import WorkKeyingCore

// Codex レビュー Round 3（docs/codex-review-round3.md）への対応の回帰テスト。
// 重大1・2（自動ペースト）と重大3（保存先の変更）は機能を外して構造的に解消し、その状態をここで固定する。

private let wrap = Snippet(title: "翻訳", body: "翻訳して: {{clipboard}}")
private let onePassword = "com.1password.1password"

private func ready(_ o: CopyPrepareOutcome) -> PreparedCopy? {
    if case .ready(let p) = o { return p }
    return nil
}

@Suite("R3 重大1・2: 自動ペーストを外し、コピーだけにする")
struct R3CopyOnlyTests {
    @Test("履歴の項目は今のクリップボードを読まず、1回書くだけ（機密の原本も読まない）")
    func itemCopyWritesOnce() throws {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("p@ss", extra: concealed))
        let copier = ClipboardCopier(pasteboard: pb)
        let p = try #require(ready(copier.prepare(.item([PasteboardType.utf8Text: Data("from history".utf8)]), hints: noHints, excluded: [])))
        #expect(pb.readTypes.isEmpty) // 準備では原本を一切読まない
        #expect(copier.write(p) == .copied(changeCount: 2))
        #expect(pb.replaceCount == 1)
        #expect(pb.items[0][PasteboardType.utf8Text] == Data("from history".utf8))
    }

    @Test("書き込み直後に別のコピーが来たら、そちらを残して何も書き戻さない")
    func supersededKeepsNewCopy() throws {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("original"))
        let copier = ClipboardCopier(pasteboard: pb)
        let p = try #require(ready(copier.prepare(.snippet(wrap), hints: noHints, excluded: [])))
        var arrived = false
        pb.onReplace = { pb in
            guard !arrived else { return }
            arrived = true
            pb.externalCopy(FakePasteboard.text("user copy right after"))
        }
        #expect(copier.write(p) == .superseded)
        #expect(pb.items == FakePasteboard.text("user copy right after"))
        #expect(pb.replaceCount == 1) // 原本へ戻す書き込みをしない
    }

    @Test("読み戻しの確認に失敗しても書き戻さない（.failed を返すだけ）")
    func verifyFailureNoRestore() throws {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("original"))
        let copier = ClipboardCopier(pasteboard: pb)
        let p = try #require(ready(copier.prepare(.snippet(wrap), hints: noHints, excluded: [])))
        pb.onReplace = { pb in pb.items = [[PasteboardType.utf8Text: Data("broken".utf8)]] } // 世代は同じまま中身が違う
        #expect(copier.write(p) == .failed)
        #expect(pb.replaceCount == 1)
    }

    @Test("スニペットのコピー結果はクリップボードに残る（後から元の内容へ戻す仕組みがない）")
    func snippetStaysOnClipboard() throws {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("hello"))
        let copier = ClipboardCopier(pasteboard: pb)
        let p = try #require(ready(copier.prepare(.snippet(wrap), hints: noHints, excluded: [])))
        guard case .copied = copier.write(p) else { Issue.record("コピーできない"); return }
        #expect(pb.items[0][PasteboardType.utf8Text] == Data("翻訳して: hello".utf8))
        #expect(pb.replaceCount == 1)
    }

    @Test("廃止した「スニペット後に元へ戻す」設定は保存せず、旧設定ファイルも読める")
    func restoreSettingRemoved() throws {
        let enc = JSONEncoder()
        let json = String(decoding: try enc.encode(AppSettings()), as: UTF8.self)
        #expect(!json.contains("restoreClipboardAfterSnippet"))
        let old = #"{"restoreClipboardAfterSnippet": true, "historyLimit": 100}"#
        let s = try JSONDecoder().decode(AppSettings.self, from: Data(old.utf8))
        #expect(s.historyLimit == 100)
    }
}

@Suite("R3 重大3: 所有を確認できない場所には書かない（保存先は固定）")
struct R3StorageTests {
    func makeForeignDir(_ name: String) throws -> (dir: URL, png: String) {
        let dir = tempDir(name)
        let fm = FileManager.default
        try fm.createDirectory(at: dir.appendingPathComponent("images"), withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o775], ofItemAtPath: dir.path)
        let png = "\(UUID().uuidString).png"
        fm.createFile(atPath: dir.appendingPathComponent("images/\(png)").path, contents: Data([1]), attributes: [.posixPermissions: 0o664])
        fm.createFile(atPath: dir.appendingPathComponent("history.json").path, contents: Data("{}".utf8), attributes: [.posixPermissions: 0o664])
        return (dir, png)
    }

    @Test("保存先は環境変数 WORK_KEYING_DATA_DIR で変わらない")
    func envIgnored() {
        let before = DataPaths.default()
        setenv(LegacyDataLocation.environmentKey, "/tmp/wk-should-not-be-used", 1)
        defer { unsetenv(LegacyDataLocation.environmentKey) }
        #expect(DataPaths.default() == before)
        #expect(!DataPaths.default().root.path.hasPrefix("/tmp/wk-should-not-be-used"))
    }

    @Test("ルートがシンボリックリンクなら所有せず、リンク先を作らない・読まない・書かない・消さない")
    func symlinkRoot() throws {
        let (foreign, png) = try makeForeignDir("wk-foreign")
        let link = tempDir("wk-link")
        defer { try? FileManager.default.removeItem(at: foreign); try? FileManager.default.removeItem(at: link) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: foreign)
        let store = DataStore(paths: DataPaths(root: link))
        #expect(!store.isAvailable && !store.imagesAvailable)
        if case .unavailable = store.loadHistory() {} else { Issue.record("リンク先の履歴を読んだ") }
        #expect(!store.saveSettings(AppSettings()))
        #expect(!store.saveHistory(ClipboardHistory()))
        #expect(throws: (any Error).self) { try store.writeImage(Data([2]), fileName: "\(UUID().uuidString).png") }
        _ = store.removeImages([png])
        #expect(store.imageURL(png) == nil)
        let names = Set(try FileManager.default.contentsOfDirectory(atPath: foreign.path))
        #expect(names == ["images", "history.json"])
        #expect(FileManager.default.fileExists(atPath: foreign.appendingPathComponent("images/\(png)").path))
        #expect(fileMode(foreign) == 0o775)
        #expect(fileMode(foreign.appendingPathComponent("history.json")) == 0o664)
    }

    @Test("images だけがシンボリックリンクなら画像を使わない（設定・履歴は保存する）")
    func symlinkImages() throws {
        let (foreign, png) = try makeForeignDir("wk-foreign-img")
        let root = tempDir("wk-root")
        defer { try? FileManager.default.removeItem(at: foreign); try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("images"),
                                                   withDestinationURL: foreign.appendingPathComponent("images"))
        let store = DataStore(paths: DataPaths(root: root))
        #expect(store.isAvailable && !store.imagesAvailable)
        #expect(store.saveSettings(AppSettings()))
        #expect(throws: (any Error).self) { try store.writeImage(Data([2]), fileName: "\(UUID().uuidString).png") }
        _ = store.removeImages([png])
        #expect(try FileManager.default.contentsOfDirectory(atPath: foreign.appendingPathComponent("images").path) == [png])
    }

    @Test("保存先の場所にファイルがあれば使わず、そのファイルを変えない")
    func fileInTheWay() throws {
        let root = tempDir("wk-file")
        defer { try? FileManager.default.removeItem(at: root) }
        FileManager.default.createFile(atPath: root.path, contents: Data("mine".utf8), attributes: [.posixPermissions: 0o644])
        let store = DataStore(paths: DataPaths(root: root))
        #expect(!store.isAvailable)
        #expect(!store.saveHistory(ClipboardHistory()))
        #expect(try Data(contentsOf: root) == Data("mine".utf8))
        #expect(fileMode(root) == 0o644)
    }

    @Test("起動後に保存先がリンクへ差し替えられたら、書き込み・削除の直前に止める")
    func swappedAfterLaunch() throws {
        let (foreign, png) = try makeForeignDir("wk-foreign-swap")
        let root = tempDir("wk-swap")
        defer { try? FileManager.default.removeItem(at: foreign); try? FileManager.default.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        #expect(store.isAvailable && store.imagesAvailable)
        try FileManager.default.removeItem(at: root)
        try FileManager.default.createSymbolicLink(at: root, withDestinationURL: foreign)
        #expect(!store.saveHistory(ClipboardHistory()))
        #expect(throws: (any Error).self) { try store.writeImage(Data([2]), fileName: "\(UUID().uuidString).png") }
        _ = store.removeImages([png])
        #expect(FileManager.default.fileExists(atPath: foreign.appendingPathComponent("images/\(png)").path))
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: foreign.path)) == ["images", "history.json"])
    }

    @Test("所有する場所では保存・読み戻し・アプリの画像の削除ができ、アプリ以外の名前は消さない")
    func ownedWorks() throws {
        let root = tempDir("wk-owned3")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        #expect(store.isAvailable && store.imagesAvailable)
        var h = ClipboardHistory()
        h.add(ClipboardItem.fromText("hello", now: Date(timeIntervalSince1970: 100))!)
        #expect(store.saveHistory(h))
        #expect(store.loadHistory().value == h)
        let png = "\(UUID().uuidString).png"
        try store.writeImage(Data([1]), fileName: png)
        FileManager.default.createFile(atPath: root.appendingPathComponent("images/notes.png").path, contents: Data([1]))
        #expect(throws: (any Error).self) { try store.writeImage(Data([1]), fileName: "../escape.png") }
        _ = store.removeImages([png, "notes.png"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("images").path) == ["notes.png"])
        #expect(fileMode(root) == 0o700)
    }

    @Test("--demo の見本データ置き場は毎回新しい名前で、既存のフォルダを使わない")
    func demoPathsAreFresh() {
        let a = DataPaths.demo(), b = DataPaths.demo()
        #expect(a.root != b.root)
        #expect(!FileManager.default.fileExists(atPath: a.root.path))
    }
}

@Suite("R3 中1: 同じ世代の機密判定を経路・時刻で変えない")
struct R3SharedVerdictTests {
    @Test("一度機密と判定した世代は、直前アプリの期限が切れても監視・プレビュー・スニペットで機密のまま")
    func stickyAfterHintExpiry() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("p@ss")) // 出所マーカーなし（1Password からのコピー直後に切替）
        let ledger = ProtectionLedger()
        var tracker = RecentAppTracker(window: 1.5)
        tracker.didResignFront(onePassword, at: 10)
        let early = SourceHints(frontmost: "com.apple.Notes", recent: tracker.recent(now: 10.2))
        let late = SourceHints(frontmost: "com.apple.Notes", recent: tracker.recent(now: 20))
        #expect(late.recent.isEmpty)

        let cap = ClipboardCapture.capture(from: pb, lastChangeCount: 0, hints: early, options: opts, ledger: ledger)
        #expect(cap == .ignored(changeCount: 1, reason: "app:\(onePassword)"))
        // 時間が経ち、手掛かりからは 1Password が消えた
        #expect(ClipboardPreview.textState(pb, hints: late, excluded: defaultExcluded, ledger: ledger) == .protected)
        if case .blocked = ClipboardCopier(pasteboard: pb).prepare(.snippet(wrap), hints: late, excluded: defaultExcluded, ledger: ledger) {} else {
            Issue.record("期限切れ後にスニペットが機密を使った")
        }
        if case .ignored = ClipboardCapture.capture(from: pb, lastChangeCount: 0, hints: late, options: opts, ledger: ledger) {} else {
            Issue.record("期限切れ後に監視が保存した")
        }
        #expect(pb.textReads == 0)
    }

    @Test("プレビューが先に機密と判定した世代は、後の監視・スニペットでも機密")
    func previewFirst() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("p@ss"))
        let ledger = ProtectionLedger()
        #expect(ClipboardPreview.textState(pb, hints: SourceHints(frontmost: onePassword), excluded: defaultExcluded, ledger: ledger) == .protected)
        let other = SourceHints(frontmost: "com.apple.Safari")
        if case .ignored = ClipboardCapture.capture(from: pb, lastChangeCount: 0, hints: other, options: opts, ledger: ledger) {} else {
            Issue.record("監視が保存した")
        }
        #expect(ready(ClipboardCopier(pasteboard: pb).prepare(.snippet(wrap), hints: other, excluded: defaultExcluded, ledger: ledger)) == nil)
    }

    @Test("新しい世代は改めて判定する（前の世代の機密判定を引き継がない）")
    func newGenerationFresh() {
        let pb = FakePasteboard()
        let ledger = ProtectionLedger()
        pb.externalCopy(FakePasteboard.text("p@ss", extra: concealed))
        #expect(ClipboardPreview.textState(pb, hints: noHints, excluded: [], ledger: ledger) == .protected)
        pb.externalCopy(FakePasteboard.text("normal"))
        #expect(ClipboardPreview.textState(pb, hints: noHints, excluded: [], ledger: ledger) == .text("normal"))
    }

    @Test("覚える世代の数には上限があり、新しい世代を優先して残す")
    func bounded() {
        let ledger = ProtectionLedger(capacity: 4)
        for g in 1...10 { ledger.markProtected(g, reason: "r\(g)") }
        #expect(ledger.count == 4)
        #expect(ledger.reason(for: 1) == nil)
        #expect(ledger.reason(for: 10) == "r10")
    }
}

@Suite("R3 中2: 同期の全表現読み取りをしない・キャンセル情報を進行中だけに持つ")
struct R3ReadAndCacheTests {
    @Test("スニペットは {{clipboard}} 用のテキストと出所マーカー以外の表現を読まない")
    func snippetReadsOnlyText() throws {
        let pb = FakePasteboard()
        pb.externalCopy([[PasteboardType.utf8Text: Data("hi".utf8), PasteboardType.png: Data(count: 1_000_000),
                          "com.example.lazy": Data(count: 10), ClipboardFilter.sourceType: Data("com.apple.Notes".utf8)]])
        let p = try #require(ready(ClipboardCopier(pasteboard: pb).prepare(.snippet(wrap), hints: noHints, excluded: [])))
        #expect(p.representations[PasteboardType.utf8Text] == Data("翻訳して: hi".utf8))
        #expect(Set(pb.readTypes).isSubset(of: [PasteboardType.utf8Text, ClipboardFilter.sourceType]))
    }

    @Test("取り消した読み込みの結果は使わず、終わった読み込みは忘れる（件数が増え続けない）")
    func inflightBounded() {
        var loads = InflightLoads()
        let a = loads.begin("A.png@96")
        let b = loads.begin("A.png@1400")
        let c = loads.begin("B.png@96")
        loads.cancel { $0.hasPrefix("A.png@") }
        let ra = loads.finish("A.png@96", id: a)
        let rb = loads.finish("A.png@1400", id: b)
        let rc = loads.finish("B.png@96", id: c)
        #expect(!ra && !rb && rc)
        #expect(loads.count == 0)
        for i in 0..<1000 {
            let id = loads.begin("\(i).png@96")
            _ = loads.finish("\(i).png@96", id: id)
        }
        #expect(loads.count == 0)
    }

    @Test("同じ画像を同時に読んでも、それぞれの結果を使える")
    func concurrentSameKey() {
        var loads = InflightLoads()
        let a = loads.begin("A.png@96")
        let b = loads.begin("A.png@96")
        let ra = loads.finish("A.png@96", id: a)
        let rb = loads.finish("A.png@96", id: b)
        let again = loads.finish("A.png@96", id: b) // 二重に使わない
        #expect(ra && rb && !again)
    }
}

@Suite("R3 中3: 旧版のカスタム保存先のデータを黙って空にしない")
struct R3LegacyLocationTests {
    @Test("WORK_KEYING_DATA_DIR の直下と WorkKeying/ に残るデータを検出する（読み込み・移動はしない）")
    func detects() throws {
        let base = tempDir("wk-legacy")
        defer { try? FileManager.default.removeItem(at: base) }
        let child = base.appendingPathComponent("WorkKeying")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: base.appendingPathComponent("history.json").path, contents: Data("{}".utf8))
        FileManager.default.createFile(atPath: child.appendingPathComponent("settings.json").path, contents: Data("{}".utf8))
        let found = LegacyDataLocation.detect(environment: [LegacyDataLocation.environmentKey: base.path], current: DataPaths.default())
        #expect(found.map(\.lastPathComponent) == [base.lastPathComponent, "WorkKeying"])
        #expect(try Data(contentsOf: base.appendingPathComponent("history.json")) == Data("{}".utf8))
    }

    @Test("環境変数が無い・データが無い・今の保存先と同じなら何も出さない")
    func nothing() throws {
        #expect(LegacyDataLocation.detect(environment: [:], current: DataPaths.default()).isEmpty)
        let empty = tempDir("wk-legacy-empty")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        #expect(LegacyDataLocation.detect(environment: [LegacyDataLocation.environmentKey: empty.path], current: DataPaths.default()).isEmpty)
        let cur = tempDir("wk-legacy-cur")
        try FileManager.default.createDirectory(at: cur, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cur) }
        FileManager.default.createFile(atPath: cur.appendingPathComponent("history.json").path, contents: Data("{}".utf8))
        #expect(LegacyDataLocation.detect(environment: [LegacyDataLocation.environmentKey: cur.path], current: DataPaths(root: cur)).isEmpty)
    }
}

@Suite("R3 軽微1: ファイルのコピーを文字列として履歴に入れない")
struct R3FileCopyTests {
    let fileURL = Data("file:///private/tmp/report.pdf".utf8)

    @Test("ファイル URL とテキスト（ファイル名）を含むコピーは保存しない")
    func fileWithText() {
        let pb = FakePasteboard()
        pb.externalCopy([[PasteboardType.fileURL: fileURL, PasteboardType.utf8Text: Data("report.pdf".utf8)]])
        #expect(ClipboardCapture.capture(from: pb, lastChangeCount: 0, hints: noHints, options: opts) == .nothing(changeCount: 1))
        #expect(pb.textReads == 0)
    }

    @Test("スニペットの {{clipboard}} にもファイル名を使わない（履歴と同じ扱い）")
    func snippetIgnoresFileName() {
        let pb = FakePasteboard()
        pb.externalCopy([[PasteboardType.fileURL: fileURL, PasteboardType.utf8Text: Data("report.pdf".utf8)]])
        #expect(ClipboardPreview.textState(pb, hints: noHints, excluded: []) == .empty)
    }

    @Test("ファイル URL とアイコン（TIFF）だけのコピーは保存しない・PNG 本体を持つものは画像として扱う")
    func fileImages() {
        let icon = FakePasteboard()
        icon.externalCopy([[PasteboardType.fileURL: fileURL, PasteboardType.tiff: Data([1])]])
        #expect(ClipboardCapture.capture(from: icon, lastChangeCount: 0, hints: noHints, options: opts) == .nothing(changeCount: 1))
        let png = FakePasteboard()
        png.externalCopy([[PasteboardType.fileURL: fileURL, PasteboardType.png: Data([1, 2])]])
        #expect(ClipboardCapture.capture(from: png, lastChangeCount: 0, hints: noHints, options: opts)
                == .captured(changeCount: 1, payload: .image(Data([1, 2]), isPNG: true), sourceBundleID: nil))
    }

    @Test("通常のテキストのコピーは従来どおり保存する")
    func plainText() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("hello"))
        #expect(ClipboardCapture.capture(from: pb, lastChangeCount: 0, hints: noHints, options: opts)
                == .captured(changeCount: 1, payload: .text("hello"), sourceBundleID: nil))
    }
}
