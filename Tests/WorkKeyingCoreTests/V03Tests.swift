import Foundation
import Testing
@testable import WorkKeyingCore

// v0.3: スニペット（タグ・変数）・パネルのピル / キー操作・クイックコピー・設定のエクスポート / インポート・
// テンキーのビジュアルマップ・v0.2 → v0.3 の設定の移行・オンボーディング・第5回レビュー 軽微1。

private let fm = FileManager.default
private let cmdV = KeyCombo(keyCode: KeyCode.v, modifiers: KeyCombo.cmd)
private let tokyo = TimeZone(identifier: "Asia/Tokyo")!
/// 2026-11-30 09:05（東京）
private let fixedNow = Date(timeIntervalSince1970: 1_795_997_100)

private func shiftNum(_ code: UInt32) -> KeyCombo { KeyCombo(keyCode: code, modifiers: KeyCombo.shift) }

// MARK: - スニペット

@Suite("v0.3 スニペット: タグ・変数展開")
struct V03SnippetTests {
    @Test("v0.2 の snippets.json（tags が無い）をそのまま読め、タグは空になる")
    func decodesV02Snippets() throws {
        let json = """
        [{ "id": "00000000-0000-0000-0000-0000000000AA", "title": "翻訳", "body": "{{clipboard}}", "keyword": "yaku" }]
        """
        let s = try JSONDecoder().decode([Snippet].self, from: Data(json.utf8))
        #expect(s.count == 1 && s[0].tags.isEmpty && s[0].keyword == "yaku")
        // タグ付きで保存し直しても読める
        var t = s[0]
        t.tags = ["翻訳", "AI"]
        let again = try JSONDecoder().decode(Snippet.self, from: JSONEncoder().encode(t))
        #expect(again == t)
    }

    @Test("タグは前後の空白と # を除き、空・重複（大文字小文字を区別しない）を捨てる")
    func normalizesTags() {
        #expect(Snippet.normalizedTags([" #AI ", "ai", "", "＃翻訳", "翻訳", "Mail"]) == ["AI", "翻訳", "Mail"])
        #expect(Snippet.parseTags("翻訳, AI、メール  #日報") == ["翻訳", "AI", "メール", "日報"])
        #expect(Snippet(title: "a", body: "", tags: ["x", "X", " "]).tags == ["x"])
    }

    @Test("{{date}} {{time}} {{datetime}} を展開する")
    func expandsDateVariables() {
        let out = SnippetExpander.expand("{{date}}|{{time}}|{{datetime}}|{{ DateTime }}", clipboard: nil, now: fixedNow, timeZone: tokyo)
        #expect(out == "2026-11-30|09:05|2026-11-30 09:05|2026-11-30 09:05")
    }

    @Test("{{clipboard}} はテキストが無いとき（画像・空・機密で読んでいない）空文字になる")
    func clipboardNilIsEmpty() {
        #expect(SnippetExpander.expand("[{{clipboard}}]", clipboard: nil) == "[]")
        #expect(SnippetExpander.variables.map(\.name) == ["{{date}}", "{{time}}", "{{datetime}}", "{{clipboard}}"])
    }

    @Test("画像のクリップボードでは {{clipboard}} を空にしてコピーする（画像の中身は読まない）")
    func imageClipboardExpandsToEmpty() {
        let pb = FakePasteboard()
        pb.externalCopy([[PasteboardType.png: Data([0x89, 0x50])]])
        let copier = ClipboardCopier(pasteboard: pb)
        let s = Snippet(title: "t", body: "前{{clipboard}}後")
        guard case .ready(let p) = copier.prepare(.snippet(s), hints: noHints, excluded: []) else {
            Issue.record("準備できるはず"); return
        }
        #expect(p.representations[PasteboardType.utf8Text] == Data("前後".utf8))
        #expect(!pb.readTypes.contains(PasteboardType.png))
    }

    @Test("機密のクリップボードでは、変数の有無に関係なくスニペットを中止する（原本を上書きしない）")
    func protectedClipboardStillBlocks() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("secret", extra: concealed))
        let copier = ClipboardCopier(pasteboard: pb)
        for body in ["{{clipboard}}", "定型文 {{date}}"] {
            guard case .blocked = copier.prepare(.snippet(Snippet(title: "t", body: body)), hints: noHints, excluded: []) else {
                Issue.record("中止されるはず: \(body)"); continue
            }
        }
        #expect(pb.textReads == 0)
        #expect(pb.replaceCount == 0)
    }

    @Test("スニペットにも前後の空白を除く変換を掛けられる。結果が空ならコピーしない")
    func snippetTransform() {
        let pb = FakePasteboard()
        pb.externalCopy(FakePasteboard.text("  hello \n"))
        let copier = ClipboardCopier(pasteboard: pb)
        guard case .ready(let p) = copier.prepare(.snippet(Snippet(title: "t", body: "{{clipboard}}")), hints: noHints, excluded: [],
                                                  transform: .trimmed) else { Issue.record("準備できるはず"); return }
        #expect(p.representations[PasteboardType.utf8Text] == Data("hello".utf8))
        pb.externalCopy(FakePasteboard.text("   "))
        guard case .blocked = copier.prepare(.snippet(Snippet(title: "t", body: "{{clipboard}}")), hints: noHints, excluded: [],
                                             transform: .trimmed) else { Issue.record("空は中止するはず"); return }
    }

    @Test("タグでも検索でき、キーワード・タイトルの次に強く一致する")
    func searchByTag() {
        let a = Snippet(title: "日報", body: "x", keyword: "nippo", tags: ["定型"])
        let b = Snippet(title: "メール", body: "定型の挨拶", keyword: "mail")
        let r = PanelSearch.entries(query: "定型", scope: .snippets, snippets: [b, a], history: [])
        #expect(r.map(\.id) == ["s:" + a.id.uuidString, "s:" + b.id.uuidString]) // タグ一致が本文一致より上
        #expect(a.metaDescription == "nippo · #定型 · スニペット")
    }
}

