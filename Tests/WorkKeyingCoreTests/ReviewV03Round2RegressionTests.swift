import Darwin
import Foundation
import Testing
@testable import WorkKeyingCore

// v0.3.0 第2回独立レビュー（docs/codex-review-v03-round2.md）の回帰テスト。中4・軽微1。

private let fm = FileManager.default

// MARK: - 中1

@Suite("v0.3 第2回 中1: 取り込みが途中で止まっても、次の起動で取り込み前の設定に戻し、新旧を混在させない")
struct V03R2ImportRecoveryTests {
    private let oldSnippet = Snippet(title: "旧", body: "a")
    private let oldSettings: AppSettings

    init() {
        var s = AppSettings()
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad1, modifiers: KeyCombo.shift),
                                          action: .expandSnippet(id: oldSnippet.id)))
        oldSettings = s
    }

    private func plan() -> SettingsTransfer.ImportPlan {
        let n = Snippet(title: "新", body: "b")
        let e = SettingsExport(appVersion: "0.3.0", exportedAt: Date(), bindings: [
            ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad2, modifiers: KeyCombo.shift), action: .expandSnippet(id: n.id)),
        ], snippets: [n])
        return SettingsTransfer.plan(e, current: AppSettings(), currentSnippets: [], mode: .replace)
    }

    @Test("スニペットだけを確定した直後に終了 → 次の起動で両方を取り込み前に戻す（旧ルールの参照先が残る）")
    func recoversAfterCrashBetweenFiles() throws {
        let root = tempDir("wk-v03r2-crash")
        defer { try? fm.removeItem(at: root) }
        do {
            let st = DataStore(paths: DataPaths(root: root))
            #expect(st.saveSettings(oldSettings) && st.saveSnippets([oldSnippet]))
            // 新しいスニペットを書いた直後にプロセスが終了した状態を作る:
            // 設定は書けず、スニペットの巻き戻しも書けない（記録は残る）
            // （記録が残っている間、保存の窓口 saveSnippets は書かないので、確定用の書き込み save を直接使う）
            _ = st.commitImport(plan(), settings: oldSettings, snippets: [oldSnippet], saveSettings: { _ in false },
                                saveSnippets: { new in new.first?.title == "新" ? st.save(new, DataPaths.snippetsName) : false })
            #expect(st.read(DataStore.importJournalName) != .missing) // 戻せなかったので記録が残る
            #expect(st.loadSnippets().value?.first?.title == "新") // 新旧が混在している状態
        }
        // 次の起動
        let st = DataStore(paths: DataPaths(root: root))
        #expect(st.recoverInterruptedImport() == .restored)
        #expect(st.loadSnippets().value == [oldSnippet])
        #expect(st.loadSettings().value?.bindings == oldSettings.bindings)
        #expect(st.read(DataStore.importJournalName) == .missing)
        #expect(st.recoverInterruptedImport() == .none) // 2回目は何もしない
    }

    @Test("巻き戻しにも失敗したら、専用のエラー（rollbackFailed）を返し、複製の名前を示す")
    func rollbackFailedIsReported() {
        let root = tempDir("wk-v03r2-rb")
        defer { try? fm.removeItem(at: root) }
        let st = DataStore(paths: DataPaths(root: root))
        let r = st.commitImport(plan(), settings: oldSettings, snippets: [oldSnippet], saveSettings: { _ in false },
                                saveSnippets: { $0.first?.title == "新" })
        guard case .failure(.rollbackFailed(let backups)) = r else { Issue.record("rollbackFailed のはず"); return }
        #expect(backups.count == 2 && backups.allSatisfy { $0.contains(".backup-before-import-") })
        #expect(SettingsTransfer.ImportError.rollbackFailed(backups).message.contains("次の起動"))
    }

    @Test("確定済みの印が付いた記録・記録が無いときは戻さない。書き換えられた記録の複製名は使わない")
    func ignoresCommittedAndInvalidJournal() throws {
        let root = tempDir("wk-v03r2-j")
        defer { try? fm.removeItem(at: root) }
        let st = DataStore(paths: DataPaths(root: root))
        #expect(st.recoverInterruptedImport() == .none)
        #expect(st.saveSnippets([oldSnippet]))
        #expect(st.writeJournal(ImportJournal(settingsBackup: "settings.json.backup-before-import-x",
                                              snippetsBackup: "snippets.json.backup-before-import-x", committed: true)))
        #expect(st.recoverInterruptedImport() == .none)
        #expect(st.loadSnippets().value == [oldSnippet])
        #expect(st.writeJournal(ImportJournal(settingsBackup: "history.json", snippetsBackup: "snippets.json.backup-before-import-x")))
        #expect(st.recoverInterruptedImport() == .failed) // 取り込み前の複製の名前でなければ使わない
        #expect(st.loadSnippets().value == [oldSnippet])
    }

    @Test("ファイルがまだ無い状態での取り込みも、両方の複製を作ってから確定する")
    func createsBackupsWhenFilesMissing() {
        let root = tempDir("wk-v03r2-new")
        defer { try? fm.removeItem(at: root) }
        let st = DataStore(paths: DataPaths(root: root))
        guard case .success(let r) = st.commitImport(plan(), settings: AppSettings(), snippets: Snippet.defaults) else {
            Issue.record("確定できるはず"); return
        }
        #expect(r.backups.count == 2)
        #expect(r.backups.allSatisfy { if case .data = st.read($0) { return true } else { return false } })
    }
}

