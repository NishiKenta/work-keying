import Darwin
import Foundation
import Testing
@testable import WorkKeyingCore

// Codex v0.2 第3回レビュー（docs/codex-review-v02-round3.md）への対応の回帰テスト。

private let fm = FileManager.default

private func image(_ name: String, at t: TimeInterval = 1000) -> ClipboardItem {
    ClipboardItem(kind: .image, imageFileName: name, contentHash: "i:\(name)", createdAt: Date(timeIntervalSince1970: t))
}

private func exists(_ root: URL, _ name: String) -> Bool {
    fm.fileExists(atPath: root.appendingPathComponent("images/\(name)").path)
}

private func lock(_ url: URL, _ on: Bool) { _ = chflags(url.path, on ? UInt32(UF_IMMUTABLE) : 0) }

/// 保存先に、画像 name を参照する履歴の複製（正しい JSON）を置く。reference は JSON の中での名前の書き方。
private func writeBackup(_ root: URL, file: String = "history.json.backup-before-limit-x", reference: String) throws {
    let json = """
    { "items" : [ { "contentHash" : "i:x", "createdAt" : "2026-01-01T00:00:00Z", "id" : "\(UUID().uuidString)",
      "imageFileName" : "\(reference)", "kind" : "image", "pinned" : false } ], "limit" : 300 }
    """
    try Data(json.utf8).write(to: root.appendingPathComponent(file))
}

/// 画像を1枚書いた保存先。
private func storeWithImage(_ prefix: String) throws -> (URL, DataStore, String) {
    let root = tempDir(prefix)
    let store = DataStore(paths: DataPaths(root: root))
    let png = "\(UUID().uuidString).png" // アプリが作る名前（大文字の UUID）
    try store.writeImage(Data([1, 2, 3]), fileName: png)
    return (root, store, png)
}

private final class R3ResultLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [HistoryPersister.Result] = []
    func add(_ r: HistoryPersister.Result) { lock.lock(); items.append(r); lock.unlock() }
    var values: [HistoryPersister.Result] { lock.lock(); defer { lock.unlock() }; return items }
}

// MARK: - 重大1

@Suite("v0.2 R3 重大1: 履歴の参照を確かめられないときは、どの経路でも画像を消さない")
struct R3UnverifiableReferencesTests {
    @Test("保存先を列挙できない（権限 0300）と、履歴は保存できても画像は1枚も消さない。列挙できるようになれば、参照の無い画像だけ消す")
    func listingFailureStopsDeletes() throws {
        let (root, store, png) = try storeWithImage("wk-r3-list")
        defer { chmod(root.path, 0o700); try? fm.removeItem(at: root) }
        let orphan = "\(UUID().uuidString).png" // どの履歴も参照しない画像
        try store.writeImage(Data([9]), fileName: orphan)
        try writeBackup(root, reference: png)

        // 保存先を開いた後に列挙できなくする（既知の名前での読み書きはできる）
        #expect(chmod(root.path, 0o300) == 0)
        let p = HistoryPersister(store: store, delay: 0)
        p.schedule(ClipboardHistory(), deleting: [png, orphan])
        let r = p.flushResult()
        #expect(r.saved)                       // 履歴は保存できる
        #expect(r.imageDeletesBlocked)         // 参照を確かめられないので止めている
        #expect(r.pendingImageDeletes == 2)
        #expect(exists(root, png) && exists(root, orphan))
        #expect(store.imageKeysInHistoryFiles() == nil)

        #expect(chmod(root.path, 0o700) == 0)
        p.schedule(ClipboardHistory())
        let r2 = p.flushResult()
        #expect(r2.saved && !r2.imageDeletesBlocked && r2.pendingImageDeletes == 0)
        #expect(exists(root, png))             // 複製が参照している
        #expect(!exists(root, orphan))         // 参照が無いものだけ消える
    }