// MARK: - パネル

@Suite("v0.3 パネル: ピル型の種別・⌘1〜9・キー操作")
struct V03PanelTests {
    private var history: [ClipboardItem] {
        var h = ClipboardHistory()
        h.add(ClipboardItem.fromText("text one", now: Date(timeIntervalSince1970: 1))!)
        h.add(ClipboardItem.fromText("https://example.com/", now: Date(timeIntervalSince1970: 2))!)
        h.add(ClipboardItem(kind: .image, imageFileName: "\(UUID().uuidString).png", imageWidth: 10, imageHeight: 20,
                            contentHash: "i:1", createdAt: Date(timeIntervalSince1970: 3)))
        h.add(ClipboardItem.fromText("pinned text", now: Date(timeIntervalSince1970: 4))!)
        h.togglePin(id: h.items.first { $0.text == "pinned text" }!.id)
        return h.items
    }
    private let snippets = [Snippet(title: "s1", body: "b")]

    @Test("ピルは すべて / テキスト / 画像 / ピン / スニペット の順で、⇥・⇧⇥ で循環する")
    func scopesCycle() {
        #expect(PanelScope.allCases.map(\.label) == ["すべて", "テキスト", "画像", "ピン", "スニペット"])
        #expect(PanelScope.all.next == .text && PanelScope.snippets.next == .all)
        #expect(PanelScope.all.previous == .snippets && PanelScope.text.previous == .all)
        for s in PanelScope.allCases { #expect(s.next.previous == s) }
    }

    @Test("種別ごとに絞り込む（テキストは URL を含む・ピンはピン留めだけ・スニペットは履歴を含まない）")
    func scopeFilters() {
        func count(_ s: PanelScope) -> Int { PanelSearch.entries(query: "", scope: s, snippets: snippets, history: history).count }
        #expect(count(.all) == 5)
        #expect(count(.text) == 3)
        #expect(count(.image) == 1)
        #expect(count(.pinned) == 1)
        #expect(count(.snippets) == 1)
        let images = PanelSearch.entries(query: "image", scope: .image, snippets: snippets, history: history)
        #expect(images.count == 1)
    }

    @Test("⌘ 番号は上位9件だけ。番号から一覧の位置へ（範囲外は nil）")
    func quickNumbers() {
        #expect((0..<12).map(PanelSearch.quickNumber(at:)) == [1, 2, 3, 4, 5, 6, 7, 8, 9, nil, nil, nil])
        #expect(PanelSearch.index(forQuickNumber: 1, count: 3) == 0)
        #expect(PanelSearch.index(forQuickNumber: 3, count: 3) == 2)
        #expect(PanelSearch.index(forQuickNumber: 4, count: 3) == nil)
        #expect(PanelSearch.index(forQuickNumber: 0, count: 20) == nil)
        #expect(PanelSearch.index(forQuickNumber: 10, count: 20) == nil)
    }

    @Test("⌘1〜⌘9 は即コピー。⌘0・修飾キーが違うものは扱わない")
    func commandDigits() {
        let row: [UInt16] = [0x12, 0x13, 0x14, 0x15, 0x17, 0x16, 0x1A, 0x1C, 0x19] // 数字の列 1〜9
        for (i, code) in row.enumerated() {
            #expect(PanelKeyCommand.from(keyCode: code, modifiers: .command) == .quickCopy(i + 1))
            #expect(PanelKeyCommand.from(keyCode: UInt16(KeyCode.keypadDigits[i + 1]), modifiers: .command) == .quickCopy(i + 1))
        }
        #expect(PanelKeyCommand.from(keyCode: 0x1D, modifiers: .command) == nil)
        #expect(PanelKeyCommand.from(keyCode: 0x12, modifiers: []) == nil) // 検索欄への入力
        #expect(PanelKeyCommand.from(keyCode: 0x12, modifiers: [.command, .shift]) == nil)
    }

    @Test("↩ はそのまま、⇧↩ は書式なし、⌃↩ は空白を除く（v0.5 で ⌥↩ から移動）、⌥↩ はコピーのみ。テンキーの Enter も同じ")
    func returnVariants() {
        for code: UInt16 in [0x24, 0x4C] {
            #expect(PanelKeyCommand.from(keyCode: code, modifiers: []) == .commit(.none))
            #expect(PanelKeyCommand.from(keyCode: code, modifiers: .shift) == .commit(.plain))
            #expect(PanelKeyCommand.from(keyCode: code, modifiers: .control) == .commit(.trimmed))
            #expect(PanelKeyCommand.from(keyCode: code, modifiers: .option) == .copyOnly(.none))
            #expect(PanelKeyCommand.from(keyCode: code, modifiers: [.shift, .command]) == nil)
        }
    }

    @Test("そのほかのキー操作（移動・⇥・Esc・⌘P・⌘⌫・⌘,）")
    func otherKeys() {
        #expect(PanelKeyCommand.from(keyCode: 0x7E, modifiers: []) == .move(-1))
        #expect(PanelKeyCommand.from(keyCode: 0x7D, modifiers: []) == .move(1))
        #expect(PanelKeyCommand.from(keyCode: 0x30, modifiers: []) == .nextScope)
        #expect(PanelKeyCommand.from(keyCode: 0x30, modifiers: .shift) == .previousScope)
        #expect(PanelKeyCommand.from(keyCode: 0x35, modifiers: []) == .close)
        #expect(PanelKeyCommand.from(keyCode: 0x23, modifiers: .command) == .togglePin)
        #expect(PanelKeyCommand.from(keyCode: 0x33, modifiers: .command) == .delete)
        #expect(PanelKeyCommand.from(keyCode: 0x33, modifiers: []) == nil) // 検索欄の ⌫
        #expect(PanelKeyCommand.from(keyCode: 0x2B, modifiers: .command) == .openSettings)
        #expect(PanelKeyCommand.from(keyCode: 0x00, modifiers: []) == nil)
    }

    @Test("行の情報: 種別と文字数・画像のサイズ・相対時刻")
    func rowMeta() {
        #expect(ClipboardItem.fromText("あいう")!.metaDescription == "テキスト · 3文字")
        #expect(ClipboardItem.fromText("https://example.com")!.metaDescription == "URL")
        #expect(ClipboardItem(kind: .image, imageWidth: 1440, imageHeight: 900, contentHash: "i").metaDescription == "画像 · 1440×900")
        let now = fixedNow
        #expect(RelativeTimeText.string(now.addingTimeInterval(-5), now: now) == "たった今")
        #expect(RelativeTimeText.string(now.addingTimeInterval(-120), now: now) == "2分前")
        #expect(RelativeTimeText.string(now.addingTimeInterval(-3 * 3600), now: now) == "3時間前")
        #expect(RelativeTimeText.string(now.addingTimeInterval(-30 * 3600), now: now) == "昨日")
        #expect(RelativeTimeText.string(now.addingTimeInterval(-3 * 86_400), now: now) == "3日前")
        #expect(RelativeTimeText.string(now.addingTimeInterval(60), now: now) == "たった今") // 時計のずれ
    }
}

// MARK: - クイックコピー

@Suite("v0.3 クイックコピー: 書式なし・前後の空白を除く")
struct V03QuickCopyTests {
    @Test("URL の項目: そのままなら URL 型も付け、書式なしならプレーンテキストだけ")
    func urlRepresentations() throws {
        let item = try #require(ClipboardItem.fromText("https://example.com/a"))
        let normal = try #require(CopyRepresentations.text(for: item))
        #expect(Set(normal.keys) == [PasteboardType.utf8Text, PasteboardType.url])
        let plain = try #require(CopyRepresentations.text(for: item, transform: .plain))
        #expect(Array(plain.keys) == [PasteboardType.utf8Text])
    }

