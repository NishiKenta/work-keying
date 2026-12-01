import Darwin
import Foundation
import Testing
@testable import WorkKeyingCore

// v0.3.0 独立レビュー（docs/codex-review-v03.md）の回帰テスト。重大1・中6・軽微2。

private let fm = FileManager.default
private let vault = "com.example.vault" // 機密型も出所の印も付けない、除外対象のアプリ
private let excluded: Set<String> = [vault]

// MARK: - 重大1

@Suite("v0.3 重大1: 一時停止中にコピーした除外アプリの内容も、再開後・停止中のプレビューとスニペットで機密のまま扱う")
struct V03PauseProtectionTests {
    /// 停止中に除外アプリ（印なし）からコピーした状態を作る
    private func copiedFromVaultWhilePaused() -> FakePasteboard {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("secret-from-vault"))
        return pb
    }

    @Test("停止中の監視で、コピーした時点の手掛かり（前面の除外アプリ）で機密判定を記録する。本文は読まない")
    func recordsVerdictWhilePaused() {
        let pb = copiedFromVaultWhilePaused()
        let ledger = ProtectionLedger()
        let atCopy = SourceHints(frontmost: vault)
        let settled = ClipboardJudgement.observeWhilePaused(pb, lastChangeCount: 0, hints: atCopy, excluded: excluded, ledger: ledger)
        #expect(settled == pb.changeCount)
        #expect(ledger.reason(for: pb.changeCount) != nil)
        #expect(pb.textReads == 0) // 本文は読まない
        // 同じ世代は2回目以降は何もしない
        #expect(ClipboardJudgement.observeWhilePaused(pb, lastChangeCount: settled, hints: atCopy, excluded: excluded, ledger: ledger) == settled)
    }

    @Test("出所の手掛かりが切れた後（再開後・停止中にパネルを開いたとき）も、プレビューは本文を出さず、スニペットは中止する")
    func staysProtectedAfterHintsExpire() {
        let pb = copiedFromVaultWhilePaused()
        let ledger = ProtectionLedger()
        _ = ClipboardJudgement.observeWhilePaused(pb, lastChangeCount: 0, hints: SourceHints(frontmost: vault), excluded: excluded, ledger: ledger)
        let later = SourceHints(frontmost: "com.apple.Notes") // 除外アプリを離れて時間が経った
        #expect(ClipboardPreview.textState(pb, hints: later, excluded: excluded, ledger: ledger) == .protected)
        let copier = ClipboardCopier(pasteboard: pb)
        guard case .blocked = copier.prepare(.snippet(Snippet(title: "t", body: "[{{clipboard}}]")), hints: later, excluded: excluded,
                                             ledger: ledger) else {
            Issue.record("スニペットは中止するはず"); return
        }
        #expect(pb.textReads == 0)
        #expect(pb.replaceCount == 0)
    }

    @Test("（修正前の再現）停止中に判定を記録しないと、手掛かりが切れた後に本文を読んでしまう")
    func reproducesTheGapWithoutObservation() {
        let pb = copiedFromVaultWhilePaused()
        let state = ClipboardPreview.textState(pb, hints: SourceHints(frontmost: "com.apple.Notes"), excluded: excluded, ledger: ProtectionLedger())
        #expect(state == .text("secret-from-vault")) // これを防ぐのが observeWhilePaused
    }

    @Test("再開後の監視は、停止中に判定した世代を履歴に入れない")
    func resumeDoesNotCapturePausedCopy() {
        let pb = copiedFromVaultWhilePaused()
        let ledger = ProtectionLedger()
        let settled = ClipboardJudgement.observeWhilePaused(pb, lastChangeCount: 0, hints: SourceHints(frontmost: "com.apple.Notes"),
                                                            excluded: excluded, ledger: ledger)
        let outcome = ClipboardCapture.capture(from: pb, lastChangeCount: settled, hints: SourceHints(frontmost: nil),
                                               options: CaptureOptions(excludedBundleIDs: excluded), ledger: ledger)
        #expect(outcome == .unchanged)
    }
}

// MARK: - 中2

