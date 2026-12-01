import Darwin
import Foundation
import Testing
@testable import WorkKeyingCore

// v0.3.0 第3回独立レビュー（docs/codex-review-v03-round3.md）の回帰テスト。中4件。

private let fm = FileManager.default

/// ファイルを「変更不可」にする・戻す（削除も、同じ名前への置き換えも失敗する）。保存の失敗を実際のファイルで起こすために使う。
private func setImmutable(_ url: URL, _ on: Bool) {
    #expect(chflags(url.path, on ? UInt32(UF_IMMUTABLE) : 0) == 0)
}

private struct ImportFixture {
    let oldSnippet = Snippet(title: "旧", body: "a")
    let oldSettings: AppSettings

    init() {
        var s = AppSettings()
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad1, modifiers: KeyCombo.shift),
                                          action: .expandSnippet(id: oldSnippet.id)))
        oldSettings = s
    }

    func plan() -> SettingsTransfer.ImportPlan {
        let n = Snippet(title: "新", body: "b")
        let e = SettingsExport(appVersion: "0.3.0", exportedAt: Date(), bindings: [
            ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad2, modifiers: KeyCombo.shift), action: .expandSnippet(id: n.id)),
        ], snippets: [n])
        return SettingsTransfer.plan(e, current: AppSettings(), currentSnippets: [], mode: .replace)
    }

    /// 取り込み前の設定を保存した保存先を作る。
    func seed(_ root: URL) {
        let st = DataStore(paths: DataPaths(root: root))
        #expect(st.saveSettings(oldSettings) && st.saveSnippets([oldSnippet]))
    }

    /// 設定は取り込み前・スニペットは取り込み後・取り込み中の記録あり（2ファイルの書き込みの間で終了した状態）を作る。
    func seedInterrupted(_ root: URL) {
        seed(root)
        let st = DataStore(paths: DataPaths(root: root))
        let r = st.commitImport(plan(), settings: oldSettings, snippets: [oldSnippet], saveSettings: { _ in false },
                                saveSnippets: { new in new.first?.title == "新" ? st.save(new, DataPaths.snippetsName) : false })
        guard case .failure(.rollbackFailed) = r else { Issue.record("rollbackFailed のはず"); return }
    }
}

// MARK: - 中1

@Suite("v0.3 第3回 中1: 取り込み中の記録を片付けられなければ、取り込み成功を返さない")
struct V03R3CommitConfirmTests {
    private let fx = ImportFixture()

    @Test("2つのファイルを書いた後、記録の削除も置き換えも失敗 → 失敗を返し、次の起動で取り込み前に戻る（表示と一致する）")
    func unsettledJournalIsNotSuccess() throws {
        let root = tempDir("wk-v03r3-commit")
        let journal = root.appendingPathComponent(DataStore.importJournalName)
        defer { chflags(journal.path, 0); try? fm.removeItem(at: root) }
        fx.seed(root)
        do {
            let st = DataStore(paths: DataPaths(root: root))
            // 記録が書かれた後（設定を保存する時点）で、記録を変更不可にする → 削除も「片付け済み」への置き換えも失敗する
            let r = st.commitImport(fx.plan(), settings: fx.oldSettings, snippets: [fx.oldSnippet], saveSettings: { new in
                setImmutable(journal, true)
                return st.save(new, DataPaths.settingsName)
            })
            guard case .failure(.commitUnconfirmed(let backups)) = r else { Issue.record("成功を返してはいけない: \(r)"); return }
            #expect(backups.count == 2)
            #expect(SettingsTransfer.ImportError.commitUnconfirmed(backups).message.contains("次の起動で取り込み前"))
            // 2つのファイルは取り込み後の内容だが、記録が残っているので未解決
            #expect(st.loadSnippets().value?.first?.title == "新")
            #expect(st.hasUnresolvedImport)
            // 未解決の間は、設定・スニペットの保存も、新しい取り込みも受け付けない
            #expect(!st.saveSnippets([Snippet(title: "編集", body: "c")]))
            #expect(!st.saveSettings(AppSettings()))
            #expect(st.commitImport(fx.plan(), settings: fx.oldSettings, snippets: [fx.oldSnippet]).map { _ in true } == .failure(.unresolvedImport))
            #expect(st.loadSnippets().value?.first?.title == "新") // 何も書かれていない
        }
        setImmutable(journal, false)
        // 次の起動: 取り込み前に戻る（失敗と表示したとおり）
        let st = DataStore(paths: DataPaths(root: root))
        #expect(st.recoverInterruptedImport() == .restored)
        #expect(st.loadSnippets().value == [fx.oldSnippet])
        #expect(st.loadSettings().value?.bindings == fx.oldSettings.bindings)
        #expect(!st.hasUnresolvedImport)
        #expect(st.read(DataStore.importJournalName) == .missing)
        #expect(st.saveSnippets([fx.oldSnippet])) // 保存を再開できる
    }

