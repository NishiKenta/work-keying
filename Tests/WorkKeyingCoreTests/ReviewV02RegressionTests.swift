import Darwin
import Foundation
import Testing
@testable import WorkKeyingCore

// Codex v0.2 独立レビュー（docs/codex-review-v02.md）への対応の回帰テスト。

private let fm = FileManager.default

private func image(_ name: String, pinned: Bool = false) -> ClipboardItem {
    var i = ClipboardItem(kind: .image, imageFileName: name, contentHash: "i:\(name)", createdAt: Date(timeIntervalSince1970: 100))
    i.pinned = pinned
    return i
}

private func exists(_ root: URL, _ name: String) -> Bool {
    fm.fileExists(atPath: root.appendingPathComponent("images/\(name)").path)
}

private func lock(_ url: URL, _ on: Bool) { _ = chflags(url.path, on ? UInt32(UF_IMMUTABLE) : 0) }

@Suite("v0.2 中1: 削除に失敗した画像は、再起動後も削除を再試行する")
struct V02PendingDeletesPersistTests {
    @Test("ロックで消せなかった画像は pending-images.json に残り、再起動後の保存で消える")
    func retryAfterRestart() throws {
        let root = tempDir("wk-v02-pending")
        let png = "\(UUID().uuidString).png"
        let url = root.appendingPathComponent("images/\(png)")
        defer { lock(url, false); try? fm.removeItem(at: root) }
        do {
            let store = DataStore(paths: DataPaths(root: root))
            try store.writeImage(Data([1]), fileName: png)
            lock(url, true)
            let p = HistoryPersister(store: store, delay: 0)
            p.schedule(ClipboardHistory(), deleting: [png])
            #expect(p.flushResult().failedImageDeletes == 1)
            #expect(store.loadPendingImages().deletes == [png])
        }
        // 終了 → ロック解除 → 再起動
        lock(url, false)
        let store = DataStore(paths: DataPaths(root: root))
        let p = HistoryPersister(store: store, delay: 0)
        #expect(p.pendingDeleteCount == 1)
        p.schedule(ClipboardHistory())
        let r = p.flushResult()
        #expect(r.saved && r.pendingImageDeletes == 0)
        #expect(!exists(root, png))
        #expect(store.loadPendingImages().isEmpty)
    }

    @Test("再起動後の最初の保存で、まだ履歴が参照している画像は消さない（外した操作が保存されないまま終了した場合）")
    func keepsReferencedAfterRestart() throws {
        let root = tempDir("wk-v02-pending-ref")
        defer { try? fm.removeItem(at: root) }
        let png = "\(UUID().uuidString).png"
        let h = ClipboardHistory(items: [image(png)])
        do {
            let store = DataStore(paths: DataPaths(root: root))
            try store.writeImage(Data([1]), fileName: png)
            #expect(store.saveHistory(h))
            #expect(store.savePendingImages(PendingImages(deletes: [png]))) // 外したが保存前に終了した
        }
        // 再起動（保存先を使えるのは DataStore 1つだけなので、前のものを解放してから開く）
        let p = HistoryPersister(store: DataStore(paths: DataPaths(root: root)), delay: 0)
        p.schedule(h) // 再起動後: 読み込んだ履歴（画像を参照）を保存
        #expect(p.flush())
        #expect(exists(root, png))
        #expect(p.pendingDeleteCount == 1) // 参照が外れて保存されるまで残す
    }
}