// MARK: - 中2

@Suite("v0.3 第2回 中2: プレビューと {{clipboard}} を使わないスニペットは、クリップボードの本文を読まない")
struct V03R2ClipboardReadTests {
    @Test("プレビューの状態は機密かどうかだけを見る（本文を読まない）")
    func previewReadsNoText() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text(String(repeating: "L", count: 500_000)))
        #expect(ClipboardPreview.metadataState(pb, hints: noHints, excluded: []) == .empty)
        #expect(pb.textReads == 0)
        let s = Snippet(title: "t", body: "[{{clipboard}}]")
        #expect(ClipboardPreview.snippet(s, state: .empty) == "[（クリップボード）]")
        let secret = FakePasteboard()
        secret.externalCopy(FakePasteboard.text("p@ss", extra: concealed))
        #expect(ClipboardPreview.metadataState(secret, hints: noHints, excluded: []) == .protected)
        #expect(secret.textReads == 0)
    }

    @Test("{{clipboard}} を使わないスニペットは本文を読まずにコピーする。機密なら従来どおり中止")
    func plainSnippetReadsNoText() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("big log"))
        let copier = ClipboardCopier(pasteboard: pb)
        guard case .ready(let p) = copier.prepare(.snippet(Snippet(title: "t", body: "定型 {{date}}")), hints: noHints, excluded: []) else {
            Issue.record("コピーできるはず"); return
        }
        #expect(pb.textReads == 0)
        #expect(p.representations[PasteboardType.utf8Text].map { String(decoding: $0, as: UTF8.self).hasPrefix("定型 ") } == true)
        let secret = FakePasteboard()
        secret.externalCopy(FakePasteboard.text("p@ss", extra: concealed))
        guard case .blocked = ClipboardCopier(pasteboard: secret).prepare(.snippet(Snippet(title: "t", body: "定型")), hints: noHints, excluded: []) else {
            Issue.record("機密なら中止するはず"); return
        }
    }

    @Test("{{clipboard}} を使うときは本文を読む。上限より大きい本文は展開せずに中止する")
    func clipboardInputBounded() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text(String(repeating: "x", count: SnippetExpander.maxOutputBytes + 1)))
        guard case .blocked(let reason) = ClipboardCopier(pasteboard: pb).prepare(.snippet(Snippet(title: "t", body: "{{clipboard}}")),
                                                                                  hints: noHints, excluded: []) else {
            Issue.record("中止するはず"); return
        }
        #expect(reason.contains("大きすぎる"))
        #expect(pb.textReads == 1)
    }
}

// MARK: - 中3