    @Test("前後の空白・改行を除く。中の改行は残す。空になるならコピーしない")
    func trimmed() throws {
        let item = try #require(ClipboardItem.fromText("  \n 1行目\n2行目 \t\n"))
        let r = try #require(CopyRepresentations.text(for: item, transform: .trimmed))
        #expect(r[PasteboardType.utf8Text] == Data("1行目\n2行目".utf8))
        #expect(CopyRepresentations.text(for: item, transform: .plain)?[PasteboardType.utf8Text] == Data("  \n 1行目\n2行目 \t\n".utf8))
        let blank = ClipboardItem(kind: .text, text: "   ", contentHash: "t")
        #expect(CopyRepresentations.text(for: blank, transform: .trimmed) == nil)
    }

    @Test("画像の項目はテキストの変換の対象外")
    func imageNotText() {
        #expect(CopyRepresentations.text(for: ClipboardItem(kind: .image, imageFileName: "a.png", contentHash: "i")) == nil)
    }

    @Test("変換した内容も自分の書き込みとして1回だけ書く（履歴に入らない）")
    func writesOnce() throws {
        let pb = FakePasteboard()
        let copier = ClipboardCopier(pasteboard: pb)
        let item = try #require(ClipboardItem.fromText(" x "))
        let reps = try #require(CopyRepresentations.text(for: item, transform: .trimmed))
        guard case .ready(let p) = copier.prepare(.item(reps), hints: noHints, excluded: []) else { Issue.record("準備できるはず"); return }
        guard case .copied = copier.write(p) else { Issue.record("書けるはず"); return }
        #expect(pb.replaceCount == 1)
        let captured = ClipboardCapture.capture(from: pb, lastChangeCount: 0, hints: noHints, options: opts)
        #expect(captured == .ignored(changeCount: pb.changeCount, reason: "own"))
    }
}

// MARK: - 設定のエクスポート / インポート

@Suite("v0.3 設定のエクスポート / インポート: 検証と安全な取り込み")
struct V03SettingsTransferTests {
    private func sampleSettings(snippetID: UUID) -> AppSettings {
        var s = AppSettings()
        s.bindings += [
            ShortcutBinding(combo: shiftNum(KeyCode.keypad1), action: .voiceInput(VoiceInputConfig(method: .hold))),
            ShortcutBinding(combo: shiftNum(KeyCode.keypad2), action: .activateApp(bundleID: "com.example.app", name: "Example", path: "/Applications/Example.app")),
            ShortcutBinding(combo: shiftNum(KeyCode.keypad3), action: .openURL("obsidian://open?vault=a")),
            ShortcutBinding(combo: shiftNum(KeyCode.keypad4), action: .expandSnippet(id: snippetID)),
        ]
        s.urlSchemeApprovals = [URLSchemeApproval(scheme: "obsidian", handler: "md.obsidian", path: "/Applications/Obsidian.app")]
        return s
    }