@Suite("v0.2 中2: 保存前に書いた画像は未確定として記録し、履歴に載らなければ回収する")
struct V02UnconfirmedImageTests {
    @Test("履歴に載らないまま終了した画像は、再起動後の保存で消える")
    func reclaimAfterRestart() throws {
        let root = tempDir("wk-v02-unconfirmed")
        defer { try? fm.removeItem(at: root) }
        let png = "\(UUID().uuidString).png"
        do {
            let store = DataStore(paths: DataPaths(root: root))
            let p = HistoryPersister(store: store, delay: 0)
            p.registerUnconfirmed(png)
            try store.writeImage(Data([1]), fileName: png)
            // ここで履歴の保存に失敗したまま終了した（履歴に載らない）
        }
        let store = DataStore(paths: DataPaths(root: root))
        #expect(store.loadPendingImages().unconfirmed == [png])
        let p = HistoryPersister(store: store, delay: 0)
        #expect(p.unconfirmedCount == 1)
        p.schedule(ClipboardHistory())
        #expect(p.flush())
        #expect(!exists(root, png))
        #expect(store.loadPendingImages().isEmpty)
    }

    @Test("取り込み中（まだ予約した履歴に入っていない）の画像は、同時に走った保存で消さない。載った保存で確定する")
    func inflightIsKeptAndConfirmed() throws {
        let root = tempDir("wk-v02-inflight")
        defer { try? fm.removeItem(at: root) }
        let png = "\(UUID().uuidString).png"
        do {
            let store = DataStore(paths: DataPaths(root: root))
            let p = HistoryPersister(store: store, delay: 0)
            p.registerUnconfirmed(png)
            try store.writeImage(Data([1]), fileName: png)
            p.schedule(ClipboardHistory(items: [ClipboardItem.fromText("x")!])) // 画像を含まない保存
            #expect(p.flush())
            #expect(exists(root, png))
            p.schedule(ClipboardHistory(items: [image(png)])) // 履歴に載った
            #expect(p.flush())
            #expect(exists(root, png))
            #expect(p.unconfirmedCount == 0)
            #expect(store.loadPendingImages().isEmpty)
        }
        // 再起動しても、確定した画像は消えない
        let p2 = HistoryPersister(store: DataStore(paths: DataPaths(root: root)), delay: 0)
        p2.schedule(ClipboardHistory(items: [image(png)]))
        #expect(p2.flush())
        #expect(exists(root, png))
    }

    @Test("使わなかった画像（取り消し・書き込み失敗）は消して、未確定から外す")
    func discardRemoves() throws {
        let root = tempDir("wk-v02-discard")
        defer { try? fm.removeItem(at: root) }
        let png = "\(UUID().uuidString).png"
        let store = DataStore(paths: DataPaths(root: root))
        let p = HistoryPersister(store: store, delay: 0)
        p.registerUnconfirmed(png)
        try store.writeImage(Data([1]), fileName: png)
        p.discard(png)
        p.flush() // 取り消しの片付けは保存キューで行う。終わるのを待つ
        #expect(!exists(root, png))
        #expect(p.unconfirmedCount == 0 && p.pendingDeleteCount == 0)
        #expect(store.loadPendingImages().isEmpty)
    }

    @Test("履歴の保存に失敗している間は、新しい画像を取り込まない")
    func captureStopsWhileSaveFailing() {
        #expect(ImageCapturePolicy.allowed(historyWritable: true, imagesAvailable: true, saveImages: true, historySaveFailing: false))
        #expect(!ImageCapturePolicy.allowed(historyWritable: true, imagesAvailable: true, saveImages: true, historySaveFailing: true))
    }
}

@Suite("v0.2 中3: 新しい版の設定は上書きしない")
struct V02NewerSettingsTests {
    @Test("この版より新しい version・未知の項目を含む設定は、読めた内容で動くが書き込み不可・移行対象外")
    func newerVersionIsReadOnly() throws {
        let root = tempDir("wk-v02-newer")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        var s = AppSettings()
        s.historyLimit = 500
        var obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as! [String: Any]
        obj["version"] = AppSettings.currentVersion + 1 // v0.3 で 3 が現行になったので、常に「次の版」を使う
        obj["futureOption"] = ["a": 1]
        let raw = try JSONSerialization.data(withJSONObject: obj)
        try raw.write(to: store.paths.settings)
        let st = StartupState.resolve(settings: store.loadSettings(), history: store.loadHistory(), snippets: store.loadSnippets())
        #expect(st.settingsFromNewerVersion)
        #expect(!st.settingsWritable && !st.saveSettingsNow)
        #expect(st.settingsMigratedFrom == nil)
        #expect(st.unreadableFiles.contains(DataPaths.settingsName))
        #expect(st.settings.historyLimit == 500) // 読めた内容で動く
        #expect(try Data(contentsOf: store.paths.settings) == raw) // 元ファイルはそのまま
    }