    @Test("fileNames は「空」と「一覧を取れない」を区別する")
    func fileNamesDistinguishesFailure() throws {
        let root = tempDir("wk-r3-names")
        defer { chmod(root.path, 0o700); try? fm.removeItem(at: root) }
        let dir = try #require(OwnedDirectory.open(path: root.path))
        #expect(dir.fileNames() == [])
        try Data().write(to: root.appendingPathComponent("a"))
        #expect(dir.fileNames() == ["a"])
        #expect(chmod(root.path, 0o300) == 0)
        #expect(dir.fileNames() == nil)
    }

    @Test("複製の JSON が名前を \\u002e などの \\uXXXX 表記で書いていても、参照として扱う（消さない）",
          arguments: ["dot", "all", "upper-hex", "mixed"])
    func jsonEscapedReference(_ style: String) throws {
        let (root, store, png) = try storeWithImage("wk-r3-escape")
        defer { try? fm.removeItem(at: root) }
        let ref: String
        switch style {
        case "dot": ref = png.replacingOccurrences(of: ".", with: "\\u002e")
        case "all": ref = png.unicodeScalars.map { String(format: "\\u%04x", $0.value) }.joined()
        case "upper-hex": ref = png.unicodeScalars.map { String(format: "\\u%04X", $0.value) }.joined()
        default: ref = png.replacingOccurrences(of: "-", with: "\\u002d").replacingOccurrences(of: "p", with: "\\u0070")
        }
        try writeBackup(root, reference: ref)
        // 前提: JSON として読むと元の名前に戻る（アプリがこの複製を読めば、この画像を開く）
        let decoded = try JSONDecoder().decode([String: [[String: String]]].self,
                                               from: Data("{\"items\":[{\"imageFileName\":\"\(ref)\"}]}".utf8))
        #expect(decoded["items"]?.first?["imageFileName"] == png)

        let p = HistoryPersister(store: store, delay: 0)
        p.schedule(ClipboardHistory(), deleting: [png])
        #expect(p.flush())
        #expect(exists(root, png))
        #expect(p.pendingDeleteCount == 0) // 複製のものとして残す
    }

    @Test("台帳が大文字・複製が小文字の UUID でも、同じ画像として扱う（消さない）")
    func caseInsensitiveReference() throws {
        let root: URL, png: String
        do {
            let (r, store, name) = try storeWithImage("wk-r3-case")
            (root, png) = (r, name)
            #expect(png == png.uppercased().replacingOccurrences(of: ".PNG", with: ".png"))
            try writeBackup(root, reference: png.lowercased())
            #expect(store.savePendingImages(PendingImages(deletes: [png]))) // 台帳は大文字
            let p = HistoryPersister(store: store, delay: 0)
            p.schedule(ClipboardHistory())
            #expect(p.flush())
            #expect(exists(root, png))
            // 逆（台帳が小文字・複製が大文字）も同じ
            try writeBackup(root, reference: png)
            #expect(store.savePendingImages(PendingImages(deletes: [png.lowercased()], unconfirmed: [png.lowercased()])))
        }
        defer { try? fm.removeItem(at: root) }
        let p2 = HistoryPersister(store: DataStore(paths: DataPaths(root: root)), delay: 0)
        p2.schedule(ClipboardHistory())
        #expect(p2.flush())
        #expect(exists(root, png))
    }

    @Test("予約済みの履歴が小文字の名前で参照している画像は、削除予定が大文字でも消さない")
    func caseInsensitiveInMemoryReference() throws {
        let (root, store, png) = try storeWithImage("wk-r3-case-mem")
        defer { try? fm.removeItem(at: root) }
        let p = HistoryPersister(store: store, delay: 0)
        p.schedule(ClipboardHistory(items: [image(png.lowercased())]), deleting: [png])
        #expect(p.flush())
        #expect(exists(root, png))
    }