    private func exportJSON(_ bindings: [ShortcutBinding], snippets: [Snippet] = [], extra: [String: Any] = [:]) throws -> Data {
        var s = AppSettings()
        s.bindings = bindings
        let data = try SettingsTransfer.export(settings: s, snippets: snippets, appVersion: "0.3.0", now: fixedNow)
        guard !extra.isEmpty else { return data }
        var obj = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        obj.merge(extra) { _, b in b }
        return try JSONSerialization.data(withJSONObject: obj)
    }

    /// 書き出しの検証を通らない（上限を超える）ファイルを作る。読み込み側の検証を確かめる用
    private func exportJSONUnchecked(_ bindings: [ShortcutBinding], snippets: [Snippet] = []) throws -> Data {
        let e = SettingsExport(appVersion: "0.3.0", exportedAt: fixedNow, bindings: bindings, snippets: snippets)
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return try enc.encode(e)
    }

    @Test("書き出して読み込むと同じルールとスニペットに戻る。アプリの場所と URL スキームの許可は書き出さない")
    func roundTripWithoutPathsAndApprovals() throws {
        let snip = Snippet(title: "定型", body: "{{date}}", keyword: "t", tags: ["x"])
        let s = sampleSettings(snippetID: snip.id)
        let data = try SettingsTransfer.export(settings: s, snippets: [snip], appVersion: "0.3.0", now: fixedNow)
        let text = try #require(String(data: data, encoding: .utf8))
        #expect(!text.contains("/Applications/Example.app"))
        #expect(!text.contains("urlSchemeApprovals") && !text.contains("md.obsidian"))
        guard case .success(let e) = SettingsTransfer.parse(data) else { Issue.record("読めるはず"); return }
        #expect(e.format == SettingsExport.formatID && e.formatVersion == 1 && e.appVersion == "0.3.0")
        #expect(e.snippets == [snip])
        #expect(e.bindings.count == s.bindings.count)
        #expect(e.bindings[2].action == .activateApp(bundleID: "com.example.app", name: "Example", path: ""))
    }

    @Test("壊れた・違う形式・新しい版・大きすぎるファイルは何も読まない")
    func rejectsBrokenFiles() throws {
        #expect(SettingsTransfer.parse(Data("not json".utf8)) == .failure(.notJSON))
        #expect(SettingsTransfer.parse(Data("[1,2]".utf8)) == .failure(.notJSON))
        #expect(SettingsTransfer.parse(Data(#"{"format":"other","formatVersion":1}"#.utf8)) == .failure(.wrongFormat))
        #expect(SettingsTransfer.parse(Data(#"{"format":"work-keying.settings-export"}"#.utf8)) == .failure(.wrongFormat))
        // v0.4 で形式 2 を追加した。この版より新しい形式は読まない
        let future = SettingsExport.currentFormatVersion + 1
        let newer = try exportJSON([], extra: ["formatVersion": future])
        #expect(SettingsTransfer.parse(newer) == .failure(.unsupportedVersion(future)))
        let big = Data(repeating: 0x20, count: SettingsTransfer.maxFileBytes + 1)
        #expect(SettingsTransfer.parse(big) == .failure(.tooLarge))
        // 必須の項目が無い・型が違う
        #expect(SettingsTransfer.parse(Data(#"{"format":"work-keying.settings-export","formatVersion":1}"#.utf8)) == .failure(.invalidContent))
        let wrongType = try exportJSON([], extra: ["bindings": "x"])
        #expect(SettingsTransfer.parse(wrongType) == .failure(.invalidContent))
    }

    @Test("この版が知らない操作を含むファイルは、全体を読まない")
    func rejectsUnknownAction() throws {
        let data = try exportJSON([ShortcutBinding(combo: shiftNum(KeyCode.keypad1), action: .showPanel)])
        var text = try #require(String(data: data, encoding: .utf8))
        text = text.replacingOccurrences(of: "\"showPanel\"", with: "\"runShellScript\"")
        #expect(SettingsTransfer.parse(Data(text.utf8)) == .failure(.invalidContent))
    }