    @Test("今の版と同じ・古い版の設定は書き込める")
    func currentAndOlderWritable() throws {
        for v in [1, AppSettings.currentVersion] {
            var s = AppSettings()
            s.version = v
            let st = StartupState.resolve(settings: .loaded(s), history: .missing, snippets: .missing)
            #expect(st.settingsWritable && !st.settingsFromNewerVersion)
        }
    }
}

@Suite("v0.2 中5: 同じキーを複数のルールで押し続けても、最後の1つを離すまで離さない")
struct V02HoldLedgerTests {
    @Test("Fn を2つのルールで押す → 先に離した方では key-up を送らない")
    func sharedKey() {
        var l = HoldLedger()
        let a = UUID(), b = UUID()
        let r1 = l.press(owner: a, key: .fnKey)
        #expect(r1 == .sendDown) // key-down を送る
        let r2 = l.press(owner: b, key: .fnKey)
        #expect(r2 == .shared)   // 既に押している
        let r3 = l.release(owner: a)
        #expect(r3 == nil)           // まだ b が押している
        #expect(l.heldKeys == [.fnKey])
        let r4 = l.release(owner: b)
        #expect(r4 == .fnKey)        // 最後の1つ → key-up
        #expect(l.heldKeys.isEmpty)
        let r5 = l.release(owner: b)
        #expect(r5 == nil)           // 二重に離しても何もしない
    }

    @Test("別のキーは別々に離す。releaseAll は押しているキーをすべて返す")
    func separateKeysAndReleaseAll() {
        var l = HoldLedger()
        let a = UUID(), b = UUID()
        let opt = KeyCombo(keyCode: KeyCode.rightOption)
        let r6 = l.press(owner: a, key: .fnKey)
        #expect(r6 == .sendDown)
        let r7 = l.press(owner: b, key: opt)
        #expect(r7 == .sendDown)
        #expect(Set(l.releaseAll()) == [.fnKey, opt])
        #expect(!l.isHolding(a) && !l.isHolding(b))
    }

    @Test("key-up を送れなかったキーは再試行の対象に残り、成功・押し直しで外れる")
    func failedUpIsRetried() {
        var l = HoldLedger()
        let a = UUID()
        _ = l.press(owner: a, key: .fnKey)
        let up = l.release(owner: a)!
        l.upFailed(up)
        #expect(l.pendingUps == [.fnKey])
        l.upSucceeded(.fnKey)
        #expect(l.pendingUps.isEmpty)
        l.upFailed(.fnKey)
        _ = l.press(owner: a, key: .fnKey)
        #expect(l.pendingUps.isEmpty)
    }

    @Test("Fn ホールドのテンプレート2つを同時に足すと、両方とも実行できる（共有を HoldLedger で扱う前提）")
    func templatesShareFn() {
        var s = AppSettings(bindings: [])
        for t in ShortcutTemplate.all { _ = ShortcutTemplate.append(t.make(), to: &s.bindings) }
        let fnHolds = s.bindings.filter { if case .voiceInput(let v) = $0.action { return v.method == .hold && v.key == .fnKey } else { return false } }
        #expect(fnHolds.count >= 2)
        #expect(fnHolds.allSatisfy { ShortcutValidator.isRunnable($0, in: s) })
    }
}

@Suite("v0.2 中6: アプリの起動先は指定どおりに解決する")
struct V02AppResolverTests {
    private let chrome = URL(fileURLWithPath: "/Applications/Google Chrome.app")
    private let picked = URL(fileURLWithPath: "/Volumes/Tools/Picked.app")

