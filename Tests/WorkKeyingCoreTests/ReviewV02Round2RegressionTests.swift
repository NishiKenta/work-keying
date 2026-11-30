import Darwin
import Foundation
import Testing
@testable import WorkKeyingCore

// Codex v0.2 第2回レビュー（docs/codex-review-v02-round2.md）への対応の回帰テスト。

private let fm = FileManager.default

private func image(_ name: String, at t: TimeInterval) -> ClipboardItem {
    ClipboardItem(kind: .image, imageFileName: name, contentHash: "i:\(name)", createdAt: Date(timeIntervalSince1970: t))
}

private func exists(_ root: URL, _ name: String) -> Bool {
    fm.fileExists(atPath: root.appendingPathComponent("images/\(name)").path)
}

private func lock(_ url: URL, _ on: Bool) { _ = chflags(url.path, on ? UInt32(UF_IMMUTABLE) : 0) }

/// 画像51件の履歴（上限300で保存済み）と、全画像を「未確定」とした台帳を用意する（台帳から印を外せなかった状態）。
private func fixture51(_ root: URL) throws -> (DataStore, [String]) {
    let store = DataStore(paths: DataPaths(root: root))
    var items: [ClipboardItem] = []
    var names: [String] = []
    for i in 0..<51 {
        let n = "\(UUID().uuidString).png"
        try store.writeImage(Data([UInt8(i)]), fileName: n)
        items.append(image(n, at: TimeInterval(1000 + i)))
        names.append(n)
    }
    #expect(store.saveHistory(ClipboardHistory(items: items, limit: 300)))
    var s = AppSettings()
    s.historyLimit = 50
    #expect(store.saveSettings(s))
    #expect(store.savePendingImages(PendingImages(unconfirmed: names)))
    return (store, names)
}