    @Test("JSON として解釈できない履歴ファイルが1つでもあると、ほかの画像も含めて何も消さない",
          arguments: ["{ \"items\" : [", "", "not json", "{\"a\":1}{\"b\":2}"])
    func invalidJSONStopsAllDeletes(_ content: String) throws {
        let (root, store, png) = try storeWithImage("wk-r3-invalid")
        defer { try? fm.removeItem(at: root) }
        let broken = root.appendingPathComponent("history.json.unreadable-20260101-000000-abcd1234")
        try Data(content.utf8).write(to: broken)
        let p = HistoryPersister(store: store, delay: 0)
        p.schedule(ClipboardHistory(), deleting: [png])
        let r = p.flushResult()
        #expect(r.saved && r.imageDeletesBlocked && r.pendingImageDeletes == 1)
        #expect(exists(root, png))
        // 壊れたファイルを保存先から移すと、削除を再開する
        try fm.removeItem(at: broken)
        p.schedule(ClipboardHistory())
        let r2 = p.flushResult()
        #expect(!r2.imageDeletesBlocked && r2.pendingImageDeletes == 0)
        #expect(!exists(root, png))
    }

    @Test("UTF-16 で書かれた複製は UTF-8 のテキストとして探せないので、確かめられないものとして扱う（消さない）")
    func utf16BackupStopsDeletes() throws {
        let (root, store, png) = try storeWithImage("wk-r3-utf16")
        defer { try? fm.removeItem(at: root) }
        let json = "{\"items\":[{\"imageFileName\":\"\(png)\"}],\"limit\":300}"
        for encoding in [String.Encoding.utf16, .utf16LittleEndian, .utf16BigEndian, .utf32] {
            let data = try #require(json.data(using: encoding))
            #expect(DataStore.imageKeys(inHistoryJSON: data) == nil)
            try data.write(to: root.appendingPathComponent("history.json.backup-utf16"))
            let p = HistoryPersister(store: store, delay: 0)
            p.schedule(ClipboardHistory(), deleting: [png])
            #expect(p.flushResult().imageDeletesBlocked)
            #expect(exists(root, png))
        }
    }

    @Test("キーが重複した JSON・入れ子の深い位置・別のキー名でも、名前を含めば参照として扱う")
    func referenceAnywhereInJSON() throws {
        let id = UUID(), other = UUID()
        let dup = "{\"imageFileName\":\"\(id.uuidString).png\",\"imageFileName\":\"\(other.uuidString).png\"}"
        #expect(DataStore.imageKeys(inHistoryJSON: Data(dup.utf8)) == [id, other])
        let nested = "{\"a\":[[{\"b\":{\"renamedKey\":\"\(id.uuidString.lowercased()).PNG\"}}]]}"
        #expect(DataStore.imageKeys(inHistoryJSON: Data(nested.utf8)) == [id])
        #expect(DataStore.imageKeys(inHistoryJSON: Data("{}".utf8)) == [])
        #expect(DataStore.imageKeys(inHistoryJSON: Data([0xFF, 0xFE, 0x7B, 0x7D])) == nil) // UTF-8 でない
        // UTF-8 の BOM 付きは読める
        #expect(DataStore.imageKeys(inHistoryJSON: Data([0xEF, 0xBB, 0xBF]) + Data("{\"x\":\"\(id.uuidString).png\"}".utf8)) == [id])
    }

    @Test("\\uXXXX 表記の戻し方: ASCII だけ戻す。戻しすぎても照合が増える側にしか働かない")
    func unescaping() {
        #expect(DataStore.unescapingASCII("a\\u002eb") == "a.b")
        #expect(DataStore.unescapingASCII("\\u0041\\u0062\\u002D") == "Ab-")
        #expect(DataStore.unescapingASCII("\\u3042\\uD83D\\uDE00") == "\\u3042\\uD83D\\uDE00") // ASCII 以外はそのまま
        #expect(DataStore.unescapingASCII("no escapes") == "no escapes")
        #expect(DataStore.unescapingASCII("tail\\u00") == "tail\\u00")
    }