    @Test("成功を返したときは、記録が残っておらず、次の起動で取り込み後のまま")
    func successMeansSettled() {
        let root = tempDir("wk-v03r3-ok")
        defer { try? fm.removeItem(at: root) }
        fx.seed(root)
        do {
            let st = DataStore(paths: DataPaths(root: root))
            guard case .success = st.commitImport(fx.plan(), settings: fx.oldSettings, snippets: [fx.oldSnippet]) else {
                Issue.record("確定できるはず"); return
            }
            #expect(!st.hasUnresolvedImport)
            #expect(st.read(DataStore.importJournalName) == .missing)
        }
        let st = DataStore(paths: DataPaths(root: root))
        #expect(st.recoverInterruptedImport() == .none)
        #expect(st.loadSnippets().value?.first?.title == "新")
    }

    @Test("片付け済みの印が付いた記録は未解決ではない（保存も次の取り込みも止めず、復旧もしない）")
    func settledMarkerIsResolved() {
        let root = tempDir("wk-v03r3-marker")
        defer { try? fm.removeItem(at: root) }
        fx.seed(root)
        let st = DataStore(paths: DataPaths(root: root))
        #expect(st.writeJournal(ImportJournal(settingsBackup: "settings.json.backup-before-import-x",
                                              snippetsBackup: "snippets.json.backup-before-import-x", committed: true)))
        #expect(!st.hasUnresolvedImport)
        #expect(st.saveSnippets([fx.oldSnippet]))
        guard case .success = st.commitImport(fx.plan(), settings: fx.oldSettings, snippets: [fx.oldSnippet]) else {
            Issue.record("確定できるはず"); return
        }
        #expect(st.read(DataStore.importJournalName) == .missing)
    }

    @Test("何も変えずにやめたときも、記録を片付けられなければ未解決として残す")
    func abortedImportWithStuckJournal() {
        let root = tempDir("wk-v03r3-abort")
        let journal = root.appendingPathComponent(DataStore.importJournalName)
        defer { chflags(journal.path, 0); try? fm.removeItem(at: root) }
        fx.seed(root)
        let st = DataStore(paths: DataPaths(root: root))
        let r = st.commitImport(fx.plan(), settings: fx.oldSettings, snippets: [fx.oldSnippet], saveSnippets: { _ in
            setImmutable(journal, true)
            return false
        })
        guard case .failure(.commitUnconfirmed) = r else { Issue.record("commitUnconfirmed のはず: \(r)"); return }
        #expect(st.hasUnresolvedImport)
        #expect(!st.saveSnippets([Snippet(title: "編集", body: "c")]))
        #expect(st.loadSnippets().value == [fx.oldSnippet])
    }
}

// MARK: - 中2

@Suite("v0.3 第3回 中2: 復旧できなかった取り込みの記録が残っている間は、設定・スニペットの保存と再取り込みを止める")
struct V03R3UnresolvedImportTests {
    private let fx = ImportFixture()