@Suite("v0.3 第2回 中3: パネルのキーは物理キーで判定し、AppKit と Carbon の経路で同じ結果にする")
struct V03R2PhysicalKeyTests {
    @Test("すべてのキーと修飾キーの組み合わせで、2つの経路の判定が一致する")
    func bothPathsAgree() {
        let mods: [(UInt32, PanelKeyCommand.Modifiers)] = [
            (0, []), (KeyCombo.cmd, .command), (KeyCombo.shift, .shift), (KeyCombo.option, .option),
            (KeyCombo.control, .control), (KeyCombo.cmd | KeyCombo.shift, [.command, .shift]),
        ]
        for code in UInt32(0)..<0x80 {
            for (carbon, panel) in mods {
                let viaCarbon = PanelKeyCommand.from(combo: KeyCombo(keyCode: code, modifiers: carbon))
                let viaAppKit = PanelKeyCommand.from(keyCode: UInt16(code), modifiers: panel)
                #expect(viaCarbon == viaAppKit, "keyCode \(code) modifiers \(carbon)")
            }
        }
    }

    @Test("入力ソースの文字に関係なく、数字の列とテンキーの数字で ⌘1〜9 になる")
    func digitsByPhysicalKey() {
        #expect(PanelKeyCommand.from(keyCode: 0x12, modifiers: .command) == .quickCopy(1))
        #expect(PanelKeyCommand.from(keyCode: UInt16(KeyCode.keypad9), modifiers: .command) == .quickCopy(9))
        #expect(PanelKeyCommand.from(keyCode: 0x1D, modifiers: .command) == nil) // ⌘0
        #expect(PanelKeyCommand.from(keyCode: 0x00, modifiers: .command) == nil) // ⌘A（入力ソースで「1」になっても）
    }
}

// MARK: - 中4

@Suite("v0.3 第2回 中4: 書き出したファイルに、保存先から継承した共有の ACL を残さない")
struct V03R2ExportACLTests {
    private func aclEntries(_ path: String) -> Int? {
        let fd = open(path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        return SettingsTransfer.aclEntryCount(fd: fd)
    }

    // 第3回レビュー 中4 で、「作った後に ACL を外す」から「作った時点で ACL が付く保存先には書かない」に変えた
    // （外す前に開かれたファイル記述子は取り消せないため）。詳しい検証は ReviewV03Round3RegressionTests。
    @Test("everyone に読み取りを継承させるフォルダには書き出さない（ACL 付きの平文ファイルを残さない）")
    func noInheritedACL() throws {
        let d = tempDir("wk-v03r2-acl")
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: d) }
        let chmod = Process()
        chmod.executableURL = URL(fileURLWithPath: "/bin/chmod")
        chmod.arguments = ["+a", "everyone allow read,file_inherit", d.path]
        try chmod.run()
        chmod.waitUntilExit()
        #expect(chmod.terminationStatus == 0)
        // 前提: 普通に書いたファイルには、継承した ACL が付く
        let plain = d.appendingPathComponent("plain.json")
        try Data("{}".utf8).write(to: plain)
        #expect((aclEntries(plain.path) ?? 0) > 0)
        let out = d.appendingPathComponent("export.json")
        #expect(throws: SettingsTransfer.ExportPermissionError.self) {
            try SettingsTransfer.writeExport(Data("{\"snippets\":[]}".utf8), to: out)
        }
        #expect(!fm.fileExists(atPath: out.path))
        // 一時ファイルは残らない
        #expect(try fm.contentsOfDirectory(atPath: d.path).filter { $0.hasSuffix(".tmp") }.isEmpty)
    }
}

// MARK: - 軽微1

@Suite("v0.3 第2回 軽微1: 先に選んだファイルの読み込み結果は、後から選んだファイルの確認画面を置き換えない")
struct V03R2LatestImportTests {
    @Test("後から始めた読み込みだけが有効（確認画面は OperationToken で最新の選択だけを受け付ける）")
    func onlyLatestSelectionIsAccepted() {
        var token = OperationToken()
        let first = token.begin()
        let second = token.begin()
        #expect(!token.isCurrent(first)) // 先の遅い読み込みの結果は捨てる
        #expect(token.isCurrent(second))
    }
}