    @Test("名前に history を含むファイル（大文字・写し・別の拡張子）はすべて確かめる。設定や台帳は対象外")
    func historyFileNames() throws {
        for name in ["history.json", "history.json.backup-before-limit-1", "history.json.unreadable-1", "History.json",
                     "HISTORY.JSON.BAK", "history copy.json", "old-history.txt", ".history.json.ABC.tmp"] {
            #expect(DataStore.isHistoryFileName(name), "\(name)")
        }
        for name in ["settings.json", "snippets.json", "pending-images.json", "images"] {
            #expect(!DataStore.isHistoryFileName(name), "\(name)")
        }
        // 手で作った写し（名前の付け方が違う）が参照する画像も消さない
        let (root, store, png) = try storeWithImage("wk-r3-copy")
        defer { try? fm.removeItem(at: root) }
        try writeBackup(root, file: "History copy.JSON", reference: png)
        let p = HistoryPersister(store: store, delay: 0)
        p.schedule(ClipboardHistory(), deleting: [png])
        #expect(p.flush())
        #expect(exists(root, png))
    }

    @Test("取り消し（discard）の経路でも、履歴ファイルが参照する画像・確かめられないときの画像は消さない")
    func discardGoesThroughTheSameCheck() throws {
        let (root, store, png) = try storeWithImage("wk-r3-discard")
        defer { chmod(root.path, 0o700); try? fm.removeItem(at: root) }
        try writeBackup(root, reference: png.lowercased())
        let p = HistoryPersister(store: store, delay: 0)
        p.discard(png)                           // 複製が参照している名前を渡しても消さない
        p.flush()                                // 取り消しの片付けは保存キューで行う。終わるのを待つ
        #expect(exists(root, png))

        let fresh = "\(UUID().uuidString).png"
        #expect(p.registerUnconfirmed(fresh))
        try store.writeImage(Data([7]), fileName: fresh)
        #expect(chmod(root.path, 0o300) == 0)    // 列挙できない間は、取り消した画像も消さずに残す
        p.discard(fresh)
        #expect(p.flushResult().imageDeletesBlocked)
        #expect(exists(root, fresh))
        #expect(p.pendingDeleteCount == 1)
        #expect(chmod(root.path, 0o700) == 0)
        p.schedule(ClipboardHistory())           // 列挙できるようになった保存で消える
        #expect(p.flush())
        #expect(!exists(root, fresh) && exists(root, png))
    }

    @Test("履歴の保存に失敗している間に取り消しがあっても、ほかの削除予定の画像は消さない・保留からも外さない")
    func discardDoesNotSweepOtherPending() throws {
        let (root, store, png) = try storeWithImage("wk-r3-discard-other")
        defer { try? fm.removeItem(at: root) }
        #expect(store.saveHistory(ClipboardHistory(items: [image(png)])))
        let p = HistoryPersister(store: store, delay: 0)
        p.holdDeletes([png])                     // 履歴から外したが、まだ保存していない（history.json は png を参照）
        let fresh = "\(UUID().uuidString).png"
        #expect(p.registerUnconfirmed(fresh))
        try store.writeImage(Data([7]), fileName: fresh)
        p.discard(fresh)
        p.flush()
        #expect(!exists(root, fresh))
        #expect(exists(root, png))
        #expect(p.pendingDeleteCount == 1)       // png は保留のまま
        p.schedule(ClipboardHistory())           // png を参照しない履歴を保存できたら消える
        #expect(p.flush())
        #expect(!exists(root, png))
    }

    @Test("照合キー: UUID の値で比べる。アプリが作る名前には必ずキーがある")
    func imageKey() {
        let id = UUID()
        #expect(ImageJanitor.imageKey("\(id.uuidString).png") == id)
        #expect(ImageJanitor.imageKey("\(id.uuidString.lowercased()).png") == id)
        #expect(ImageJanitor.imageKey("\(id.uuidString).PNG") == id)
        #expect(ImageJanitor.imageKey("notes.png") == nil)
        #expect(ImageJanitor.imageKey("\(id.uuidString).jpg") == nil)
        for _ in 0..<20 {
            let name = "\(UUID().uuidString).png"
            #expect(ImageJanitor.isManagedFileName(name) && ImageJanitor.imageKey(name) != nil)
        }
    }

