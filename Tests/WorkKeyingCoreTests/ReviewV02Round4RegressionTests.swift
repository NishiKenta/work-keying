import Darwin
import Foundation
import Testing
@testable import WorkKeyingCore

// Codex v0.2 第4回レビュー（docs/codex-review-v02-round4.md）への対応の回帰テスト。

private let fm = FileManager.default
private let perl = "/usr/bin/perl"
private let hasPerl = FileManager.default.isExecutableFile(atPath: perl)

private func image(_ name: String) -> ClipboardItem {
    ClipboardItem(kind: .image, imageFileName: name, contentHash: "i:\(name)", createdAt: Date(timeIntervalSince1970: 1000))
}

private func exists(_ root: URL, _ name: String) -> Bool {
    fm.fileExists(atPath: root.appendingPathComponent("images/\(name)").path)
}

private func lock(_ url: URL, _ on: Bool) { _ = chflags(url.path, on ? UInt32(UF_IMMUTABLE) : 0) }

/// 別のプロセスで、ディレクトリを排他ロック（flock）する。アプリの DataStore と同じ種類のロックを、別のプロセスから取る。
/// 取れたら "locked" と出力し、標準入力が閉じられるまでロックを持ち続ける。取れなければ終了コード 3
/// （DataStore と同じく、使用中なら 0.5 秒まで取り直してから諦める）。
private final class LockingProcess {
    static let script = """
    use Fcntl qw(:flock);
    open(my $d, "<", $ARGV[0]) or exit 2;
    my $ok = 0;
    for (1..50) { if (flock($d, LOCK_EX | LOCK_NB)) { $ok = 1; last } select(undef, undef, undef, 0.01); }
    exit 3 unless $ok;
    $| = 1; print "locked\\n";
    my $wait = <STDIN>;
    exit 0;
    """
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()

    init(directory: URL) throws {
        process.executableURL = URL(fileURLWithPath: perl)
        process.arguments = ["-e", Self.script, directory.path]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
    }

    /// ロックを取れたか（"locked" が出力されるか、取れずに終了するまで待つ）。
    func waitUntilLocked() -> Bool {
        String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).hasPrefix("locked")
    }

    /// 標準入力を閉じてプロセスを終わらせ（ロックが外れる）、終了コードを返す。
    @discardableResult
    func finish() -> Int32 {
        try? input.fileHandleForWriting.close()
        process.waitUntilExit()
        return process.terminationStatus
    }
}

/// 最初の1回だけ true を返す。
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func first() -> Bool { lock.lock(); defer { lock.unlock() }; let f = !used; used = true; return f }
}

private final class R4ResultLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(HistoryPersister.Result, Bool)] = []
    func add(_ r: HistoryPersister.Result) { lock.lock(); items.append((r, Thread.isMainThread)); lock.unlock() }
    var values: [(result: HistoryPersister.Result, onMainThread: Bool)] {
        lock.lock(); defer { lock.unlock() }
        return items.map { ($0.0, $0.1) }
    }
}

// MARK: - 重大1