    @Test("復旧の書き込みが一時的に失敗 → その後の保存は受け付けない → 次の起動の復旧で消える保存内容は無い")
    func noSaveIsAcceptedThenRolledBack() throws {
        let root = tempDir("wk-v03r3-recover")
        let snippetsFile = root.appendingPathComponent(DataPaths.snippetsName)
        defer { chflags(snippetsFile.path, 0); try? fm.removeItem(at: root) }
        fx.seedInterrupted(root)
        let edited = [Snippet(title: "復旧失敗後の編集", body: "e")]
        do {
            // 次の起動。復旧の書き込みを一時的に失敗させる
            setImmutable(snippetsFile, true)
            let st = DataStore(paths: DataPaths(root: root))
            #expect(st.recoverInterruptedImport() == .failed)
            setImmutable(snippetsFile, false) // 失敗の原因は解消した
            #expect(st.hasUnresolvedImport)
            let journalBefore = st.read(DataStore.importJournalName)
            // 通常の保存経路: 受け付けない（書かれない）
            #expect(!st.saveSnippets(edited))
            #expect(!st.saveSettings(AppSettings()))
            #expect(st.loadSnippets().value?.first?.title == "新")
            // 再取り込み: 未解決の記録を新しい記録で上書きしない
            #expect(st.commitImport(fx.plan(), settings: fx.oldSettings, snippets: [fx.oldSnippet]).map { _ in true } == .failure(.unresolvedImport))
            #expect(st.read(DataStore.importJournalName) == journalBefore)
        }
        // その次の起動: 取り込み前に戻る。受け付けた保存は無いので、復旧で消えるものも無い
        let st = DataStore(paths: DataPaths(root: root))
        #expect(st.recoverInterruptedImport() == .restored)
        #expect(st.loadSnippets().value == [fx.oldSnippet])
        #expect(st.loadSettings().value?.bindings == fx.oldSettings.bindings)
        // 復旧した後は保存でき、次の起動でも残る
        #expect(st.saveSnippets(edited))
        #expect(st.recoverInterruptedImport() == .none)
        #expect(st.loadSnippets().value == edited)
    }

    @Test("記録を明示的に退避すれば保存を再開でき、その保存は次の起動で消えない")
    func resumeAfterSettingAsideJournal() throws {
        let root = tempDir("wk-v03r3-aside")
        defer { try? fm.removeItem(at: root) }
        fx.seedInterrupted(root)
        let edited = [Snippet(title: "退避後の編集", body: "e")]
        do {
            let st = DataStore(paths: DataPaths(root: root))
            #expect(st.hasUnresolvedImport)
            #expect(!st.saveSnippets(edited))
            let aside = try #require(st.preserveUnreadable(DataStore.importJournalName))
            #expect(aside.hasPrefix(DataStore.importJournalName + DataStore.unreadableMarker))
            #expect(!st.hasUnresolvedImport)
            #expect(st.saveSnippets(edited))
        }
        let st = DataStore(paths: DataPaths(root: root))
        #expect(st.recoverInterruptedImport() == .none)
        #expect(st.loadSnippets().value == edited)
        // 取り込み前の複製は残っている
        #expect((try fm.contentsOfDirectory(atPath: root.path)).filter { $0.contains(".backup-before-import-") }.count == 2)
    }

    @Test("読めない・壊れた記録も未解決として扱う。復旧が終わっても記録を片付けられなければ未解決のまま")
    func unreadableOrStuckJournalStaysUnresolved() throws {
        let root = tempDir("wk-v03r3-broken")
        let journal = root.appendingPathComponent(DataStore.importJournalName)
        defer { chflags(journal.path, 0); try? fm.removeItem(at: root) }
        fx.seedInterrupted(root)
        do {
            // 2つのファイルは戻せるが、記録を片付けられない
            setImmutable(journal, true)
            let st = DataStore(paths: DataPaths(root: root))
            #expect(st.recoverInterruptedImport() == .failed)
            #expect(st.loadSnippets().value == [fx.oldSnippet]) // ファイルは取り込み前に戻っている
            #expect(st.hasUnresolvedImport)
            #expect(!st.saveSnippets([Snippet(title: "編集", body: "c")]))
            // もう一度復旧しても同じ結果（その間に保存を受け付けていないので、何度やり直しても同じ）
            #expect(st.recoverInterruptedImport() == .failed)
            #expect(st.loadSnippets().value == [fx.oldSnippet])
            setImmutable(journal, false)
            #expect(st.recoverInterruptedImport() == .restored)
            // 壊れた記録
            #expect(st.write(Data("{".utf8), name: DataStore.importJournalName))
            #expect(st.recoverInterruptedImport() == .failed)
            #expect(st.hasUnresolvedImport)
            #expect(!st.saveSettings(AppSettings()))
        }
    }

    @Test("保存先を使えないときは、取り込みの復旧・未解決の扱いをしない")
    func unavailableStoreHasNoImportState() throws {
        let file = tempDir("wk-v03r3-file")
        try Data().write(to: file) // ディレクトリではないので保存先として使えない
        defer { try? fm.removeItem(at: file) }
        let st = DataStore(paths: DataPaths(root: file))
        #expect(!st.isAvailable)
        #expect(st.recoverInterruptedImport() == .none)
        #expect(!st.hasUnresolvedImport)
    }
}