    private func resolver(launchServices: [String: URL] = [:], ids: [URL: String], existing: Set<URL>) -> AppResolver {
        AppResolver(lookupBundleID: { launchServices[$0] }, bundleIDAt: { ids[$0] }, exists: { existing.contains($0) },
                    searchDirectories: [URL(fileURLWithPath: "/Applications")])
    }

    @Test("Bundle ID を指定したら、同名でも ID の違うアプリは起動しない")
    func bundleIDMustMatch() {
        let r = resolver(ids: [chrome: "com.example.fake"], existing: [chrome])
        #expect(r.resolve(bundleID: "com.google.Chrome", name: "Google Chrome", path: "") == nil)
        let ok = resolver(ids: [chrome: "com.google.Chrome"], existing: [chrome])
        #expect(ok.resolve(bundleID: "com.google.Chrome", name: "Google Chrome", path: "") == chrome)
    }

    @Test("選んだ場所が無ければ Launch Services（ID を読めて一致するときだけ）。見つからなければ選んだ場所（ID が一致するときだけ）")
    func launchServicesThenPickedPath() {
        let ls = URL(fileURLWithPath: "/Applications/Real.app")
        #expect(resolver(launchServices: ["com.x": ls], ids: [ls: "com.x"], existing: [ls]).resolve(bundleID: "com.x", name: "X", path: picked.path) == ls)
        #expect(resolver(ids: [picked: "com.x"], existing: [picked]).resolve(bundleID: "com.x", name: "", path: picked.path) == picked)
        #expect(resolver(ids: [picked: "com.other"], existing: [picked]).resolve(bundleID: "com.x", name: "", path: picked.path) == nil)
    }

    @Test("Bundle ID が無ければ、選んだ場所 → アプリ名の順で探す")
    func noBundleID() {
        let byName = URL(fileURLWithPath: "/Applications/Aqua Voice.app")
        #expect(resolver(ids: [:], existing: [picked, byName]).resolve(bundleID: "", name: "Aqua Voice", path: picked.path) == picked)
        #expect(resolver(ids: [:], existing: [byName]).resolve(bundleID: "", name: "Aqua Voice", path: "/gone/Old.app") == byName)
        #expect(resolver(ids: [:], existing: []).resolve(bundleID: "", name: "../evil", path: "") == nil)
    }

    @Test("選んだ場所は保存され、v0.1 の設定（場所なし）も読める。場所が空なら保存形式は v0.1 と同じ")
    func pathCodable() throws {
        let a = ShortcutAction.activateApp(bundleID: "com.x", name: "X", path: "/Volumes/Tools/X.app")
        #expect(try JSONDecoder().decode(ShortcutAction.self, from: JSONEncoder().encode(a)) == a)
        let v01 = Data(#"{"activateApp":{"bundleID":"com.x","name":"X"}}"#.utf8)
        #expect(try JSONDecoder().decode(ShortcutAction.self, from: v01) == .activateApp(bundleID: "com.x", name: "X"))
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        #expect(String(data: try enc.encode(ShortcutAction.activateApp(bundleID: "com.x", name: "X")), encoding: .utf8)
                == #"{"activateApp":{"bundleID":"com.x","name":"X"}}"#)
        #expect(String(data: try enc.encode(ShortcutAction.showPanel), encoding: .utf8) == #"{"showPanel":{}}"#)
    }

    @Test("知らない操作・複数の操作を持つ値は読めないものとして扱う")
    func unknownAction() {
        #expect((try? JSONDecoder().decode(ShortcutAction.self, from: Data(#"{"teleport":{}}"#.utf8))) == nil)
        #expect((try? JSONDecoder().decode(ShortcutAction.self, from: Data(#"{"showPanel":{},"toggleDictation":{}}"#.utf8))) == nil)
    }
}

@Suite("v0.2 中7: Web URL 以外のスキームは、ユーザーが許可したものだけ開く")
struct V02URLApprovalTests {
    @Test("https は許可なしで開ける。obsidian: や mailto: は許可が要る")
    func approval() {
        #expect((try? URLActionPolicy.check("https://example.com", approvals: []).get()) != nil)
        #expect(URLActionPolicy.check("obsidian://open?vault=x", approvals: []) == .failure(.notApproved("obsidian")))
        #expect(URLActionPolicy.check("mailto:a@example.com", approvals: []) == .failure(.notApproved("mailto")))
        #expect((try? URLActionPolicy.check("obsidian://open?vault=x", approvals: [URLSchemeApproval(scheme: "obsidian", handler: "md.obsidian", path: "/Applications/Obsidian.app")]).get()) != nil)
        // 許可しても危険なスキームは開かない
        #expect(URLActionPolicy.check("file:///tmp/x", approvals: [URLSchemeApproval(scheme: "file", handler: "com.apple.finder", path: "/System/Library/CoreServices/Finder.app")]) == .failure(.blockedScheme("file")))
    }