    @Test("件数・長さの上限を超えるファイルは読まない")
    func rejectsTooMany() throws {
        let many = (0...SettingsTransfer.maxBindings).map { _ in ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .showPanel) }
        #expect(SettingsTransfer.parse(try exportJSONUnchecked(many)) == .failure(.tooManyBindings))
        let longTitle = Snippet(title: String(repeating: "あ", count: SettingsTransfer.maxTitleLength + 1), body: "")
        guard case .failure(.fieldTooLong(let f)) = SettingsTransfer.parse(try exportJSONUnchecked([], snippets: [longTitle])) else {
            Issue.record("長すぎるタイトルは読まないはず"); return
        }
        #expect(f.contains("タイトル"))
        let longName = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .activateApp(bundleID: "", name: String(repeating: "a", count: 2000)))
        #expect(SettingsTransfer.parse(try exportJSONUnchecked([longName])) == .failure(.fieldTooLong("アプリ")))
    }

    @Test("⌘V（予約キー）をトリガー・送出・音声入力のキーに使うルールと、修飾キーだけのトリガーは取り込まない")
    func skipsReservedAndInvalidTriggers() throws {
        var voice = VoiceInputConfig(method: .tap)
        voice.key = cmdV
        let data = try exportJSON([
            ShortcutBinding(combo: cmdV, action: .showPanel),
            ShortcutBinding(combo: shiftNum(KeyCode.keypad1), action: .sendKeys(cmdV)),
            ShortcutBinding(combo: shiftNum(KeyCode.keypad2), action: .voiceInput(voice)),
            ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.fn), action: .showPanel),
            ShortcutBinding(combo: shiftNum(KeyCode.keypad3), action: .screenshotToClipboard),
        ])
        guard case .success(let e) = SettingsTransfer.parse(data) else { Issue.record("読めるはず"); return }
        let plan = SettingsTransfer.plan(e, current: AppSettings(), currentSnippets: [], mode: .replace)
        #expect(plan.report.skippedReserved == 3)
        #expect(plan.report.skippedInvalidTrigger == 1)
        #expect(plan.bindings.map(\.combo) == [shiftNum(KeyCode.keypad3)])
        #expect(!plan.bindings.contains { ShortcutValidator.isReserved($0.combo) || $0.action.sentCombo == cmdV })
    }

    @Test("ファイルに URL スキームの許可が書いてあっても取り込まない。独自スキームは未許可・危険な URL は無効で取り込む")
    func urlSchemesNeverAutoApproved() throws {
        let data = try exportJSON([
            ShortcutBinding(combo: shiftNum(KeyCode.keypad1), action: .openURL("slack://open")),
            ShortcutBinding(combo: shiftNum(KeyCode.keypad2), action: .openURL("file:///etc/passwd")),
            ShortcutBinding(combo: shiftNum(KeyCode.keypad3), action: .openURL("javascript:alert(1)")),
            ShortcutBinding(combo: shiftNum(KeyCode.keypad4), action: .openURL("https://example.com")),
        ], extra: ["urlSchemeApprovals": [["scheme": "slack", "handler": "com.tinyspeck.slackmacgap", "path": "/Applications/Slack.app"]]])
        guard case .success(let e) = SettingsTransfer.parse(data) else { Issue.record("読めるはず"); return }
        var current = AppSettings()
        current.urlSchemeApprovals = []
        let plan = SettingsTransfer.plan(e, current: current, currentSnippets: [], mode: .replace)
        #expect(plan.report.unapprovedSchemes == ["slack"])
        #expect(plan.report.disabledURLs == 2)
        var after = current
        var sn: [Snippet] = []
        SettingsTransfer.apply(plan, to: &after, snippets: &sn)
        #expect(after.urlSchemeApprovals.isEmpty) // 許可は増えない
        let slack = try #require(after.bindings.first { $0.action == .openURL("slack://open") })
        #expect(!ShortcutValidator.isRunnable(slack, in: after)) // 許可するまで開かない
        #expect(after.bindings.filter { !$0.enabled }.count == 3) // file: と javascript: と、独自スキームの slack: は無効
        #expect(plan.report.disabledCustomURLs == ["slack://open"])
        let https = try #require(after.bindings.first { $0.action == .openURL("https://example.com") })
        #expect(ShortcutValidator.isRunnable(https, in: after))
    }

    @Test("このマシンで既に許可した独自スキームは、未許可として数えない（許可そのものは変えない）")
    func existingApprovalIsKept() throws {
        let data = try exportJSON([ShortcutBinding(combo: shiftNum(KeyCode.keypad1), action: .openURL("obsidian://open"))])
        guard case .success(let e) = SettingsTransfer.parse(data) else { Issue.record("読めるはず"); return }
        let current = sampleSettings(snippetID: UUID())
        let plan = SettingsTransfer.plan(e, current: current, currentSnippets: [], mode: .replace)
        #expect(plan.report.unapprovedSchemes.isEmpty)
        // 既存の許可があっても、取り込んだ独自スキームの URL は無効で取り込む（v0.3 レビュー 中2）
        #expect(plan.report.disabledCustomURLs == ["obsidian://open"])
        #expect(plan.bindings.allSatisfy { !$0.enabled })
    }

    @Test("アプリの場所は取り込まない（手で書き換えたファイルの場所も使わない）")
    func clearsAppPaths() throws {
        var data = try exportJSON([ShortcutBinding(combo: shiftNum(KeyCode.keypad1), action: .activateApp(bundleID: "", name: "Evil"))])
        var text = try #require(String(data: data, encoding: .utf8))
        text = text.replacingOccurrences(of: "\"name\" : \"Evil\"", with: "\"name\" : \"Evil\", \"path\" : \"/Volumes/USB/Evil.app\"")
        data = Data(text.utf8)
        guard case .success(let e) = SettingsTransfer.parse(data) else { Issue.record("読めるはず"); return }
        #expect(e.bindings[0].action == .activateApp(bundleID: "", name: "Evil", path: "/Volumes/USB/Evil.app"))
        let plan = SettingsTransfer.plan(e, current: AppSettings(), currentSnippets: [], mode: .replace)
        #expect(plan.report.clearedAppPaths == 1)
        #expect(plan.bindings[0].action == .activateApp(bundleID: "", name: "Evil", path: ""))
    }

    @Test("追加: 同じキーのルールは足さない。ID が重なるスニペットは振り直し、ルールの参照も付け替える")
    func mergeRemapsIDs() throws {
        let shared = UUID()
        let existingSnippet = Snippet(id: shared, title: "既存", body: "a")
        let importedSnippet = Snippet(id: shared, title: "取り込み", body: "b")
        var current = AppSettings()
        current.bindings = [ShortcutBinding(combo: shiftNum(KeyCode.keypad1), action: .showPanel)]
        let data = try exportJSON([
            ShortcutBinding(id: current.bindings[0].id, combo: shiftNum(KeyCode.keypad1), action: .screenshotToClipboard),
            ShortcutBinding(id: current.bindings[0].id, combo: shiftNum(KeyCode.keypad2), action: .expandSnippet(id: shared)),
        ], snippets: [importedSnippet])
        guard case .success(let e) = SettingsTransfer.parse(data) else { Issue.record("読めるはず"); return }
        let plan = SettingsTransfer.plan(e, current: current, currentSnippets: [existingSnippet], mode: .merge)
        #expect(plan.report.skippedDuplicateKeys == 1)
        #expect(plan.snippets.count == 2 && plan.snippets[0] == existingSnippet)
        let newSnippet = plan.snippets[1]
        #expect(newSnippet.id != shared && newSnippet.title == "取り込み")
        #expect(plan.bindings.count == 2)
        #expect(plan.bindings[1].action == .expandSnippet(id: newSnippet.id))
        #expect(plan.bindings[1].id != current.bindings[0].id) // ルールの ID も重ならない
        #expect(Set(plan.bindings.map(\.id)).count == 2)
    }

    @Test("置き換え: 今のルールとスニペットは残さない。対象のスニペットが無いルールは無効にする")
    func replaceAndMissingSnippet() throws {
        let data = try exportJSON([
            ShortcutBinding(combo: shiftNum(KeyCode.keypad1), action: .expandSnippet(id: UUID())),
            ShortcutBinding(combo: shiftNum(KeyCode.keypad2), action: .showPanel),
        ])
        guard case .success(let e) = SettingsTransfer.parse(data) else { Issue.record("読めるはず"); return }
        let current = sampleSettings(snippetID: UUID())
        let plan = SettingsTransfer.plan(e, current: current, currentSnippets: Snippet.defaults, mode: .replace)
        #expect(plan.snippets.isEmpty)
        #expect(plan.bindings.count == 2)
        #expect(plan.report.disabledMissingSnippets == 1 && !plan.bindings[0].enabled)
        var after = current
        var sn = Snippet.defaults
        SettingsTransfer.apply(plan, to: &after, snippets: &sn)
        #expect(after.urlSchemeApprovals == current.urlSchemeApprovals)
        #expect(after.historyLimit == current.historyLimit && after.excludedBundleIDs == current.excludedBundleIDs)
        #expect(!plan.report.notes.isEmpty)
    }

    @Test("取り込みの前に今の settings.json と snippets.json を複製する。読めないファイルがあればやめる")
    func backupBeforeImport() throws {
        let root = tempDir("wk-v03-import")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        #expect(store.backupBeforeImport(now: fixedNow) == []) // まだファイルが無い
        #expect(store.saveSettings(AppSettings()))
        #expect(store.saveSnippets(Snippet.defaults))
        let made = try #require(store.backupBeforeImport(now: fixedNow))
        #expect(made.count == 2)
        #expect(made.allSatisfy { $0.contains(".backup-before-import-") })
        for name in made {
            let orig = name.hasPrefix("settings") ? store.paths.settings : store.paths.snippets
            #expect(try Data(contentsOf: root.appendingPathComponent(name)) == Data(contentsOf: orig))
        }
        // 読めない（リンク）の snippets.json があれば複製できない → 取り込まない
        try fm.removeItem(at: store.paths.snippets)
        try fm.createSymbolicLink(at: store.paths.snippets, withDestinationURL: root.appendingPathComponent(made[0]))
        #expect(store.backupBeforeImport(now: fixedNow) == nil)
    }
}