@Suite("v0.2 R4 重大1: 保存先を同時に使えるのは1つだけ（別のプロセス・別の版と同時に更新しない）")
struct R4SingleWriterTests {
    @Test("取り込み中の画像がある保存先を、もう1つの DataStore（後から起動した別の Work Keying）は読めない・書けない・消せない")
    func secondInstanceCannotTouchInflightImage() throws {
        let root = tempDir("wk-r4-two")
        defer { try? fm.removeItem(at: root) }
        let png = "\(UUID().uuidString).png"
        do {
            // 先に起動した側: 台帳に記録して PNG を書いた（履歴はまだ保存していない）
            let a = DataStore(paths: DataPaths(root: root))
            #expect(a.isAvailable && !a.lockedByAnotherInstance)
            let pa = HistoryPersister(store: a, delay: 0)
            #expect(pa.registerUnconfirmed(png))
            try a.writeImage(Data([1, 2, 3]), fileName: png)

            // 後から起動した側: 同じ保存先を開く → ロックを取れないので、何も読めない・書けない・消せない
            let b = DataStore(paths: DataPaths(root: root))
            #expect(b.lockedByAnotherInstance)
            #expect(!b.isAvailable && !b.imagesAvailable)
            #expect(b.loadPendingImages().isEmpty)          // 相手の台帳（取り込み中の画像）を読めない
            if case .unavailable = b.loadHistory() {} else { Issue.record("ロックされた保存先の履歴を読んだ") }
            let pb = HistoryPersister(store: b, delay: 0)
            #expect(pb.unconfirmedCount == 0)
            pb.schedule(ClipboardHistory(items: [ClipboardItem.fromText("text from the other instance")!]))
            #expect(!pb.flush())                             // テキスト履歴を保存できない
            pb.discard(png)                                  // 消す経路を直接呼んでも消せない
            pb.flush()
            #expect(!b.saveSettings(AppSettings()) && !b.saveSnippets([]))
            #expect(throws: (any Error).self) { try b.writeImage(Data([9]), fileName: "\(UUID().uuidString).png") }
            #expect(exists(root, png))                       // 取り込み中の PNG は残っている
            #expect(!fm.fileExists(atPath: root.appendingPathComponent(DataPaths.historyName).path))

            // 先に起動した側が履歴を保存する → 画像の実体も参照も揃っている
            pa.schedule(ClipboardHistory(items: [image(png)]))
            #expect(pa.flush())
            #expect(a.readImage(png) == Data([1, 2, 3]))
            #expect(a.loadHistory().value?.items.compactMap(\.imageFileName) == [png])
        }
        // 両方とも終了した後に起動すれば、普通に使える
        let c = DataStore(paths: DataPaths(root: root))
        #expect(c.isAvailable && !c.lockedByAnotherInstance)
        #expect(c.loadHistory().value?.items.compactMap(\.imageFileName) == [png])
        #expect(c.readImage(png) == Data([1, 2, 3]))
    }

    @Test("別のプロセスが保存先をロックしている間は、DataStore は保存先に触れない。そのプロセスが終われば使える",
          .enabled(if: hasPerl))
    func lockedByAnotherProcess() throws {
        let root = tempDir("wk-r4-proc")
        defer { try? fm.removeItem(at: root) }
        let png = "\(UUID().uuidString).png"
        do {
            let s = DataStore(paths: DataPaths(root: root))
            try s.writeImage(Data([7]), fileName: png)
            #expect(s.saveHistory(ClipboardHistory(items: [image(png)])))
            #expect(s.savePendingImages(PendingImages(unconfirmed: [png])))
        }
        let before = try fm.contentsOfDirectory(atPath: root.path).sorted()

        let other = try LockingProcess(directory: root) // 別のプロセス（別の Work Keying）が保存先を使用中
        #expect(other.waitUntilLocked())
        do {
            let s = DataStore(paths: DataPaths(root: root))
            #expect(s.lockedByAnotherInstance && !s.isAvailable)
            let p = HistoryPersister(store: s, delay: 0)
            #expect(p.unconfirmedCount == 0)                 // 台帳を読んでいない
            p.schedule(ClipboardHistory())                   // 画像を参照しない履歴を保存しようとしても
            #expect(!p.flush())
            #expect(exists(root, png))                       // 画像は消えない
            #expect(try fm.contentsOfDirectory(atPath: root.path).sorted() == before) // 何も作らない・書かない
        }
        #expect(other.finish() == 0)

        let s = DataStore(paths: DataPaths(root: root))     // 相手が終了した後
        #expect(s.isAvailable && !s.lockedByAnotherInstance)
        #expect(s.loadHistory().value?.items.count == 1)
    }

    @Test("DataStore が保存先を使っている間は、別のプロセスはロックを取れない。DataStore を解放すると取れる",
          .enabled(if: hasPerl))
    func otherProcessIsLockedOut() throws {
        let root = tempDir("wk-r4-proc2")
        defer { try? fm.removeItem(at: root) }
        do {
            let s = DataStore(paths: DataPaths(root: root))
            #expect(s.isAvailable)
            let other = try LockingProcess(directory: root)
            #expect(!other.waitUntilLocked())
            #expect(other.finish() == 3)                     // 使用中なので取れない
            #expect(s.saveHistory(ClipboardHistory()))       // こちらは使い続けられる
        }
        let other = try LockingProcess(directory: root)
        #expect(other.waitUntilLocked())
        #expect(other.finish() == 0)
    }