    @Test("未許可のスキームの割り当ては登録しない。許可すると登録できる")
    func runnable() {
        let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .openURL("slack://open"))
        var s = AppSettings(bindings: [b])
        #expect(!ShortcutValidator.isRunnable(b, in: s))
        s.urlSchemeApprovals = [URLSchemeApproval(scheme: "slack", handler: "com.tinyspeck.slackmacgap", path: "/Applications/Slack.app")]
        #expect(ShortcutValidator.isRunnable(b, in: s))
        // 許可の一覧は保存・読み込みで保たれ、v0.1 の設定（項目なし）は空
        let back = try! JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        #expect(back.urlSchemeApprovals == s.urlSchemeApprovals)
        #expect(try! JSONDecoder().decode(AppSettings.self, from: Data("{}".utf8)).urlSchemeApprovals.isEmpty)
    }
}

@Suite("v0.2 軽微1: 実行できない送出ルールは、ほかのルールを無効にしない")
struct V02EligibleSenderTests {
    private let shot = KeyCombo(keyCode: 0x15, modifiers: KeyCombo.cmd | KeyCombo.shift)

    @Test("トリガーが ⌘V（予約）の送出ルールは、送出先と同じトリガーの正常なルールを無効にしない")
    func reservedSenderDoesNotBlock() {
        let bad = ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.v, modifiers: KeyCombo.cmd), action: .sendKeys(shot))
        let victim = ShortcutBinding(combo: shot, action: .showPanel)
        let s = AppSettings(bindings: [bad, victim])
        #expect(!ShortcutValidator.isRunnable(bad, in: s))
        #expect(ShortcutValidator.isRunnable(victim, in: s))
    }

    @Test("重複で負けた送出ルール・⌘V を送るルール・前面化だけの音声入力も、衝突の計算に入れない")
    func otherIneligibleSenders() {
        let trigger = KeyCombo(keyCode: KeyCode.keypad4, modifiers: KeyCombo.shift)
        let winner = ShortcutBinding(combo: trigger, action: .showPanel)
        let loser = ShortcutBinding(combo: trigger, action: .sendKeys(shot))
        let victim = ShortcutBinding(combo: shot, action: .screenshotToClipboard)
        #expect(ShortcutValidator.isRunnable(victim, in: AppSettings(bindings: [winner, loser, victim])))

        let cmdV = KeyCombo(keyCode: KeyCode.v, modifiers: KeyCombo.cmd)
        let sendsReserved = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .sendKeys(cmdV))
        #expect(!ShortcutValidator.isEligibleSender(sendsReserved, in: [sendsReserved]))

        let activate = ShortcutBinding(combo: KeyCombo(keyCode: 0x6B), action: .voiceInput(VoiceInputConfig(method: .activateApp, key: shot)))
        let victim2 = ShortcutBinding(combo: shot, action: .showPanel)
        #expect(ShortcutValidator.isRunnable(victim2, in: AppSettings(bindings: [activate, victim2])))
    }
}