@Suite("v0.3 中2: 取り込んだ独自スキームの URL は、既存の許可を引き継がずに無効で取り込む")
struct V03ImportCustomSchemeTests {
    @Test("同じスキームを許可していても、取り込んだ独自 URL は実行しない。確認画面に URL を出す")
    func customURLDisabledEvenIfApproved() throws {
        var current = AppSettings()
        current.urlSchemeApprovals = [URLSchemeApproval(scheme: "obsidian", handler: "md.obsidian", path: "/Applications/Obsidian.app")]
        var src = AppSettings()
        src.bindings = [ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad1, modifiers: KeyCombo.shift),
                                        action: .openURL("obsidian://open?vault=other")),
                        ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad2, modifiers: KeyCombo.shift), action: .openURL("https://example.com"))]
        let data = try SettingsTransfer.export(settings: src, snippets: [], appVersion: "0.3.0")
        guard case .success(let e) = SettingsTransfer.parse(data) else { Issue.record("読めるはず"); return }
        let plan = SettingsTransfer.plan(e, current: current, currentSnippets: [], mode: .replace)
        var after = current
        var sn: [Snippet] = []
        SettingsTransfer.apply(plan, to: &after, snippets: &sn)
        #expect(!ShortcutValidator.isRunnable(after.bindings[0], in: after))
        #expect(ShortcutValidator.isRunnable(after.bindings[1], in: after)) // Web の URL はそのまま
        #expect(plan.report.notes.contains { $0.contains("obsidian://open?vault=other") })
    }
}

// MARK: - 中3

@Suite("v0.3 中3: 取り込むファイルはリンクをたどらず、通常のファイルだけを上限まで読む")
struct V03ImportFileReadTests {
    private func dir(_ p: String) throws -> URL {
        let d = tempDir(p)
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    @Test("通常のファイルは読める")
    func readsRegularFile() throws {
        let d = try dir("wk-v03-read")
        defer { try? fm.removeItem(at: d) }
        let f = d.appendingPathComponent("a.json")
        try Data("{}".utf8).write(to: f)
        #expect(SettingsTransfer.readImportFile(path: f.path) == .success(Data("{}".utf8)))
    }

    @Test("リンク・ディレクトリ・FIFO・無いファイルは読まない（FIFO でも待たない）")
    func rejectsNonRegular() throws {
        let d = try dir("wk-v03-read2")
        defer { try? fm.removeItem(at: d) }
        let target = d.appendingPathComponent("t.json")
        try Data("{}".utf8).write(to: target)
        let link = d.appendingPathComponent("link.json")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        let fifo = d.appendingPathComponent("fifo.json")
        #expect(mkfifo(fifo.path, 0o600) == 0)
        for p in [link.path, d.path, fifo.path, d.appendingPathComponent("none.json").path] {
            #expect(SettingsTransfer.readImportFile(path: p) == .failure(.unreadableFile))
        }
    }

    @Test("上限を超えるファイルは、中身を読まずに断る")
    func rejectsTooLarge() throws {
        let d = try dir("wk-v03-read3")
        defer { try? fm.removeItem(at: d) }
        let big = d.appendingPathComponent("big.json")
        try Data(repeating: 0x20, count: SettingsTransfer.maxFileBytes + 1).write(to: big)
        #expect(SettingsTransfer.readImportFile(path: big.path) == .failure(.tooLarge))
        let edge = d.appendingPathComponent("edge.json")
        try Data(repeating: 0x20, count: SettingsTransfer.maxFileBytes).write(to: edge)
        guard case .success(let data) = SettingsTransfer.readImportFile(path: edge.path) else { Issue.record("上限ちょうどは読める"); return }
        #expect(data.count == SettingsTransfer.maxFileBytes)
    }
}

// MARK: - 中4

@Suite("v0.3 中4: 取り込みは2つのファイルを両方保存できたときだけ確定し、片方だけの状態を残さない")
struct V03ImportCommitTests {
    private func plan(_ snippets: [Snippet]) -> SettingsTransfer.ImportPlan {
        var e = SettingsExport(appVersion: "0.3.0", exportedAt: Date(), bindings: [], snippets: snippets)
        e.bindings = [ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad1, modifiers: KeyCombo.shift), action: .expandSnippet(id: snippets[0].id))]
        return SettingsTransfer.plan(e, current: AppSettings(), currentSnippets: [], mode: .replace)
    }

    private func store(_ p: String) -> (URL, DataStore) {
        let root = tempDir(p)
        return (root, DataStore(paths: DataPaths(root: root)))
    }

    @Test("設定を保存できなければ、保存済みのスニペットを元に戻して失敗を返す（取り込み中の記録も消す）")
    func rollsBackSnippetsWhenSettingsFail() {
        let (root, st) = store("wk-v03-rb")
        defer { try? fm.removeItem(at: root) }
        let old = [Snippet(title: "旧", body: "a")]
        #expect(st.saveSnippets(old))
        let r = st.commitImport(plan([Snippet(title: "新", body: "b")]), settings: AppSettings(), snippets: old,
                                saveSettings: { _ in false })
        #expect(r.map { _ in true } == .failure(.saveFailed))
        #expect(st.loadSnippets().value == old) // 元に戻した
        #expect(st.read(DataStore.importJournalName) == .missing)
    }

    @Test("スニペットを保存できなければ、設定は保存しない")
    func stopsWhenSnippetsFail() {
        let (root, st) = store("wk-v03-sn")
        defer { try? fm.removeItem(at: root) }
        var settingsSaved = false
        let r = st.commitImport(plan([Snippet(title: "新", body: "b")]), settings: AppSettings(), snippets: [],
                                saveSettings: { _ in settingsSaved = true; return true }, saveSnippets: { _ in false })
        #expect(r.map { _ in true } == .failure(.saveFailed))
        #expect(!settingsSaved)
    }

    @Test("両方保存できたら、ファイルにも反映後の値が残る")
    func commitsBothFiles() throws {
        let (root, st) = store("wk-v03-commit")
        defer { try? fm.removeItem(at: root) }
        let p = plan([Snippet(title: "新", body: "b")])
        guard case .success(let r) = st.commitImport(p, settings: AppSettings(), snippets: []) else {
            Issue.record("確定できるはず"); return
        }
        #expect(st.loadSnippets().value == r.snippets)
        #expect(st.loadSettings().value?.bindings == r.settings.bindings)
        #expect(r.settings.bindings.first?.action == .expandSnippet(id: r.snippets[0].id))
        #expect(r.backups.count == 2)
        #expect(st.read(DataStore.importJournalName) == .missing)
    }
}