@Suite("v0.2 R2 重大1: 台帳を書けなくても、残っている履歴ファイルが参照する画像は消さない")
struct R2LedgerFailureTests {
    @Test("51件を上限50件に切り詰めて複製 → 台帳をロック → 保存 → ロック解除して再起動 → 保存しても、複製が参照する画像は残る")
    func backupReferencedImageSurvivesLedgerFailure() throws {
        let root = tempDir("wk-r2-ledger")
        let ledger = root.appendingPathComponent(DataPaths.pendingImagesName)
        defer { lock(ledger, false); try? fm.removeItem(at: root) }
        let names: [String]
        let oldest: String // 切り詰めで外れる（最も古い）項目の画像
        let backup: String
        do {
            let (store, all) = try fixture51(root)
            names = all
            oldest = all[0]
            // 起動（AppModel と同じ順序）: 方針を決める → 切り詰めるので複製 → 保存
            let st = StartupState.resolve(settings: store.loadSettings(), history: store.loadHistory(), snippets: store.loadSnippets())
            #expect(st.trimmedAtStartup.compactMap(\.imageFileName) == [oldest])
            backup = try #require(store.backupFile(DataPaths.historyName, label: "before-limit"))
            lock(ledger, true) // 台帳だけ書けない
            let p = HistoryPersister(store: store, delay: 0)
            p.schedule(st.history)
            let r = p.flushResult()
            #expect(r.saved)
            #expect(!r.ledgerSaved)          // 台帳の失敗は履歴とは別に分かる
            #expect(exists(root, oldest))     // 複製が参照しているので消さない
        }
        // ロック解除 → 再起動（前の DataStore は解放済み）→ 通常の保存
        lock(ledger, false)
        let store2 = DataStore(paths: DataPaths(root: root))
        let p2 = HistoryPersister(store: store2, delay: 0)
        p2.schedule(try #require(store2.loadHistory().value))
        #expect(p2.flushResult().saved)
        #expect(exists(root, oldest))
        #expect(fm.fileExists(atPath: root.appendingPathComponent(backup).path))
        #expect(names.allSatisfy { exists(root, $0) })
        // 複製の画像は複製のものとして台帳から外れ、残り続けない
        #expect(store2.loadPendingImages().isEmpty)
    }

    @Test("history.json を外へ退避して欠けた状態で起動しても、前回の台帳の画像は消さない（台帳を使わない）")
    func missingHistoryIgnoresLedger() throws {
        let root = tempDir("wk-r2-missing")
        let away = tempDir("wk-r2-away")
        defer { try? fm.removeItem(at: root); try? fm.removeItem(at: away) }
        let (store, names) = try fixture51(root)
        try fm.createDirectory(at: away, withIntermediateDirectories: true)
        try fm.moveItem(at: store.paths.history, to: away.appendingPathComponent("history.json"))

        let load = store.loadHistory()
        // AppModel と同じ: 起動時に履歴を読めたときだけ前回の台帳を使う
        let p = HistoryPersister(store: store, delay: 0, trustSavedLedger: load.value != nil)
        #expect(p.unconfirmedCount == 0)
        p.schedule(ClipboardHistory(items: [ClipboardItem.fromText("new")!]))
        #expect(p.flush())
        #expect(names.allSatisfy { exists(root, $0) })
        // 退避した履歴を戻せば、画像も表示できる
        try fm.removeItem(at: store.paths.history)
        try fm.moveItem(at: away.appendingPathComponent("history.json"), to: store.paths.history)
        #expect(store.loadHistory().value?.items.count == 51)
    }

    @Test("保存先に退避した履歴（history.json.unreadable-*）が参照する画像も消さない")
    func preservedHistoryProtects() throws {
        let root = tempDir("wk-r2-preserved")
        defer { try? fm.removeItem(at: root) }
        let (store, names) = try fixture51(root)
        #expect(store.preserveUnreadable(DataPaths.historyName) != nil) // 読めない履歴として退避した、など
        let p = HistoryPersister(store: store, delay: 0) // 台帳を使う場合でも
        p.schedule(ClipboardHistory())
        #expect(p.flush())
        #expect(names.allSatisfy { exists(root, $0) })
    }

    @Test("壊れた JSON の複製があると、参照を確かめられないので何も消さない（v0.2 第3回で、文字列検索から「消さない」に変えた）")
    func brokenBackupStillProtects() throws {
        let root = tempDir("wk-r2-broken")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        let png = "\(UUID().uuidString).png"
        try store.writeImage(Data([1]), fileName: png)
        try Data("{ broken ... \"imageFileName\" : \"\(png)\"".utf8).write(to: root.appendingPathComponent("history.json.backup-x"))
        let p = HistoryPersister(store: store, delay: 0)
        p.schedule(ClipboardHistory(), deleting: [png])
        #expect(p.flush())
        #expect(exists(root, png))
        #expect(p.pendingDeleteCount == 1) // 確かめられない間は削除予定に残す（消さない）
    }

    @Test("読めない履歴ファイルがあると、何も消さずに削除予定に残す")
    func unreadableHistoryFileStopsDeletes() throws {
        let root = tempDir("wk-r2-unreadable")
        let backup = root.appendingPathComponent("history.json.backup-y")
        defer { chmod(backup.path, 0o600); try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        let png = "\(UUID().uuidString).png"
        try store.writeImage(Data([1]), fileName: png)
        try Data("{}".utf8).write(to: backup)
        chmod(backup.path, 0o000)
        let p = HistoryPersister(store: store, delay: 0)
        p.schedule(ClipboardHistory(), deleting: [png])
        let r = p.flushResult()
        #expect(r.saved)
        #expect(exists(root, png))
        #expect(r.pendingImageDeletes == 1)
        // 読めるようになれば消す
        chmod(backup.path, 0o600)
        p.schedule(ClipboardHistory())
        #expect(p.flush())
        #expect(!exists(root, png))
    }

    @Test("imageKeys(inText:) は UUID.png だけを拾う")
    func managedNames() {
        let id = UUID()
        let a = "\(id.uuidString).png"
        #expect(DataStore.imageKeys(inText: "x \(a) notes.png ../\(a)x") == [id])
    }
}

@Suite("v0.2 R2 中1: 台帳に記録できないときは画像を書かない")
struct R2RegisterRequiresLedgerTests {
    @Test("台帳をロックすると registerUnconfirmed は false（呼び出し側は画像を書かない）。解除すると true")
    func registerFailsWhenLedgerLocked() throws {
        let root = tempDir("wk-r2-register")
        let ledger = root.appendingPathComponent(DataPaths.pendingImagesName)
        defer { lock(ledger, false); try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        #expect(store.savePendingImages(PendingImages()))
        lock(ledger, true)
        let p = HistoryPersister(store: store, delay: 0)
        let png = "\(UUID().uuidString).png"
        #expect(!p.registerUnconfirmed(png))
        #expect(p.unconfirmedCount == 0)
        lock(ledger, false)
        #expect(p.registerUnconfirmed(png))
        #expect(store.loadPendingImages().unconfirmed == [png])
    }

    @Test("台帳を書けない間も削除予定はメモリに残り、書けるようになった保存で記録される")
    func deletesSurviveLedgerFailure() throws {
        let root = tempDir("wk-r2-deletes")
        let ledger = root.appendingPathComponent(DataPaths.pendingImagesName)
        let png = "\(UUID().uuidString).png"
        let url = root.appendingPathComponent("images/\(png)")
        defer { lock(ledger, false); lock(url, false); try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        try store.writeImage(Data([1]), fileName: png)
        #expect(store.savePendingImages(PendingImages()))
        lock(ledger, true)
        lock(url, true) // 画像も消せない
        let p = HistoryPersister(store: store, delay: 0)
        p.schedule(ClipboardHistory(), deleting: [png])
        let r = p.flushResult()
        #expect(r.saved && !r.ledgerSaved && r.pendingImageDeletes == 1)
        lock(ledger, false)
        p.schedule(ClipboardHistory())
        #expect(p.flushResult().ledgerSaved)
        #expect(store.loadPendingImages().deletes == [png])
    }
}

@Suite("v0.2 R2 中2: 押し続けているキーは1回押しで送らない")
struct R2SingleSendTests {
    @Test("Fn をホールド中は Fn の1回押しを止める。別のキーは送れる")
    func blocksSameKey() {
        #expect(HoldLedger.blocksSingleSend(of: .fnKey, held: [.fnKey]))
        #expect(HoldLedger.blocksSingleSend(of: KeyCombo(keyCode: KeyCode.fn, modifiers: KeyCombo.shift), held: [.fnKey]))
        #expect(!HoldLedger.blocksSingleSend(of: KeyCombo(keyCode: KeyCode.rightOption), held: [.fnKey]))
        #expect(!HoldLedger.blocksSingleSend(of: .fnKey, held: []))
    }
}

@Suite("v0.2 R2 中3: 選んだ .app を、同じ Bundle ID の別コピーより優先する")
struct R2PickedPathTests {
    private let picked = URL(fileURLWithPath: "/Volumes/Tools/Aqua Voice.app")
    private let other = URL(fileURLWithPath: "/Applications/Aqua Voice.app")

    private func resolver(ids: [URL: String], existing: Set<URL>) -> AppResolver {
        AppResolver(lookupBundleID: { _ in other }, bundleIDAt: { ids[$0] }, exists: { existing.contains($0) },
                    searchDirectories: [URL(fileURLWithPath: "/Applications")])
    }

    @Test("選んだ場所があり ID が一致すれば、Launch Services の別コピーより優先する")
    func pickedWins() {
        let r = resolver(ids: [picked: "com.aqua", other: "com.aqua"], existing: [picked, other])
        #expect(r.resolve(bundleID: "com.aqua", name: "Aqua Voice", path: picked.path) == picked)
        #expect(r.prefersPickedPath(bundleID: "com.aqua", path: picked.path))
    }

    @Test("選んだ場所が無い・ID が違うなら Launch Services（ID を確かめる）")
    func fallback() {
        let gone = resolver(ids: [other: "com.aqua"], existing: [other])
        #expect(gone.resolve(bundleID: "com.aqua", name: "", path: picked.path) == other)
        #expect(!gone.prefersPickedPath(bundleID: "com.aqua", path: picked.path))
        let mismatch = resolver(ids: [picked: "com.fake", other: "com.aqua"], existing: [picked, other])
        #expect(mismatch.resolve(bundleID: "com.aqua", name: "", path: picked.path) == other)
        // Launch Services が別の ID のアプリを返したら使わない
        let wrongLS = resolver(ids: [other: "com.fake"], existing: [other])
        #expect(wrongLS.resolve(bundleID: "com.aqua", name: "", path: "") == nil)
    }
}

@Suite("v0.2 R2 中4: URL の許可は、確認したときに開くアプリと結び付ける")
struct R2URLHandlerTests {
    private let app = URLHandlerRef(handler: "md.obsidian", path: "/Applications/Obsidian.app")
    private var approval: URLSchemeApproval { URLSchemeApproval(scheme: "Obsidian", app: app) }

    @Test("開くアプリが同じなら開ける。変わったら開かない（許可し直しが要る）")
    func handlerMustMatch() {
        let url = "obsidian://open?vault=x"
        #expect(approval.scheme == "obsidian")
        #expect((try? URLActionPolicy.check(url, approvals: [approval], currentHandler: app).get()) != nil)
        #expect(URLActionPolicy.check(url, approvals: [approval], currentHandler: URLHandlerRef(handler: "com.evil.app", path: "/Applications/Evil.app"))
                == .failure(.handlerChanged("obsidian")))
        // 登録時（開くアプリを渡さない）は許可の有無だけ
        #expect((try? URLActionPolicy.check(url, approvals: [approval]).get()) != nil)
        // Web URL は開くアプリに関係なく開ける
        #expect((try? URLActionPolicy.check("https://example.com", approvals: [], currentHandler: URLHandlerRef(handler: "x", path: "/x.app")).get()) != nil)
    }
}

@Suite("v0.2 R2 軽微1: 送る側のルールが原因で無効なときは、どのルールかを具体的に示す")
struct R2SyntheticMessageTests {
    @Test("F13→F14 を送る、F14→F15 を送る、F15 でパネル: F15 の理由に F14 のルールと「今は実行できません」が出る")
    func chainMessage() {
        let f13 = KeyCombo(keyCode: 0x69), f14 = KeyCombo(keyCode: 0x6B), f15 = KeyCombo(keyCode: 0x71)
        let a = ShortcutBinding(combo: f13, action: .sendKeys(f14))
        let b = ShortcutBinding(combo: f14, action: .sendKeys(f15))
        let c = ShortcutBinding(combo: f15, action: .showPanel)
        let s = AppSettings(bindings: [a, b, c])
        #expect(ShortcutValidator.isRunnable(a, in: s))
        #expect(!ShortcutValidator.isRunnable(b, in: s))
        #expect(!ShortcutValidator.isRunnable(c, in: s)) // 再発火の防止は維持する
        let msg = ShortcutValidator.issues(for: c, in: s).first { $0.level == .error }?.message ?? ""
        #expect(msg.contains("F14"))
        #expect(msg.contains("今は実行できません"))
        let msgB = ShortcutValidator.issues(for: b, in: s).first { $0.level == .error }?.message ?? ""
        #expect(msgB.contains("F13") && msgB.contains("繰り返し発火"))
    }

    @Test("送り合う2つのルールでも、理由の計算が終わる（再帰しない）")
    func mutualSendersTerminate() {
        let f13 = KeyCombo(keyCode: 0x69), f14 = KeyCombo(keyCode: 0x6B)
        let a = ShortcutBinding(combo: f13, action: .sendKeys(f14))
        let b = ShortcutBinding(combo: f14, action: .sendKeys(f13))
        let s = AppSettings(bindings: [a, b])
        #expect(!ShortcutValidator.isRunnable(a, in: s) && !ShortcutValidator.isRunnable(b, in: s))
    }
}