// MARK: - 中3

@Suite("v0.3 第3回 中3: {{clipboard}} の本文の取得を、呼び出し元（メインスレッド）の待ち時間から切り離す")
struct V03R3ClipboardFetchTests {
    private let wrap = Snippet(title: "t", body: "[{{clipboard}}]")

    /// 本文（テキスト）を読むたびに delay 秒かかるクリップボード。
    private func slowPasteboard(_ text: String, delay: TimeInterval) -> FakePasteboard {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text(text))
        pb.onRead = { pb, _ in if pb.readTypes.last == PasteboardType.utf8Text { Thread.sleep(forTimeInterval: delay) } }
        return pb
    }

    private func elapsed(_ body: () -> Void) -> TimeInterval {
        let t = ProcessInfo.processInfo.systemUptime
        body()
        return ProcessInfo.processInfo.systemUptime - t
    }

    @Test("判定（1/3）と展開（3/3）は本文を読まない。本文を読むのは取得（2/3）だけ")
    func onlyFetchReadsBody() throws {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("body"))
        let copier = ClipboardCopier(pasteboard: pb)
        guard case .open(let gen) = copier.clipboardGate(hints: noHints, excluded: []) else { Issue.record("読めるはず"); return }
        #expect(gen == pb.changeCount)
        #expect(pb.textReads == 0)
        let fetched = ClipboardCopier.fetchClipboardText(pb, changeCount: gen, excluded: [])
        #expect(fetched == .text("body", changeCount: gen))
        #expect(pb.textReads == 1)
        guard case .ready(let p) = copier.prepare(.snippet(wrap), hints: noHints, excluded: [], fetched: fetched) else {
            Issue.record("準備できるはず"); return
        }
        #expect(pb.textReads == 1) // 展開では読まない
        #expect(p.representations[PasteboardType.utf8Text] == Data("[body]".utf8))
        #expect(p.sourceChangeCount == gen)
        #expect(copier.write(p) == .copied(changeCount: gen + 1))
    }

    @Test("応答の遅い提供元・上限を超える本文でも、呼び出し元が待つのは判定と展開だけ（取得の時間を含まない）")
    func callerDoesNotWaitForSlowOversizedBody() {
        let delay = 0.4
        let pb = slowPasteboard(String(repeating: "x", count: SnippetExpander.maxOutputBytes + 1), delay: delay)
        let copier = ClipboardCopier(pasteboard: pb)
        var gate = ClipboardBodyGate.blocked(reason: "")
        let gateTime = elapsed { gate = copier.clipboardGate(hints: noHints, excluded: []) }
        guard case .open(let gen) = gate else { Issue.record("読めるはず"); return }
        // 取得（アプリでは読み取り用のキューで行う）。遅延はここだけに掛かる
        var fetched = ClipboardTextFetch.changed
        let fetchTime = elapsed { fetched = ClipboardCopier.fetchClipboardText(pb, changeCount: gen, excluded: []) }
        #expect(fetched == .tooLarge) // 上限を超える本文は呼び出し元に渡さない
        #expect(fetchTime >= delay)
        var prep = CopyPrepareOutcome.blocked(reason: "")
        let prepareTime = elapsed { prep = copier.prepare(.snippet(wrap), hints: noHints, excluded: [], fetched: fetched) }
        guard case .blocked(let reason) = prep else { Issue.record("中止するはず"); return }
        #expect(reason.contains("大きすぎる"))
        #expect(gateTime + prepareTime < delay / 2, "呼び出し元の待ち時間 \(gateTime + prepareTime) 秒")
        #expect(pb.textReads == 1)
        #expect(pb.replaceCount == 0)
    }

    @Test("取得は、判定した世代のときだけ読む。世代が変わっていれば本文を読まない")
    func fetchReadsOnlyJudgedGeneration() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("judged"))
        let copier = ClipboardCopier(pasteboard: pb)
        guard case .open(let gen) = copier.clipboardGate(hints: noHints, excluded: []) else { Issue.record("読めるはず"); return }
        pb.externalCopy(FakePasteboard.text("p@ss", extra: concealed)) // 判定の後に機密のコピー
        #expect(ClipboardCopier.fetchClipboardText(pb, changeCount: gen, excluded: []) == .changed)
        #expect(pb.textReads == 0)
        guard case .blocked = copier.prepare(.snippet(wrap), hints: noHints, excluded: [], fetched: .changed) else {
            Issue.record("中止するはず"); return
        }
        #expect(pb.replaceCount == 0)
    }

    @Test("取得の時点でも、型・出所の印による機密判定を本文より先に行う")
    func fetchJudgesBeforeBody() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("p@ss", extra: concealed))
        #expect(ClipboardCopier.fetchClipboardText(pb, changeCount: pb.changeCount, excluded: []) == .protected)
        let marked = FakePasteboard()
        marked.externalCopy(FakePasteboard.text("p@ss", extra: [ClipboardFilter.sourceType: Data("com.example.vault".utf8)]))
        #expect(ClipboardCopier.fetchClipboardText(marked, changeCount: marked.changeCount, excluded: ["com.example.vault"]) == .protected)
        #expect(pb.textReads == 0 && marked.textReads == 0)
    }

    @Test("取得した後に別のコピーがあれば、取得済みの本文を使わない。書き込み直前の世代の照合も残っている")
    func staleFetchIsNotUsed() throws {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("old"))
        let copier = ClipboardCopier(pasteboard: pb)
        guard case .open(let gen) = copier.clipboardGate(hints: noHints, excluded: []) else { Issue.record("読めるはず"); return }
        let fetched = ClipboardCopier.fetchClipboardText(pb, changeCount: gen, excluded: [])
        // 展開の前に新しいコピー → 取得した世代と違うので使わない
        pb.externalCopy(FakePasteboard.text("new"))
        guard case .blocked = copier.prepare(.snippet(wrap), hints: noHints, excluded: [], fetched: fetched) else {
            Issue.record("中止するはず"); return
        }
        // 展開の後・書き込みの前に新しいコピー → 書かない
        let pb2 = FakePasteboard()
        pb2.externalCopy(FakePasteboard.text("old"))
        let copier2 = ClipboardCopier(pasteboard: pb2)
        let p = try #require({ () -> PreparedCopy? in
            let f = ClipboardCopier.fetchClipboardText(pb2, changeCount: pb2.changeCount, excluded: [])
            if case .ready(let p) = copier2.prepare(.snippet(wrap), hints: noHints, excluded: [], fetched: f) { return p }
            return nil
        }())
        pb2.externalCopy(FakePasteboard.text("new"))
        #expect(copier2.write(p) == .clipboardChanged)
        #expect(pb2.replaceCount == 0)
    }

    @Test("展開の時点（3/3）でも機密の判定をやり直す（取得の後に、共有の判定で機密と分かった世代は使わない）")
    func prepareRejudgesWithLedger() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("secret-ish"))
        let ledger = ProtectionLedger()
        let copier = ClipboardCopier(pasteboard: pb)
        guard case .open(let gen) = copier.clipboardGate(hints: noHints, excluded: [], ledger: ledger) else { Issue.record("読めるはず"); return }
        let fetched = ClipboardCopier.fetchClipboardText(pb, changeCount: gen, excluded: [])
        ledger.markProtected(gen, reason: "app:com.example.vault") // 取得している間に、監視が機密と判定した
        guard case .blocked(let reason) = copier.prepare(.snippet(wrap), hints: noHints, excluded: [], ledger: ledger, fetched: fetched) else {
            Issue.record("中止するはず"); return
        }
        #expect(reason.contains("機密"))
    }

    @Test("本文を読んでいた間のコピーは、機密として記録し、履歴に入れない・スニペットにも使わない")
    func copiesDuringFetchAreProtected() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("judged"))
        let ledger = ProtectionLedger()
        let gen = pb.changeCount
        // 変わっていなければ何もしない
        #expect(!ClipboardJudgement.protectUnobserved(pb, since: gen, ledger: ledger))
        #expect(ledger.count == 0)
        // 読んでいる間（監視を止めていた間）に別のコピー。除外アプリからでも、後の手掛かりでは分からない
        pb.externalCopy(FakePasteboard.text("copied while fetching"))
        #expect(ClipboardJudgement.protectUnobserved(pb, since: gen, ledger: ledger))
        let outcome = ClipboardCapture.capture(from: pb, lastChangeCount: gen, hints: noHints, options: opts, ledger: ledger)
        #expect(outcome == .ignored(changeCount: pb.changeCount, reason: "unobserved"))
        guard case .blocked = ClipboardCopier(pasteboard: pb).prepare(.snippet(wrap), hints: noHints, excluded: [], ledger: ledger) else {
            Issue.record("中止するはず"); return
        }
        #expect(pb.textReads == 0)
    }
}