    @Test("ロックは保存先ごと。別の保存先（見本データなど）は同時に使える。ロックは DataStore を解放すると外れる")
    func lockIsPerDirectory() {
        let r1 = tempDir("wk-r4-a"), r2 = tempDir("wk-r4-b")
        defer { try? fm.removeItem(at: r1); try? fm.removeItem(at: r2) }
        let a = DataStore(paths: DataPaths(root: r1))
        let b = DataStore(paths: DataPaths(root: r2))
        #expect(a.isAvailable && b.isAvailable)
        #expect(DataStore(paths: DataPaths(root: r1)).lockedByAnotherInstance)
        // 同じディレクトリを開き直したものとも排他になる（ロックは開いたファイルごと）
        let r3 = tempDir("wk-r4-c")
        defer { try? fm.removeItem(at: r3) }
        let first = OwnedDirectory.open(path: r3.path), second = OwnedDirectory.open(path: r3.path)
        #expect(first?.lockExclusive() == .acquired)
        #expect(second?.lockExclusive() == .heldByAnother)
    }

    @Test("ロックに対応していない旧版の台帳（pending-images.json）は読まない・書かない・消さない。この版の取り込み中の画像は旧版の台帳に載らない")
    func legacyLedgerIsNotShared() throws {
        #expect(DataPaths.pendingImagesName != DataPaths.legacyPendingImagesName)
        #expect(!DataStore.isHistoryFileName(DataPaths.pendingImagesName))
        let root = tempDir("wk-r4-legacy")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        // 旧版が取り込み中の画像（旧版の台帳にだけ載っていて、まだどの履歴にも無い）
        let theirs = "\(UUID().uuidString).png"
        try store.writeImage(Data([1]), fileName: theirs)
        let legacy = root.appendingPathComponent(DataPaths.legacyPendingImagesName)
        let legacyContent = Data(#"{"deletes":[],"unconfirmed":["\#(theirs)"]}"#.utf8)
        try legacyContent.write(to: legacy)

        let p = HistoryPersister(store: store, delay: 0)
        #expect(p.unconfirmedCount == 0)                      // 旧版の台帳を読まない
        p.schedule(ClipboardHistory(items: [ClipboardItem.fromText("text")!]))
        #expect(p.flush())
        #expect(exists(root, theirs))                         // 旧版が取り込み中の画像を消さない

        // この版の取り込み中の画像は、新しい名前の台帳にだけ載る（旧版は読まないので、旧版が消す手掛かりにならない）
        let ours = "\(UUID().uuidString).png"
        #expect(p.registerUnconfirmed(ours))
        try store.writeImage(Data([2]), fileName: ours)
        #expect(store.loadPendingImages().unconfirmed == [ours])
        #expect(try Data(contentsOf: legacy) == legacyContent) // 旧版の台帳は書き換えない
        #expect(!String(decoding: try Data(contentsOf: legacy), as: UTF8.self).contains(ours))
    }

    @Test("別の版の見分け方: 実行ファイル名が同じで Bundle ID が違うプロセス（自分自身と、別のアプリは除く）")
    func foreignCopy() {
        let own = "io.github.nishikenta.workkeying"
        func foreign(_ exe: String?, _ id: String?, pid: Int32 = 200) -> Bool {
            InstanceGuard.isForeignCopy(executableName: exe, bundleID: id, pid: pid, ownBundleID: own, ownPID: 100)
        }
        #expect(foreign("WorkKeying", "com.example.older-build"))   // Bundle ID が違う旧版
        #expect(foreign("WorkKeying", nil))                          // バンドルなしで動いているもの
        #expect(!foreign("WorkKeying", own))                         // 同じ Bundle ID のコピーは flock が排他にする
        #expect(!foreign("WorkKeying", "com.example.older-build", pid: 100)) // 自分自身
        #expect(!foreign("Safari", "com.apple.Safari"))
        #expect(!foreign(nil, nil))
    }
}

// MARK: - 中1

@Suite("v0.2 R4 中1: 画像の取り消し（discard）は呼び出し元を待たせない")
struct R4DiscardOffMainThreadTests {
    @Test("保存キューが塞がっていても discard はすぐ戻り、照合と削除は保存キューで後から行われる")
    func discardReturnsWithoutWaiting() throws {
        let root = tempDir("wk-r4-discard")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        let p = HistoryPersister(store: store, delay: 0)
        let png = "\(UUID().uuidString).png"
        #expect(p.registerUnconfirmed(png))
        try store.writeImage(Data([1]), fileName: png)

        // 保存キューを、最初の保存の結果通知の中で止めておく（履歴の照合に時間がかかっている状況の代わり）
        let started = DispatchSemaphore(value: 0), gate = DispatchSemaphore(value: 0)
        let once = Once()
        p.onResult { _ in if once.first() { started.signal(); gate.wait() } }
        p.schedule(ClipboardHistory(items: [ClipboardItem.fromText("text")!])) // 画像は取り込み中のまま
        started.wait()
        #expect(exists(root, png))

        // この状態で取り消す。ファイルの読み書きを待たずに戻ること（別スレッドから呼び、戻ったことを確かめる）
        let returned = DispatchSemaphore(value: 0)
        Thread.detachNewThread { p.discard(png); returned.signal() }
        #expect(returned.wait(timeout: .now() + 5) == .success)
        #expect(exists(root, png))               // まだ片付けていない（保存キューの順番待ち）
        #expect(p.pendingDeleteCount == 1)

        gate.signal()
        #expect(p.flush())                       // flush は取り消しの片付けも待つ
        #expect(!exists(root, png))
        #expect(p.pendingDeleteCount == 0)
    }