    @Test("アプリが作った名前でない保留（notes.png など）は消さずに保留から外す")
    func foreignNamesAreNeverDeleted() throws {
        let (root, store, _) = try storeWithImage("wk-r3-foreign")
        defer { try? fm.removeItem(at: root) }
        fm.createFile(atPath: root.appendingPathComponent("images/notes.png").path, contents: Data([1]))
        #expect(store.savePendingImages(PendingImages(deletes: ["notes.png", "../history.json"])))
        let p = HistoryPersister(store: store, delay: 0)
        p.schedule(ClipboardHistory())
        #expect(p.flush())
        #expect(exists(root, "notes.png"))
        #expect(fm.fileExists(atPath: root.appendingPathComponent("history.json").path))
        #expect(p.pendingDeleteCount == 0)
    }
}

// MARK: - 中1

@Suite("v0.2 R3 中1: 画像の取り込み時に台帳だけ書けない失敗も通知し、復旧まで取り込み条件に反映する")
struct R3LedgerFailureNotifiedTests {
    @Test("履歴の保存を伴わない registerUnconfirmed の失敗でも onResult が届き、flushResult の ledgerSaved が false になる")
    func registerFailureIsReported() throws {
        let root = tempDir("wk-r3-ledger")
        let ledger = root.appendingPathComponent(DataPaths.pendingImagesName)
        defer { lock(ledger, false); try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        #expect(store.savePendingImages(PendingImages()))
        let p = HistoryPersister(store: store, delay: 0)
        let log = R3ResultLog()
        p.onResult { log.add($0) }

        lock(ledger, true) // 台帳だけ書けない
        #expect(!p.registerUnconfirmed("\(UUID().uuidString).png"))
        #expect(log.values.count == 1)
        #expect(log.values.last?.ledgerSaved == false)
        #expect(log.values.last?.saved == true)          // 履歴の保存の状態は変えない
        #expect(!p.flushResult().ledgerSaved)
        // 失敗が続いても、同じ状態は繰り返し通知しない
        #expect(!p.registerUnconfirmed("\(UUID().uuidString).png"))
        #expect(log.values.count == 1)
        // アプリは台帳の失敗を「保存の失敗」として取り込み条件に入れる（AppModel.canCaptureImages と同じ式）
        #expect(!ImageCapturePolicy.allowed(historyWritable: true, imagesAvailable: true, saveImages: true,
                                            historySaveFailing: !p.flushResult().ledgerSaved))