// MARK: - 中4

@Suite("v0.3 第3回 中4: 書き出しの平文は、作った時点から自分だけが読めるファイルにだけ書く")
struct V03R3ExportBirthTests {
    private func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0)
    }

    private func aclEntries(_ path: String) -> Int? {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        return SettingsTransfer.aclEntryCount(fd: fd)
    }

    private func create(_ url: URL, mode: mode_t = 0o600) -> Int32 {
        open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
    }

    @Test("ACL を継承するフォルダで作ったファイルは、作った時点で条件を満たさない。満たすのは ACL なし・自分だけの権限のときだけ")
    func birthCheck() throws {
        let shared = tempDir("wk-v03r3-shared")
        let plain = tempDir("wk-v03r3-plain")
        try fm.createDirectory(at: shared, withIntermediateDirectories: true)
        try fm.createDirectory(at: plain, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: shared); try? fm.removeItem(at: plain) }
        try run("/bin/chmod", ["+a", "everyone allow read,file_inherit", shared.path])
        let old = umask(0)
        defer { umask(old) }

        let inherited = create(shared.appendingPathComponent("a"))
        defer { close(inherited) }
        #expect((SettingsTransfer.aclEntryCount(fd: inherited) ?? 0) > 0) // 作った時点で、もう共有の ACL が付いている
        #expect(!SettingsTransfer.isPrivateSinceCreation(inherited))

        let priv = create(plain.appendingPathComponent("a"))
        defer { close(priv) }
        #expect(SettingsTransfer.isPrivateSinceCreation(priv))

        let groupReadable = create(plain.appendingPathComponent("b"), mode: 0o640)
        defer { close(groupReadable) }
        #expect(!SettingsTransfer.isPrivateSinceCreation(groupReadable))
    }

    @Test("ACL を継承するフォルダには書き出さない。平文を1バイトも書かず、既存のファイルにも触れない")
    func refusesInheritingFolder() throws {
        let d = tempDir("wk-v03r3-acl")
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: d) }
        let existing = d.appendingPathComponent("export.json")
        try Data("previous".utf8).write(to: existing)
        try run("/bin/chmod", ["+a", "everyone allow read,file_inherit", d.path])
        #expect(throws: SettingsTransfer.ExportPermissionError.self) {
            try SettingsTransfer.writeExport(Data("{\"snippets\":[\"secret\"]}".utf8), to: existing)
        }
        #expect(try Data(contentsOf: existing) == Data("previous".utf8))
        #expect(try fm.contentsOfDirectory(atPath: d.path) == ["export.json"]) // 一時ファイルを残さない
        #expect(SettingsTransfer.ExportPermissionError().errorDescription?.contains("別の場所") == true)
    }

    @Test("ACL を継承しないフォルダでは、新規も上書き（ACL 付きの既存ファイル）も、ACL なし・0600 で書き出す")
    func writesPrivateFile() throws {
        let d = tempDir("wk-v03r3-ok")
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: d) }
        let out = d.appendingPathComponent("export.json")
        try SettingsTransfer.writeExport(Data("{}".utf8), to: out)
        #expect(aclEntries(out.path) == 0)
        #expect(fileMode(out) == 0o600)
        // 既存のファイルに共有の ACL と広い権限が付いていても、置き換えた後は残らない
        try run("/bin/chmod", ["+a", "everyone allow read", out.path])
        #expect(chmod(out.path, 0o644) == 0)
        #expect((aclEntries(out.path) ?? 0) > 0)
        try SettingsTransfer.writeExport(Data("{\"v\":2}".utf8), to: out)
        #expect(aclEntries(out.path) == 0)
        #expect(fileMode(out) == 0o600)
        #expect(try Data(contentsOf: out) == Data("{\"v\":2}".utf8))
        #expect(try fm.contentsOfDirectory(atPath: d.path) == ["export.json"])
    }
}