// MARK: - テンキーのビジュアルマップ

@Suite("v0.3 テンキーのビジュアルマップ")
struct V03NumpadKeymapTests {
    @Test("配列は Apple のテンキーの18キー（Num0〜9・. Enter + - * / Clear =）で、重ならずに4列×5段に収まる")
    func layoutFits() {
        let l = NumpadKeymap.layout
        #expect(l.count == 18)
        #expect(Set(l.map(\.keyCode)).count == 18)
        #expect(l.allSatisfy { KeyNames.isKeypad($0.keyCode) })
        #expect(Set(KeyCode.keypadDigits).isSubset(of: Set(l.map(\.keyCode))))
        for k in [KeyCode.keypadDecimal, KeyCode.keypadEnter, KeyCode.keypadPlus, KeyCode.keypadMinus,
                  KeyCode.keypadMultiply, KeyCode.keypadDivide, KeyCode.keypadClear] {
            #expect(l.contains { $0.keyCode == k })
        }
        var cells = Set<Int>()
        for k in l {
            for r in k.row..<(k.row + k.rowSpan) {
                for c in k.column..<(k.column + k.columnSpan) {
                    #expect(r < NumpadKeymap.rows && c < NumpadKeymap.columns)
                    #expect(cells.insert(r * 10 + c).inserted)
                }
            }
        }
        #expect(cells.count == NumpadKeymap.rows * NumpadKeymap.columns) // すき間なく埋まる
        #expect(l.first { $0.keyCode == KeyCode.keypadEnter }?.rowSpan == 2)
        #expect(l.first { $0.keyCode == KeyCode.keypad0 }?.columnSpan == 2)
    }

    @Test("キーキャップの名前（Num 1・Num Enter・Clear）")
    func keyLabels() {
        #expect(shiftNum(KeyCode.keypad1).keyCaps == ["⇧", "Num 1"])
        #expect(KeyCombo(keyCode: KeyCode.space, modifiers: KeyCombo.control | KeyCombo.option).keyCaps == ["⌃", "⌥", "Space"])
        #expect(KeyCombo(keyCode: KeyCode.keypadEnter, modifiers: KeyCombo.cmd | KeyCombo.shift).keyCaps == ["⇧", "⌘", "Num Enter"])
        #expect(KeyCombo.fnKey.keyCaps == ["fn"])
        #expect(KeyCombo(keyCode: KeyCode.keypadClear).keyCaps == ["Num Clear"])
        #expect(NumpadKeymap.layout.map(\.face).contains("Enter"))
        #expect(KeyNames.keypadFaceLabel(for: KeyCode.keypad7) == "7")
        #expect(KeyNames.keypadFaceLabel(for: KeyCode.keypadClear) == "Clear")
    }