        lock(ledger, false) // 復旧
        let png = "\(UUID().uuidString).png"
        #expect(p.registerUnconfirmed(png))
        #expect(log.values.count == 2)
        #expect(log.values.last?.ledgerSaved == true)
        #expect(p.flushResult().ledgerSaved)
        #expect(store.loadPendingImages().unconfirmed == [png])
    }

    @Test("書けない台帳は、もう一度保存（履歴の保存）でも結果に出て、書けるようになれば true に戻る")
    func retryReportsLedgerState() throws {
        let root = tempDir("wk-r3-ledger-retry")
        let ledger = root.appendingPathComponent(DataPaths.pendingImagesName)
        defer { lock(ledger, false); try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        #expect(store.savePendingImages(PendingImages()))
        let p = HistoryPersister(store: store, delay: 0)
        lock(ledger, true)
        #expect(!p.registerUnconfirmed("\(UUID().uuidString).png"))
        p.schedule(ClipboardHistory())
        // 台帳が空で、内容が変わらない保存は書き込みを試みて失敗する
        let r = p.flushResult()
        #expect(r.saved && !r.ledgerSaved)
        lock(ledger, false)
        p.schedule(ClipboardHistory())
        #expect(p.flushResult().ledgerSaved)
    }

    @Test("取り消し・保留の記録（discard / holdDeletes）で台帳を書けないときも通知する")
    func otherLedgerWritesAreReported() throws {
        let root = tempDir("wk-r3-ledger-hold")
        let ledger = root.appendingPathComponent(DataPaths.pendingImagesName)
        defer { lock(ledger, false); try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        #expect(store.savePendingImages(PendingImages()))
        let p = HistoryPersister(store: store, delay: 0)
        let log = R3ResultLog()
        p.onResult { log.add($0) }
        lock(ledger, true)
        p.holdDeletes(["\(UUID().uuidString).png"])
        #expect(log.values.last?.ledgerSaved == false)
        #expect(log.values.last?.pendingImageDeletes == 1)
    }
}

// MARK: - 中2

@Suite("v0.2 R3 中2: 同じ仮想キーコードへの送出は、修飾キーが違っても競合として扱う")
struct R3SameKeyCodeTests {
    private let ctrlSpace = KeyCombo(keyCode: KeyCode.space, modifiers: KeyCombo.control)
    private let optSpace = KeyCombo(keyCode: KeyCode.space, modifiers: KeyCombo.option)

    @Test("⌃Space をホールド中は ⌥Space のホールドを受け付けない。一方を離しても、もう一方の Space を離さない")
    func differentModifiersConflict() {
        var l = HoldLedger()
        let a = UUID(), b = UUID()
        #expect(l.press(owner: a, key: ctrlSpace) == .sendDown)
        #expect(l.press(owner: b, key: optSpace) == .conflict(ctrlSpace)) // 押さない
        #expect(!l.isHolding(b))
        #expect(l.heldKeys == [ctrlSpace])
        #expect(l.release(owner: b) == nil)          // b は押していないので、Space の key-up は出ない
        #expect(l.isHolding(a))
        #expect(l.release(owner: a) == ctrlSpace)    // a を離したときだけ key-up
        // 離した後は、別の修飾キーでも押せる
        #expect(l.press(owner: b, key: optSpace) == .sendDown)
    }

    @Test("同じ組み合わせの共有は従来どおり（最後の1つを離すまで key-up を送らない）")
    func sameComboStillShared() {
        var l = HoldLedger()
        let a = UUID(), b = UUID()
        #expect(l.press(owner: a, key: ctrlSpace) == .sendDown)
        #expect(l.press(owner: b, key: ctrlSpace) == .shared)
        #expect(l.release(owner: a) == nil)
        #expect(l.release(owner: b) == ctrlSpace)
    }

    @Test("左 Control をホールド中は「Control 2回」を送らない。修飾キー違いの1回押しも止める")
    func doubleControlIsBlockedWhileHeld() {
        var l = HoldLedger()
        #expect(KeyCombo.doubleControlKey == KeyCombo(keyCode: KeyCode.control))
        #expect(!l.blocksSingleSend(of: .doubleControlKey))
        #expect(l.press(owner: UUID(), key: KeyCombo(keyCode: KeyCode.control)) == .sendDown)
        #expect(l.blocksSingleSend(of: .doubleControlKey))                    // Control 2回（標準音声入力・v0.1 の送り方）
        #expect(l.blocksSingleSend(of: KeyCombo(keyCode: KeyCode.control, modifiers: KeyCombo.shift)))
        #expect(!l.blocksSingleSend(of: KeyCombo(keyCode: KeyCode.rightControl))) // 右 Control は別のキーコード
        _ = l.releaseAll()
        #expect(!l.blocksSingleSend(of: .doubleControlKey))
    }

    @Test("ホールド中の Space には、どの修飾キーの Space の1回押しも送らない")
    func singleSendBlockedAcrossModifiers() {
        var l = HoldLedger()
        _ = l.press(owner: UUID(), key: ctrlSpace)
        #expect(l.blocksSingleSend(of: optSpace))
        #expect(l.blocksSingleSend(of: KeyCombo(keyCode: KeyCode.space)))
        #expect(!l.blocksSingleSend(of: KeyCombo(keyCode: KeyCode.jisEisu)))
    }

    @Test("送れなかった key-up は、同じキーコードを別の修飾キーで押し直したときも取り消す（後から送ってホールドを終わらせない）")
    func pendingUpClearedBySameKeyCode() {
        var l = HoldLedger()
        let a = UUID()
        _ = l.press(owner: a, key: ctrlSpace)
        let up = l.release(owner: a)!
        l.upFailed(up)
        #expect(l.pendingUps == [ctrlSpace])
        #expect(l.press(owner: a, key: optSpace) == .sendDown)
        #expect(l.pendingUps.isEmpty)
        l.upFailed(ctrlSpace) // 押している間は、同じキーコードの key-up を再試行に入れない
        #expect(l.pendingUps.isEmpty)
    }
}

// MARK: - 中3

@Suite("v0.2 R3 中3: 起動先は、ID を読めて一致する候補に限り、起動した結果も照合する")
struct R3LaunchTargetTests {
    private let picked = URL(fileURLWithPath: "/Volumes/Tools/Aqua Voice.app")
    private let other = URL(fileURLWithPath: "/Applications/Aqua Voice.app")

    @Test("Launch Services が返した場所の Bundle ID を読めないときは使わない")
    func unreadableLaunchServicesCandidate() {
        let r = AppResolver(lookupBundleID: { _ in other }, bundleIDAt: { _ in nil }, exists: { _ in true },
                            searchDirectories: [])
        #expect(r.resolve(bundleID: "com.aqua", name: "", path: "") == nil)
        // 名前で探した候補も、ID を読めなければ使わない
        let byName = AppResolver(lookupBundleID: { _ in nil }, bundleIDAt: { _ in nil }, exists: { _ in true },
                                 searchDirectories: [URL(fileURLWithPath: "/Applications")])
        #expect(byName.resolve(bundleID: "com.aqua", name: "Aqua Voice", path: picked.path) == nil)
    }

    @Test("起動したアプリの場所が指定と違えば、成功として扱わない（同じ Bundle ID の別コピーへの置き換えを検出する）")
    func launchResultMustMatch() {
        #expect(AppResolver.launchMatches(requested: picked, bundleID: "com.aqua", launchedURL: picked, launchedBundleID: "com.aqua"))
        #expect(!AppResolver.launchMatches(requested: picked, bundleID: "com.aqua", launchedURL: other, launchedBundleID: "com.aqua"))
        #expect(!AppResolver.launchMatches(requested: picked, bundleID: "com.aqua", launchedURL: picked, launchedBundleID: "com.fake"))
        #expect(!AppResolver.launchMatches(requested: picked, bundleID: "com.aqua", launchedURL: picked, launchedBundleID: nil))
        #expect(!AppResolver.launchMatches(requested: picked, bundleID: "com.aqua", launchedURL: nil, launchedBundleID: "com.aqua"))
        // Bundle ID を指定していないときは場所だけで照合する
        #expect(AppResolver.launchMatches(requested: picked, bundleID: "", launchedURL: picked, launchedBundleID: nil))
        #expect(!AppResolver.launchMatches(requested: picked, bundleID: " ", launchedURL: other, launchedBundleID: nil))
    }

    @Test("場所の比較は、末尾の / や . .. の違いを除いて行う")
    func samePlace() {
        #expect(AppResolver.samePlace(picked, URL(fileURLWithPath: "/Volumes/Tools/Aqua Voice.app/", isDirectory: true)))
        #expect(AppResolver.samePlace(picked, URL(fileURLWithPath: "/Volumes/Tools/x/../Aqua Voice.app")))
        #expect(!AppResolver.samePlace(picked, other))
        // リンク経由の場所と実体の場所は同じ場所として扱う（実在するもので確かめる）
        let dir = tempDir("wk-r3-place")
        defer { try? fm.removeItem(at: dir) }
        let real = dir.appendingPathComponent("Real.app"), link = dir.appendingPathComponent("Link.app")
        try? fm.createDirectory(at: real, withIntermediateDirectories: true)
        try? fm.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(AppResolver.samePlace(real, link))
        let copy = dir.appendingPathComponent("Copy.app")
        try? fm.createDirectory(at: copy, withIntermediateDirectories: true)
        #expect(!AppResolver.samePlace(real, copy))
    }
}

// MARK: - 中4

@Suite("v0.2 R3 中4: URL の許可は、確認したアプリの Bundle ID とインストール先の両方に結び付ける")
struct R3URLApprovalPlaceTests {
    private let url = "obsidian://open?vault=x"
    private let confirmed = URLHandlerRef(handler: "md.obsidian", path: "/Applications/Obsidian.app")

    @Test("同じ Bundle ID でも、インストール先が違うアプリには許可を引き継がない")
    func sameIDDifferentPlace() {
        let approvals = [URLSchemeApproval(scheme: "obsidian", app: confirmed)]
        #expect((try? URLActionPolicy.check(url, approvals: approvals, currentHandler: confirmed).get()) != nil)
        let copy = URLHandlerRef(handler: "md.obsidian", path: "/Volumes/Downloads/Obsidian.app")
        #expect(URLActionPolicy.check(url, approvals: approvals, currentHandler: copy) == .failure(.handlerChanged("obsidian")))
        let otherID = URLHandlerRef(handler: "com.evil.app", path: "/Applications/Obsidian.app")
        #expect(URLActionPolicy.check(url, approvals: approvals, currentHandler: otherID) == .failure(.handlerChanged("obsidian")))
    }

    @Test("インストール先を記録していない古い許可は使わない（確認して許可し直すまで開かない・登録もしない）")
    func legacyApprovalWithoutPlace() throws {
        let legacy = try JSONDecoder().decode([URLSchemeApproval].self, from: Data(#"[{"scheme":"obsidian","handler":"md.obsidian"}]"#.utf8))
        #expect(legacy.first?.path == "" && legacy.first?.isUsable == false)
        #expect(URLActionPolicy.check(url, approvals: legacy) == .failure(.notApproved("obsidian")))
        #expect(URLActionPolicy.check(url, approvals: legacy, currentHandler: confirmed) == .failure(.notApproved("obsidian")))
        let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .openURL(url))
        var s = AppSettings(bindings: [b])
        s.urlSchemeApprovals = legacy
        #expect(!ShortcutValidator.isRunnable(b, in: s))
        s.urlSchemeApprovals = [URLSchemeApproval(scheme: "obsidian", app: confirmed)]
        #expect(ShortcutValidator.isRunnable(b, in: s))
        // 新しい形式は保存・読み込みで保たれ、古い形式を含む設定ファイルも読める（設定全体は読めないものにならない）
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        #expect(back.urlSchemeApprovals == s.urlSchemeApprovals)
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"version":2,"urlSchemeApprovals":[{"scheme":"slack","handler":"com.tinyspeck.slackmacgap"}]}"#.utf8))
        #expect(old.urlSchemeApprovals.count == 1 && old.urlSchemeApprovals[0].isUsable == false)
    }
}

// MARK: - OSS 公開前の仕様

@Suite("OSS 公開版の仕様: 汎用の識別子・特定アプリを含まない初期設定")
struct OSSDefaultsTests {
    @Test("自分の書き込みを示す型は、公開用の Bundle ID を使う")
    func ownMarker() {
        #expect(ClipboardFilter.ownMarkerType == "io.github.nishikenta.workkeying.internal")
    }

    @Test("初期設定はアプリを起動しない。テンプレートが起動するアプリは macOS 標準のターミナルと Chrome だけ")
    func presetApps() {
        #expect(ShortcutBinding.defaultPreset().count == 1)
        #expect(!ShortcutBinding.defaultPreset().contains { $0.action.kind == .activateApp })
        var apps = Set<String>()
        for b in ShortcutTemplate.all.flatMap({ $0.make() }) {
            if case .activateApp(let id, _, let path) = b.action {
                apps.insert(id)
                #expect(path.isEmpty) // 特定の環境の場所を含めない
            }
        }
        #expect(apps == ["com.apple.Terminal", "com.google.Chrome"])
    }
}