// MARK: - 中5

@Suite("v0.3 中5: {{clipboard}} の展開後の大きさに上限を設ける")
struct V03ExpansionLimitTests {
    @Test("上限を超える展開は nil。上限内は上限なしと同じ結果")
    func limitedExpansion() {
        let body = String(repeating: "{{clipboard}}", count: 10)
        let clip = String(repeating: "x", count: 200 * 1024)
        #expect(SnippetExpander.expand(body, clipboard: clip, maxBytes: SnippetExpander.maxOutputBytes) == nil)
        #expect(SnippetExpander.expand("a{{clipboard}}b", clipboard: "あ", maxBytes: 10) == "aあb")
        #expect(SnippetExpander.expand("a{{clipboard}}b", clipboard: "あ", maxBytes: 4) == nil) // 5 バイト
    }

    @Test("大きくなりすぎるスニペットはコピーしない（クリップボードも書き換えない）")
    func copyBlocked() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text(String(repeating: "y", count: 300 * 1024)))
        let copier = ClipboardCopier(pasteboard: pb)
        let s = Snippet(title: "t", body: String(repeating: "{{clipboard}}\n", count: 8))
        guard case .blocked(let reason) = copier.prepare(.snippet(s), hints: noHints, excluded: []) else {
            Issue.record("中止するはず"); return
        }
        #expect(reason.contains("大きすぎる"))
        #expect(pb.replaceCount == 0)
    }

    @Test("プレビューはクリップボードの先頭だけを使い、展開後も上限で切る")
    func previewBounded() {
        let clip = String(repeating: "z", count: 100_000)
        let s = Snippet(title: "t", body: String(repeating: "{{clipboard}}", count: 1000))
        let p = ClipboardPreview.snippet(s, state: .text(clip))
        #expect(p.utf8.count <= SnippetExpander.previewMaxBytes + "…".utf8.count)
        #expect(p.hasSuffix("…"))
        #expect(SnippetExpander.preview("[{{clipboard}}]", clipboard: "abc") == "[abc]") // 小さいものはそのまま
    }
}

// MARK: - 中6

@Suite("v0.3 中6: パネルの表示中はパネルの操作キーを優先し、登録をまたぐホットキーのイベントは無効にする")
struct V03PanelPriorityTests {
    private func combo(_ code: UInt32, _ mods: UInt32 = 0) -> KeyCombo { KeyCombo(keyCode: code, modifiers: mods) }

    @Test("グローバルショートカットの組み合わせから、パネルの操作を判定する")
    func panelCommandFromCombo() {
        #expect(PanelKeyCommand.from(combo: combo(0x12, KeyCombo.cmd)) == .quickCopy(1))             // ⌘1
        #expect(PanelKeyCommand.from(combo: combo(0x19, KeyCombo.cmd)) == .quickCopy(9))             // ⌘9
        #expect(PanelKeyCommand.from(combo: combo(KeyCode.keypad3, KeyCombo.cmd)) == .quickCopy(3))  // ⌘Num3
        #expect(PanelKeyCommand.from(combo: combo(0x24, KeyCombo.shift)) == .commit(.plain))         // ⇧↩
        #expect(PanelKeyCommand.from(combo: combo(KeyCode.keypadEnter, KeyCombo.control)) == .commit(.trimmed))
        #expect(PanelKeyCommand.from(combo: combo(KeyCode.keypadEnter, KeyCombo.option)) == .copyOnly(.none)) // v0.5 ⌥↩ = コピーのみ
        #expect(PanelKeyCommand.from(combo: combo(0x23, KeyCombo.cmd)) == .togglePin)                // ⌘P
        #expect(PanelKeyCommand.from(combo: combo(KeyCode.space, KeyCombo.option)) == nil)           // ⌥Space（パネルを開く）
        #expect(PanelKeyCommand.from(combo: combo(KeyCode.keypad1, KeyCombo.shift)) == nil)          // ⇧Num1
        #expect(PanelKeyCommand.from(combo: combo(0x69)) == nil)                                     // F13
    }