    @MainActor
    @Test("メインスレッドから discard を呼んでも、履歴ファイルの照合・削除・結果の通知はメインスレッドで行わない")
    func discardWorkRunsOffMainThread() throws {
        #expect(Thread.isMainThread)
        let root = tempDir("wk-r4-main")
        let png = "\(UUID().uuidString).png"
        let url = root.appendingPathComponent("images/\(png)")
        defer { lock(url, false); try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        let p = HistoryPersister(store: store, delay: 0)
        #expect(p.registerUnconfirmed(png))
        try store.writeImage(Data([1]), fileName: png)
        lock(url, true)                          // 消せない画像にして、片付けの結果（削除の失敗）が通知されるようにする
        let log = R4ResultLog()
        p.onResult { log.add($0) }

        p.discard(png)
        #expect(p.flushResult().failedImageDeletes == 1)
        let results = log.values
        #expect(results.count == 1)
        #expect(results.first?.result.pendingImageDeletes == 1)
        #expect(results.first?.onMainThread == false) // 片付けは保存キューで行われた

        lock(url, false)
        p.schedule(ClipboardHistory())
        #expect(p.flush())
        #expect(!fm.fileExists(atPath: url.path))
    }

    @Test("大きな履歴と複製（合計 約24 MiB）があっても discard はすぐ戻る。続けて取り消しても照合は溜まった分をまとめて行う")
    func discardIsFastWithLargeHistory() throws {
        let root = tempDir("wk-r4-large")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        // アプリの保存形式で大きな履歴を作る（1件 約100 KiB のテキスト × 80 件 ≒ 8 MiB）。複製を2つ置く
        let body = String(repeating: "0123456789abcdef", count: 6400)
        let items = (0..<80).map { ClipboardItem.fromText("\($0) \(body)", now: Date(timeIntervalSince1970: TimeInterval($0)))! }
        #expect(store.saveHistory(ClipboardHistory(items: items, limit: 300)))
        #expect(store.backupFile(DataPaths.historyName, label: "before-limit") != nil)
        #expect(store.backupFile(DataPaths.historyName, label: "before-limit") != nil)

        let p = HistoryPersister(store: store, delay: 0)
        var names: [String] = []
        for i in 0..<5 {
            let n = "\(UUID().uuidString).png"
            #expect(p.registerUnconfirmed(n))
            try store.writeImage(Data([UInt8(i)]), fileName: n)
            names.append(n)
        }
        let start = DispatchTime.now().uptimeNanoseconds
        for n in names { p.discard(n) }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        #expect(elapsed < 0.2, "discard 5回に \(elapsed) 秒かかった（ファイルの照合を待っている）")
        p.flush()
        #expect(names.allSatisfy { !exists(root, $0) })
        #expect(p.pendingDeleteCount == 0)
    }
}