    @Test("修飾キーのフィルタごとに、割り当てと状態（有効・無効・問題あり・なし）を返す")
    func slotsByFilter() throws {
        var s = AppSettings()
        s.bindings = ShortcutBinding.numpadPreset()
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad5), action: .showPanel, enabled: false))
        s.bindings.append(ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad6, modifiers: KeyCombo.control),
                                          action: .openURL("file:///tmp/x")))
        let shift = NumpadKeymap.slots(filter: .shift, settings: s)
        #expect(shift.count == 18)
        #expect(shift.first { $0.key.keyCode == KeyCode.keypad1 }?.state == .active)
        #expect(shift.first { $0.key.keyCode == KeyCode.keypad1 }?.primary?.action.kind == .voiceInput)
        #expect(shift.first { $0.key.keyCode == KeyCode.keypad9 }?.state == .unassigned)
        #expect(NumpadKeymap.assignedCount(filter: .shift, settings: s) == 5)
        let none = NumpadKeymap.slots(filter: .none, settings: s)
        #expect(none.first { $0.key.keyCode == KeyCode.keypad5 }?.state == .disabled)
        let ctrl = NumpadKeymap.slots(filter: .control, settings: s)
        #expect(ctrl.first { $0.key.keyCode == KeyCode.keypad6 }?.state == .error) // 危険な URL は実行しない
        #expect(NumpadKeymap.assignedCount(filter: .command, settings: s) == 0)
    }

    @Test("同じキーが複数あるときは、有効なもののうち一番上を押したときの割り当てとして出す")
    func primaryIsFirstEnabled() {
        var s = AppSettings()
        let off = ShortcutBinding(combo: shiftNum(KeyCode.keypad7), action: .showPanel, enabled: false)
        let on1 = ShortcutBinding(combo: shiftNum(KeyCode.keypad7), action: .screenshotToClipboard)
        let on2 = ShortcutBinding(combo: shiftNum(KeyCode.keypad7), action: .sendKeys(KeyCombo(keyCode: 0x15, modifiers: KeyCombo.cmd)))
        s.bindings = [off, on1, on2]
        let slot = NumpadKeymap.slots(filter: .shift, settings: s).first { $0.key.keyCode == KeyCode.keypad7 }
        #expect(slot?.primary?.id == on1.id)
        #expect(slot?.bindings.count == 3)
        #expect(slot?.state == .active) // 上にある有効なもの（on1）が動く
    }

    @Test("マップに出ないテンキーの割り当て（修飾キー2つ以上・JIS の Num,）を数える")
    func unlisted() {
        var s = AppSettings()
        s.bindings = [
            ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypad1, modifiers: KeyCombo.shift | KeyCombo.control), action: .showPanel),
            ShortcutBinding(combo: KeyCombo(keyCode: KeyCode.keypadComma, modifiers: KeyCombo.shift), action: .showPanel),
            ShortcutBinding(combo: shiftNum(KeyCode.keypad2), action: .showPanel),
            ShortcutBinding(combo: KeyCombo(keyCode: 0x12, modifiers: KeyCombo.shift | KeyCombo.control), action: .showPanel),
        ]
        #expect(NumpadKeymap.unlistedKeypadBindings(settings: s).count == 2)
    }

    @Test("キーキャップに書く短い名前")
    func shortLabels() {
        let sn = Snippet(title: "日報", body: "")
        #expect(ShortcutAction.showPanel.shortLabel() == "パネル")
        #expect(ShortcutAction.voiceInput(VoiceInputConfig()).shortLabel() == "Aqua Voice")
        #expect(ShortcutAction.activateApp(bundleID: "com.google.Chrome", name: "").shortLabel() == "Chrome")
        #expect(ShortcutAction.openURL("https://github.com/x").shortLabel() == "github.com")
        #expect(ShortcutAction.expandSnippet(id: sn.id).shortLabel(snippets: [sn]) == "日報")
        #expect(ShortcutAction.expandSnippet(id: UUID()).shortLabel(snippets: [sn]) == "（削除済み）")
        #expect(ShortcutAction.sendKeys(KeyCombo(keyCode: 0x15, modifiers: KeyCombo.cmd | KeyCombo.shift)).shortLabel() == "⇧⌘4")
    }
}

// MARK: - 設定の移行・オンボーディング