    @Test("登録 ID は使い回さない。登録し直す前の ID は、どのルールにも対応しない")
    func registryNeverReusesIDs() {
        var r = HotKeyRegistry<String>()
        let a = r.add("old-1"), b = r.add("old-2")
        r.removeAll()
        let c = r.add("new-1")
        #expect(Set([a, b, c]).count == 3)
        #expect(r.value(for: a) == nil && r.value(for: b) == nil)
        #expect(r.value(for: c) == "new-1")
        r.remove(c)
        #expect(r.count == 0)
    }
}

// MARK: - 中7

@Suite("v0.3 中7: 書き出したファイルは自分だけが読める 0600")
struct V03ExportPermissionTests {
    @Test("umask 022 でも 0600。既存の 0644 のファイルを上書きしても 0600")
    func writes0600() throws {
        let d = tempDir("wk-v03-export")
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: d) }
        let old = umask(0o022)
        defer { umask(old) }
        let f = d.appendingPathComponent("settings.json")
        try SettingsTransfer.writeExport(Data("{}".utf8), to: f)
        #expect(fileMode(f) == 0o600)
        try fm.removeItem(at: f)
        try Data("x".utf8).write(to: f)
        #expect(chmod(f.path, 0o644) == 0)
        try SettingsTransfer.writeExport(Data("{}".utf8), to: f)
        #expect(fileMode(f) == 0o600)
        #expect(try Data(contentsOf: f) == Data("{}".utf8))
    }
}

// MARK: - 軽微8・9

@Suite("v0.3 軽微8・9: 読み込めない設定は書き出さない／削除済みのスニペットのルールは実行しない")
struct V03MinorTests {
    @Test("読み込みの上限を超える設定は、書き出す前に止めて項目を示す")
    func exportValidatesLikeImport() {
        let long = Snippet(title: String(repeating: "長", count: SettingsTransfer.maxTitleLength + 1), body: "")
        do {
            _ = try SettingsTransfer.export(settings: AppSettings(), snippets: [long], appVersion: "0.3.0")
            Issue.record("書き出せないはず")
        } catch let e as SettingsTransfer.ImportError {
            guard case .fieldTooLong(let f) = e else { Issue.record("項目の長さの誤りのはず"); return }
            #expect(f.contains("タイトル") && f.contains("長長長"))
        } catch {
            Issue.record("想定外のエラー: \(error)")
        }
        var many = AppSettings()
        many.bindings = (0...SettingsTransfer.maxBindings).map { _ in ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .showPanel) }
        #expect(throws: SettingsTransfer.ImportError.tooManyBindings) {
            _ = try SettingsTransfer.export(settings: many, snippets: [], appVersion: "0.3.0")
        }
    }

    @Test("削除済みのスニペットを指すルールは、問題ありとして登録せず、テンキーマップでも実行不可で表示する")
    func missingSnippetIsNotRunnable() {
        let kept = Snippet(title: "残す", body: "a")
        var s = AppSettings()
        let gone = ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad4, modifiers: KeyCombo.shift), action: .expandSnippet(id: UUID()))
        let ok = ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad5, modifiers: KeyCombo.shift), action: .expandSnippet(id: kept.id))
        s.bindings = [gone, ok]
        let ids: Set<UUID> = [kept.id]
        #expect(!ShortcutValidator.isRunnable(gone, in: s, snippetIDs: ids))
        #expect(ShortcutValidator.issues(for: gone, in: s, snippetIDs: ids).contains { $0.level == .error && $0.message.contains("削除") })
        #expect(ShortcutValidator.isRunnable(ok, in: s, snippetIDs: ids))
        let slots = NumpadKeymap.slots(filter: .shift, settings: s, snippetIDs: ids)
        #expect(slots.first { $0.key.keyCode == KeyCode.keypad4 }?.state == .error)
        #expect(slots.first { $0.key.keyCode == KeyCode.keypad5 }?.state == .active)
    }
}
