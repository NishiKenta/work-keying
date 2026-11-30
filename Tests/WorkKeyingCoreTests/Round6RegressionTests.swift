import Darwin
import Foundation
import Testing
@testable import WorkKeyingCore

// Codex レビュー Round 6（docs/codex-review-round6.md）への対応の回帰テスト。

private let fm = FileManager.default

private func image(_ name: String, pinned: Bool = false, at t: TimeInterval = 100) -> ClipboardItem {
    var i = ClipboardItem(kind: .image, imageFileName: name, contentHash: "i:\(name)", createdAt: Date(timeIntervalSince1970: t))
    i.pinned = pinned
    return i
}

private func text(_ s: String, at t: TimeInterval) -> ClipboardItem {
    ClipboardItem.fromText(s, now: Date(timeIntervalSince1970: t))!
}

private func imageExists(_ root: URL, _ name: String) -> Bool {
    fm.fileExists(atPath: root.appendingPathComponent("images/\(name)").path)
}

/// ファイルをロックする（ユーザーの変更不可フラグ。unlink が EPERM で失敗する）。
private func lock(_ url: URL, _ on: Bool) {
    _ = chflags(url.path, on ? UInt32(UF_IMMUTABLE) : 0)
}

@Suite("R6 中1: 画像の削除に失敗したら削除予定に残し、次の保存で再試行する")
struct R6FailedDeleteTests {
    @Test("ロックで消せない画像は保留に残り、結果に削除失敗が出る。ロック解除後の保存で消える")
    func lockedImageStaysPending() throws {
        let root = tempDir("wk-r6-locked")
        let png = "\(UUID().uuidString).png"
        let url = root.appendingPathComponent("images/\(png)")
        defer { lock(url, false); try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        try store.writeImage(Data([1, 2]), fileName: png)
        lock(url, true)

        let p = HistoryPersister(store: store, delay: 0)
        let log = R6ResultLog()
        p.onResult { log.add($0) }
        p.schedule(ClipboardHistory(), deleting: [png])
        let r1 = p.flushResult()
        #expect(r1.saved)                          // JSON の保存は成功
        #expect(r1.failedImageDeletes == 1)        // 画像は消せなかった
        #expect(r1.pendingImageDeletes == 1)
        #expect(p.pendingDeleteCount == 1)         // 保留から外さない
        #expect(imageExists(root, png))

        lock(url, false)
        p.schedule(ClipboardHistory())             // 次の保存で再試行
        let r2 = p.flushResult()
        #expect(r2.saved && r2.failedImageDeletes == 0 && r2.pendingImageDeletes == 0)
        #expect(!imageExists(root, png))
        #expect(p.pendingDeleteCount == 0)
        #expect(log.values.map(\.failedImageDeletes) == [1, 0])
    }

    @Test("既に消えている画像は片付いたものとして保留から外す")
    func missingImageIsDone() throws {
        let root = tempDir("wk-r6-missing")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        let gone = "\(UUID().uuidString).png"
        let p = HistoryPersister(store: store, delay: 0)
        p.schedule(ClipboardHistory(), deleting: [gone])
        let r = p.flushResult()
        #expect(r.saved && r.pendingImageDeletes == 0 && r.failedImageDeletes == 0)
    }

    @Test("removeImages は「消した・もう無い」と「消せなかった」を分ける。images を使えなければ全件残す")
    func removeImagesClassifies() throws {
        let root = tempDir("wk-r6-classify")
        let a = "\(UUID().uuidString).png", b = "\(UUID().uuidString).png", c = "\(UUID().uuidString).png"
        let url = root.appendingPathComponent("images/\(b)")
        defer { lock(url, false); try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        try store.writeImage(Data([1]), fileName: a)
        try store.writeImage(Data([1]), fileName: b)
        lock(url, true)
        let (done, failed) = store.removeImages([a, b, c, "notes.png"])
        #expect(Set(done) == [a, c, "notes.png"])
        #expect(failed == [b])
        #expect(fm.fileExists(atPath: url.path))

        // images を所有できないとき（リンクに差し替えられたなど）は消さずに残す
        let other = tempDir("wk-r6-foreign")
        defer { try? fm.removeItem(at: other) }
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        let root2 = tempDir("wk-r6-noimages")
        defer { try? fm.removeItem(at: root2) }
        try fm.createDirectory(at: root2, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: root2.appendingPathComponent("images"), withDestinationURL: other)
        let s2 = DataStore(paths: DataPaths(root: root2))
        #expect(!s2.imagesAvailable)
        #expect(s2.removeImages([a]).failed == [a])
    }
}

@Suite("R6 中2: 上限を超えたピン留めを外して履歴から外れた画像も削除予定に入る")
struct R6UnpinDropTests {
    @Test("ピン留め画像51件・上限50件でピンを1件外すと、その項目が返り、保存後に画像が消える")
    func unpinOverLimitDeletesImage() throws {
        let root = tempDir("wk-r6-unpin")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        var items: [ClipboardItem] = []
        for i in 0..<51 {
            let name = "\(UUID().uuidString).png"
            try store.writeImage(Data([UInt8(i)]), fileName: name)
            items.append(image(name, pinned: true, at: TimeInterval(100 + i)))
        }
        var h = ClipboardHistory(items: items, limit: 50)
        #expect(h.items.count == 51) // ピン留めは上限で消えない
        let target = h.items.last!
        let dropped = h.togglePin(id: target.id)
        #expect(dropped.map(\.id) == [target.id])
        #expect(h.items.count == 50)

        // アプリの commit と同じ流れ: 外れた画像を削除予定に入れて保存
        let names = ImageJanitor.filesToDelete(removed: dropped, remaining: h.items)
        #expect(names == [target.imageFileName!])
        let p = HistoryPersister(store: store, delay: 0)
        p.schedule(h, deleting: names)
        #expect(p.flush())
        #expect(!imageExists(root, target.imageFileName!))
        #expect(h.items.allSatisfy { imageExists(root, $0.imageFileName!) })
    }

    @Test("ピン留めを増やしても、通常の項目は押し出されない（ピン留めと通常の空きが同じだけ動く）")
    func pinDoesNotPushOut() {
        var items = (0..<3).map { i -> ClipboardItem in var t = text("p\(i)", at: TimeInterval(10 + i)); t.pinned = true; return t }
        items.append(text("normal", at: 50))
        items.append(text("other", at: 40))
        var h = ClipboardHistory(items: items, limit: 5)
        #expect(h.togglePin(id: h.items.first { $0.text == "normal" }!.id).isEmpty)
        #expect(h.items.count == 5)
    }

    @Test("touch でも上限から外れた項目を返す（上限を超えた状態から）")
    func touchReturnsDropped() {
        var h = ClipboardHistory(items: [text("a", at: 1), text("b", at: 2)], limit: 5)
        #expect(h.touch(id: h.items[1].id).isEmpty)
    }
}

@Suite("R6 中3: 起動時の件数の上限は、設定と履歴で同じ検証済みの値を使い、切り詰める前に複製する")
struct R6StartupLimitTests {
    private func history(_ n: Int, limit: Int) -> ClipboardHistory {
        ClipboardHistory(items: (0..<n).map { text("t\($0)", at: TimeInterval($0)) }, limit: limit)
    }

    @Test("旧設定の上限1・履歴50件 → 設定も履歴も50件で、履歴は切り詰めない")
    func legacyLimitOneKeepsHistory() {
        var s = AppSettings()
        s.historyLimit = 1
        let st = StartupState.resolve(settings: .loaded(s), history: .loaded(history(50, limit: 300)), snippets: .missing)
        #expect(st.settings.historyLimit == 50)
        #expect(st.history.limit == 50)
        #expect(st.history.items.count == 50)
        #expect(st.trimmedAtStartup.isEmpty && !st.historyBackupBeforeSave)
    }

    @Test("上限が2000を超える旧設定 → 2000に揃え、外れる項目があれば保存前に複製する")
    func tooLargeLimitIsClampedWithBackup() {
        var s = AppSettings()
        s.historyLimit = 5000
        let st = StartupState.resolve(settings: .loaded(s), history: .loaded(history(2100, limit: 5000)), snippets: .missing)
        #expect(st.settings.historyLimit == 2000)
        #expect(st.history.limit == 2000)
        #expect(st.history.items.count == 2000)
        #expect(st.trimmedAtStartup.count == 100)
        #expect(st.historyBackupBeforeSave)
    }

    @Test("設定が無い・読めないときは履歴自身の上限を同じ範囲に収め、設定と履歴で一致させる")
    func missingSettingsUsesClampedHistoryLimit() {
        for sl in [StoredLoad<AppSettings>.missing, .unreadable] {
            var tiny = history(3, limit: 300)
            tiny.limit = 1 // 旧版のファイルに残った範囲外の上限（読み込み時点では切り詰めていない）
            let low = StartupState.resolve(settings: sl, history: .loaded(tiny), snippets: .missing)
            #expect(low.settings.historyLimit == 50 && low.history.limit == 50 && low.history.items.count == 3)
            let high = StartupState.resolve(settings: sl, history: .loaded(history(10, limit: 99_999)), snippets: .missing)
            #expect(high.settings.historyLimit == 2000 && high.history.limit == 2000)
        }
    }

    @Test("backupFile は元のファイルを残したまま、同じ中身を別名に複製する（上書きしない）")
    func backupFileCopies() throws {
        let root = tempDir("wk-r6-backup")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        let h = history(5, limit: 300)
        #expect(store.saveHistory(h))
        let original = try Data(contentsOf: store.paths.history)
        let b1 = try #require(store.backupFile(DataPaths.historyName, label: "before-limit"))
        let b2 = try #require(store.backupFile(DataPaths.historyName, label: "before-limit"))
        #expect(b1 != b2)
        #expect(try Data(contentsOf: root.appendingPathComponent(b1)) == original)
        #expect(try Data(contentsOf: store.paths.history) == original)
        #expect(fileMode(root.appendingPathComponent(b1)) == 0o600)
        #expect(store.backupFile("nothing.json", label: "x") == nil)
        // 一時ファイルが残らない
        #expect(try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".tmp") }.isEmpty)
    }
}

@Suite("R6 中4: 履歴を保存できない間は、新しい画像をディスクへ取り込まない")
struct R6NoImageWhileUnwritableTests {
    @Test("壊れた履歴を退避する前は取り込まず、退避して保存を再開すると取り込む")
    func captureFollowsHistoryWritable() throws {
        let root = tempDir("wk-r6-capture")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        try Data("{broken".utf8).write(to: store.paths.history)
        let st = StartupState.resolve(settings: store.loadSettings(), history: store.loadHistory(), snippets: store.loadSnippets())
        #expect(!st.historyWritable)
        #expect(!ImageCapturePolicy.allowed(historyWritable: st.historyWritable, imagesAvailable: store.imagesAvailable, saveImages: true))
        #expect(store.preserveUnreadable(DataPaths.historyName) != nil)
        let st2 = StartupState.resolve(settings: store.loadSettings(), history: store.loadHistory(), snippets: store.loadSnippets())
        #expect(ImageCapturePolicy.allowed(historyWritable: st2.historyWritable, imagesAvailable: store.imagesAvailable, saveImages: true))
        #expect(!ImageCapturePolicy.allowed(historyWritable: true, imagesAvailable: true, saveImages: false))
        #expect(!ImageCapturePolicy.allowed(historyWritable: true, imagesAvailable: false, saveImages: true))
    }
}

final class R6ResultLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [HistoryPersister.Result] = []
    func add(_ v: HistoryPersister.Result) { lock.lock(); _values.append(v); lock.unlock() }
    var values: [HistoryPersister.Result] { lock.lock(); defer { lock.unlock() }; return _values }
}