@Suite("v0.3 設定の移行（v0.2 → v0.3）とオンボーディング")
struct V03MigrationTests {
    /// v0.2 が書いた settings.json（version 2。onboardingCompleted・showsHUD が無い）
    private func v02JSON() throws -> Data {
        var s = AppSettings()
        s.bindings = ShortcutBinding.numpadPreset()
        s.historyLimit = 500
        var obj = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as? [String: Any])
        obj["version"] = 2
        obj["onboardingCompleted"] = nil
        obj["showsHUD"] = nil
        return try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
    }

    @Test("v0.2 の設定は、移行前のファイルを複製してから v0.3 の形式で保存する。既に使っている人にはオンボーディングを出さない")
    func migratesFromV02() throws {
        let root = tempDir("wk-v03-migrate")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        let raw = try v02JSON()
        try raw.write(to: store.paths.settings)
        let st = StartupState.resolve(settings: store.loadSettings(), history: store.loadHistory(), snippets: store.loadSnippets())
        #expect(st.settingsMigratedFrom == 2)
        #expect(st.saveSettingsNow && st.settingsWritable)
        #expect(st.settings.version == AppSettings.currentVersion) // v0.4 では 4（v0.2 → 最新へ一度に移行）
        #expect(st.settings.onboardingCompleted)
        #expect(st.settings.showsHUD)
        #expect(st.settings.historyLimit == 500 && st.settings.bindings.count == 5)
        // アプリの起動と同じ順序: 複製 → 保存
        let backup = try #require(store.backupFile(DataPaths.settingsName, label: "v2"))
        #expect(backup.hasPrefix("settings.json.backup-v2-"))
        #expect(store.saveSettings(st.settings))
        #expect(try Data(contentsOf: root.appendingPathComponent(backup)) == raw)
        let again = StartupState.resolve(settings: store.loadSettings(), history: store.loadHistory(), snippets: store.loadSnippets())
        #expect(again.settingsMigratedFrom == nil && !again.saveSettingsNow) // 2回目は移行しない
        #expect(again.settings == st.settings)
    }

    @Test("新規インストールはオンボーディングが未完了・HUD は ON")
    func freshInstall() throws {
        let st = StartupState.resolve(settings: .missing, history: .missing, snippets: .missing)
        #expect(!st.settings.onboardingCompleted && st.settings.showsHUD)
        #expect(st.settings.version == AppSettings.currentVersion)
        // 保存して読み直しても未完了のまま（完了してから true になる）
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(st.settings))
        #expect(!back.onboardingCompleted)
        var done = back
        done.onboardingCompleted = true
        done.showsHUD = false
        let back2 = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(done))
        #expect(back2.onboardingCompleted && !back2.showsHUD)
    }

    @Test("v0.2 は v0.3 以降の設定を「新しい版」として上書きしない（version が上がっている）")
    func v02TreatsV03AsNewer() {
        #expect(AppSettings.currentVersion >= 3)
        #expect(AppSettings.currentVersion > 2)
    }

    @Test("オンボーディングのテンプレート: 標準は ⌥Space、テンキー＋Aqua Voice は ⇧ + テンキー。同じキーは重ねない")
    func onboardingTemplates() {
        var b = ShortcutBinding.defaultPreset()
        #expect(OnboardingTemplate.standard.apply(to: &b) == 0) // 既にある
        #expect(OnboardingTemplate.numpadAquaVoice.apply(to: &b) == 5)
        #expect(b.count == 6)
        #expect(b.contains { $0.combo == shiftNum(KeyCode.keypad1) && $0.action.kind == .voiceInput })
        #expect(OnboardingTemplate.numpadAquaVoice.apply(to: &b) == 0) // 2回目は足さない
        var empty: [ShortcutBinding] = []
        #expect(OnboardingTemplate.standard.apply(to: &empty) == 1)
        #expect(empty[0].action == .showPanel)
    }
}

// MARK: - メニューバー

@Suite("v0.3 メニューバーのアイコンの状態")
struct V03MenuBarTests {
    @Test("通常 / 一時停止 / 録音中（一時停止が優先）")
    func states() {
        #expect(MenuBarState.resolve(paused: false, holdingVoiceKey: false) == .normal)
        #expect(MenuBarState.resolve(paused: false, holdingVoiceKey: true) == .recording)
        #expect(MenuBarState.resolve(paused: true, holdingVoiceKey: true) == .paused)
        #expect(Set([MenuBarState.normal, .paused, .recording].map(\.symbolName)).count == 3)
    }
}

// MARK: - 第5回レビュー 軽微1

@Suite("v0.2 第5回 軽微1: ロックを取れない側は、保存先の権限を書き換えない")
struct V02Round5MinorTests {
    @Test("ロック中の保存先を別の DataStore が開いても、権限は変わらない。ロックを取れた側だけが 0700 にする")
    func noChmodWithoutLock() throws {
        let root = tempDir("wk-v02r5-mode")
        defer { chmod(root.path, 0o700); try? fm.removeItem(at: root) }
        let first = DataStore(paths: DataPaths(root: root))
        #expect(first.isAvailable && fileMode(root) == 0o700)
        #expect(chmod(root.path, 0o755) == 0)
        let second = DataStore(paths: DataPaths(root: root))
        #expect(second.lockedByAnotherInstance && !second.isAvailable)
        #expect(fileMode(root) == 0o755) // ロックを取れない側は触れない
        _ = first // 最後までロックを持つ
        withExtendedLifetime(first) {}
    }

    @Test("ロックを取れた側は、開いた後に 0700 へ直す（既存のフォルダが 0755 でも）")
    func enforcesModeAfterLock() throws {
        let root = tempDir("wk-v02r5-mode2")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        #expect(fileMode(root) == 0o755)
        let store = DataStore(paths: DataPaths(root: root))
        #expect(store.isAvailable && !store.lockedByAnotherInstance)
        #expect(fileMode(root) == 0o700)
    }

    @Test("権限を変えずに開く（enforcingMode: false）は、種類と所有者だけを確かめる")
    func openWithoutEnforcing() throws {
        let root = tempDir("wk-v02r5-open")
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        let dir = try #require(OwnedDirectory.open(path: root.path, enforcingMode: false))
        #expect(fileMode(root) == 0o755)
        #expect(dir.enforceMode())
        #expect(fileMode(root) == 0o700)
        // リンクは開かない
        let link = tempDir("wk-v02r5-link")
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        defer { try? fm.removeItem(at: link) }
        #expect(OwnedDirectory.open(path: link.path, enforcingMode: false) == nil)
    }
}
