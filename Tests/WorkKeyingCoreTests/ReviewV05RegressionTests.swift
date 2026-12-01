import CoreGraphics
import Foundation
import Testing
@testable import WorkKeyingCore

// v0.5.0 第1回独立レビュー（重大1・中7・軽微5）の回帰テスト。カーソル・パネルの一部は V05Tests.swift にもある。

// MARK: - 重大1 複数キーの送出の取り消し

@Suite("v0.5 第1回 重大1: 複数キーの送出は、一時停止・ルールの変更・送り先の変更・次の送出で残りを取り消す")
struct ReviewV05SequenceGateTests {
    let rule = UUID()

    @Test("条件がそろっている間は送り続ける")
    func sends() {
        var g = KeySequenceGate()
        let r = g.begin(bindingID: rule, destination: 100)
        #expect(g.check(r, blocked: false, ruleCurrent: true, destination: 100) == .send)
        g.finish(r)
        #expect(g.current == nil)
    }

    @Test("一時停止・素通し・学習の間は残りを送らない")
    func blocked() {
        var g = KeySequenceGate()
        let r = g.begin(bindingID: rule, destination: 100)
        #expect(g.check(r, blocked: true, ruleCurrent: true, destination: 100) == .cancel(.blocked))
    }

    @Test("元のルールが変わった・消えた・無効になったら残りを送らない")
    func ruleChanged() {
        var g = KeySequenceGate()
        let r = g.begin(bindingID: rule, destination: 100)
        #expect(g.check(r, blocked: false, ruleCurrent: false, destination: 100) == .cancel(.ruleChanged))
    }

    @Test("送り先のアプリが変わったら（A → B）残りを送らない。始めたときの送り先が分からない送出も続けない")
    func destinationChanged() {
        var g = KeySequenceGate()
        let r = g.begin(bindingID: rule, destination: 100)
        #expect(g.check(r, blocked: false, ruleCurrent: true, destination: 200) == .cancel(.destinationChanged))
        #expect(g.check(r, blocked: false, ruleCurrent: true, destination: nil) == .cancel(.destinationChanged))
        let unknown = g.begin(bindingID: rule, destination: nil)
        #expect(g.check(unknown, blocked: false, ruleCurrent: true, destination: nil) == .cancel(.destinationChanged))
    }

    @Test("新しい送出を始める・すべて取り消す（登録を外す・一時停止）と、前の送出の残りは送らない（交互に流れない）")
    func superseded() {
        var g = KeySequenceGate()
        let first = g.begin(bindingID: rule, destination: 100)
        let second = g.begin(bindingID: UUID(), destination: 100)
        #expect(g.check(first, blocked: false, ruleCurrent: true, destination: 100) == .cancel(.superseded))
        #expect(g.check(second, blocked: false, ruleCurrent: true, destination: 100) == .send)
        g.cancelAll()
        #expect(g.check(second, blocked: false, ruleCurrent: true, destination: 100) == .cancel(.superseded))
        // 古い送出の finish は新しい送出を消さない
        let third = g.begin(bindingID: rule, destination: 100)
        g.finish(first)
        #expect(g.current == third)
    }

    @Test("A で F13 を送った後、一時停止して B へ切り替えた場合を順に再現すると、F14・F15 は送らない")
    func reviewScenario() {
        var g = KeySequenceGate()
        var sent: [String] = []
        var destination: Int32 = 1 // A
        let run = g.begin(bindingID: rule, destination: destination)
        for (i, key) in ["F13", "F14", "F15"].enumerated() {
            if i == 1 { g.cancelAll(); destination = 2 } // 一時停止（releaseAll）と宛先の切り替え
            guard g.check(run, blocked: false, ruleCurrent: true, destination: destination) == .send else { break }
            sent.append("\(destination)/\(key)")
        }
        #expect(sent == ["1/F13"])
    }

    @Test("取り消しの理由ごとに利用者向けの説明がある")
    func messages() {
        for r in [KeySequenceGate.CancelReason.superseded, .blocked, .ruleChanged, .destinationChanged] {
            #expect(!r.message.isEmpty)
        }
    }
}

// MARK: - 中1 学習送信のセッション

@Suite("v0.5 第1回 中1: 学習送信は始めた編集画面とキーに結び付き、閉じた・変えたら送らない")
struct ReviewV05TeachSessionTests {
    let f13 = KeyCombo(keyCode: 0x69), f14 = KeyCombo(keyCode: 0x6B)

    @Test("取り消されなければ、時刻になったときに一度だけ送る")
    func fires() {
        var t = TeachSession()
        let owner = UUID()
        t.start(owner: owner, combo: f13, now: 0)
        #expect(t.isCounting(owner: owner, combo: f13))
        #expect(t.tick(now: 1, frontIsSelf: false) == .counting(remaining: 2))
        #expect(t.tick(now: 3, frontIsSelf: false) == .fire(f13))
        #expect(t.tick(now: 4, frontIsSelf: false) == .idle)
        #expect(t.owner == nil && t.combo == nil)
    }

    @Test("編集画面（owner）が取り消すと送らない。ほかの編集画面の取り消しでは止まらない")
    func cancelByOwner() {
        var t = TeachSession()
        let owner = UUID()
        t.start(owner: owner, combo: f13, now: 0)
        let other = t.cancel(owner: UUID())
        #expect(!other)
        #expect(t.isRunning)
        let mine = t.cancel(owner: owner)
        #expect(mine)
        #expect(t.tick(now: 5, frontIsSelf: false) == .idle)
    }

    @Test("キーを F13 → F14 に変えた（欄が取り消す）後は、保持していた F13 を送らない")
    func keyChanged() {
        var t = TeachSession()
        let owner = UUID()
        t.start(owner: owner, combo: f13, now: 0)
        #expect(!t.isCounting(owner: owner, combo: f14)) // 表示上も F14 の欄は待っていない
        t.cancel(owner: owner)
        #expect(t.tick(now: 3, frontIsSelf: false) == .idle)
    }

    @Test("時刻になったときに前面が Work Keying のままなら送らない（自分の設定画面へ送らない）")
    func skipsSelf() {
        var t = TeachSession()
        t.start(owner: UUID(), combo: f13, now: 0)
        #expect(t.tick(now: 3, frontIsSelf: true) == .skippedSelf(f13))
        #expect(!t.isRunning)
    }

    @Test("一時停止など（owner を指定しない取り消し）はどの欄の学習も止める")
    func cancelAll() {
        var t = TeachSession()
        t.start(owner: UUID(), combo: f13, now: 0)
        let first = t.cancel()
        let second = t.cancel()
        #expect(first && !second)
    }
}

// MARK: - 中4 合成の修飾キー・左右不明のフラグ

@Suite("v0.5 第1回 中4: 修飾キーの押下・離脱の判定（左右別の状態を優先し、左右不明は変化として扱う）")
struct ReviewV05ModifierTests {
    let option: UInt64 = 0x80000

    @Test("左右のビットがあればその値")
    func exact() {
        #expect(ModifierKeyState.afterFlagsChanged(KeyCode.rightOption, flags: option | 0x40, wasDown: false))
        #expect(!ModifierKeyState.afterFlagsChanged(KeyCode.rightOption, flags: option | 0x20, wasDown: true)) // 左だけ残った
        #expect(!ModifierKeyState.afterFlagsChanged(KeyCode.rightOption, flags: 0, wasDown: true))
    }

    @Test("左右のビットが無い入力: 左右の ⌥ を押して右だけを離すと、右は離した扱い（左の共通ビットで押下と誤らない）")
    func ambiguousSequence() {
        var right = false, left = false
        left = ModifierKeyState.afterFlagsChanged(KeyCode.leftOption, flags: option, wasDown: left)   // 左を押す
        right = ModifierKeyState.afterFlagsChanged(KeyCode.rightOption, flags: option, wasDown: right) // 右を押す
        #expect(left && right)
        right = ModifierKeyState.afterFlagsChanged(KeyCode.rightOption, flags: option, wasDown: right) // 右を離す（⌥ は左で残る）
        #expect(!right && left)
        left = ModifierKeyState.afterFlagsChanged(KeyCode.leftOption, flags: 0, wasDown: left)          // 左を離す
        #expect(!left)
        #expect(ModifierKeyState.reading(KeyCode.rightOption, flags: option) == .ambiguous)
    }

    @Test("取りこぼしの確認: 左右別の物理状態を優先し、フラグは左右のビットで押下を示すか左右不明のときだけ")
    func stillDown() {
        // 物理的に押している
        #expect(ModifierKeyState.stillDown(KeyCode.rightOption, keyStates: [true], flags: [0]))
        // 物理的に離した。フラグは左⌥ だけ（左右のビットあり）→ 右は離した
        #expect(!ModifierKeyState.stillDown(KeyCode.rightOption, keyStates: [false], flags: [option | 0x20]))
        // 左右のビットで右を示す → 押している（物理状態を取れないリマップ）
        #expect(ModifierKeyState.stillDown(KeyCode.rightOption, keyStates: [false], flags: [option | 0x40]))
        // 左右不明 → 解除しない
        #expect(ModifierKeyState.stillDown(KeyCode.rightOption, keyStates: [false], flags: [option]))
        #expect(!ModifierKeyState.stillDown(KeyCode.rightOption, keyStates: [false], flags: [0]))
    }
}

// MARK: - 中5 取り込んだキーの解除

@Suite("v0.5 第1回 中5: 離脱を取りこぼしたキーは、押下の取り込みも一緒に解く")
struct ReviewV05CaptureTests {
    @Test("物理的に離されたキーの取り込みを解くと、次の押下は前面のアプリへ通る（止め続けない）")
    func forget() {
        var c = KeyCaptureState<UInt32>()
        let keypad0 = KeyCode.keypad0
        guard case .captured = c.keyDown(keypad0, enabled: true, match: { keypad0 }) else {
            Issue.record("取り込む")
            return
        }
        // 離脱を取りこぼした。以前は次の押下が「繰り返し」として止められた
        let freed = c.forget { _ in true }
        #expect(freed == [keypad0])
        #expect(c.isEmpty && c.codes.isEmpty)
        if case .swallow = c.keyDown(keypad0, enabled: false, match: { nil }) { Issue.record("止め続けている") }
        // 遅れて届いた本来の離脱は、押下を通していないので止める（v0.5 第2回レビュー 中4 で「通す」から変更）。
        // ただし、この例では次の押下（上の keyDown）が先に届いたので、古い押下の離脱待ちは解けて普通に通す
        if case .released = c.keyUp(keypad0) { Issue.record("取り込みを解いた後の離脱を、取り込んだ押下の離脱として扱った") }
    }

    @Test("まだ押しているキーの取り込みは残す")
    func keepsHeld() {
        var c = KeyCaptureState<UInt32>()
        _ = c.keyDown(1, enabled: true, match: { 1 })
        _ = c.keyDown(2, enabled: true, match: { 2 })
        c.forget { $0 == 1 }
        #expect(c.codes == [2])
    }
}

// MARK: - 中6 Clipy XML の文字コード・入れ子

@Suite("v0.5 第1回 中6: Clipy XML は UTF-8 以外の宣言・規格外の入れ子・繰り返しを読み込まない")
struct ReviewV05ClipyXMLTests {
    func xml(_ body: String, encoding: String? = "UTF-8") -> Data {
        let decl = encoding.map { "<?xml version=\"1.0\" encoding=\"\($0)\"?>\n" } ?? ""
        return Data((decl + "<folders><folder><title>F</title><snippets>\(body)</snippets></folder></folders>").utf8)
    }

    @Test("UTF-8 以外の encoding を宣言した XML は、解析の前に拒否する（文字化けしたまま成功にしない）")
    func encoding() {
        let body = "<snippet><title>挨拶</title><content>こんにちは</content></snippet>"
        #expect(ClipyXML.parse(xml(body, encoding: "ISO-8859-1")) == .failure(.unsupportedEncoding("ISO-8859-1")))
        #expect(ClipyXML.parse(xml(body, encoding: "Shift_JIS")) == .failure(.unsupportedEncoding("Shift_JIS")))
        #expect((try? ClipyXML.parse(xml(body, encoding: "utf-8")).get().snippets.first?.body) == "こんにちは")
        #expect((try? ClipyXML.parse(xml(body, encoding: nil)).get().snippets.first?.body) == "こんにちは")
        #expect(ClipyXML.declaredEncoding(Data("<?xml version='1.0' encoding='UTF-8'?><a/>".utf8)) == "UTF-8")
    }

    @Test("本文の中に要素がある（Alpha <b>Beta</b> Gamma）と、後ろだけを取り込まずにエラーにする")
    func nestedElement() {
        let body = "<snippet><title>t</title><content>Alpha <b>Beta</b> Gamma</content></snippet>"
        #expect(ClipyXML.parse(xml(body)) == .failure(.invalidContent))
        let inTitle = "<snippet><title>a<i>b</i></title><content>c</content></snippet>"
        #expect(ClipyXML.parse(xml(inTitle)) == .failure(.invalidContent))
    }

    @Test("タイトル・本文の繰り返しはエラー。CDATA・エスケープした文字は保つ")
    func duplicatesAndEscapes() {
        #expect(ClipyXML.parse(xml("<snippet><title>a</title><title>b</title><content>c</content></snippet>")) == .failure(.invalidContent))
        #expect(ClipyXML.parse(xml("<snippet><title>a</title><content>1</content><content>2</content></snippet>")) == .failure(.invalidContent))
        let dupFolder = Data("<folders><folder><title>A</title><title>B</title><snippets/></folder></folders>".utf8)
        #expect(ClipyXML.parse(dupFolder) == .failure(.invalidContent))
        let ok = xml("<snippet><title>a &amp; b</title><content><![CDATA[<b>x</b> & y]]></content></snippet>")
        let s = try? ClipyXML.parse(ok).get().snippets.first
        #expect(s?.title == "a & b" && s?.body == "<b>x</b> & y")
    }
}

// MARK: - 中7 書き出しは読み戻せるときだけ

@Suite("v0.5 第1回 中7: スニペットの JSON 書き出しは、同じ内容を読み戻せるときだけ成功する")
struct ReviewV05ExportTests {
    @Test("本文が上限 + 1 バイトの項目があると書き出さず、どの項目かを示す")
    func tooLargeBody() {
        let big = Snippet(title: "大きい本文", body: String(repeating: "a", count: SettingsTransfer.maxSnippetBodyBytes + 1))
        #expect(throws: SnippetTransfer.ParseError.self) {
            _ = try SnippetTransfer.export(folders: [], snippets: [big], appVersion: "0.5.0")
        }
        let problems = SnippetTransfer.exportProblems(folders: [], snippets: [big])
        #expect(problems.count == 1 && problems[0].contains("大きい本文") && problems[0].contains("本文"))
        if case .notRestorable(let items)? = captured(big) {
            #expect(items == problems)
        } else {
            Issue.record("読み戻せない項目として失敗させる")
        }
    }

    private func captured(_ s: Snippet) -> SnippetTransfer.ParseError? {
        do { _ = try SnippetTransfer.export(folders: [], snippets: [s], appVersion: "x"); return nil } catch let e as SnippetTransfer.ParseError { return e } catch { return nil }
    }

    @Test("長すぎるタイトル・キーワード・タグ（読み込みで短くなるもの）も書き出さない")
    func truncatedFields() {
        let longTitle = Snippet(title: String(repeating: "t", count: SettingsTransfer.maxTitleLength + 1), body: "b")
        let longKeyword = Snippet(title: "k", body: "b", keyword: String(repeating: "k", count: SettingsTransfer.maxKeywordLength + 1))
        let manyTags = Snippet(title: "g", body: "b", tags: (0...SettingsTransfer.maxTags).map { "tag\($0)" })
        for s in [longTitle, longKeyword, manyTags] {
            #expect(!SnippetTransfer.problems(of: s).isEmpty)
            #expect(captured(s) != nil)
        }
    }

    @Test("上限の中なら書き出して、そのまま読み戻せる（上限ちょうどの本文も）")
    func withinLimits() throws {
        let edge = Snippet(title: "ちょうど", body: String(repeating: "a", count: SettingsTransfer.maxSnippetBodyBytes - 2))
        #expect(SnippetTransfer.problems(of: edge).isEmpty)
        let data = try SnippetTransfer.export(folders: SnippetFolder.defaults, snippets: [edge], appVersion: "0.5.0")
        let back = try SnippetTransfer.parse(data).get()
        #expect(back.snippets == [edge] && back.skippedTooLarge == 0)
    }

    @Test("空の名前のフォルダ（読み込みで名前が補われる）は書き出さない")
    func emptyFolderTitle() {
        #expect(!SnippetTransfer.exportProblems(folders: [SnippetFolder(title: "")], snippets: []).isEmpty)
    }
}

// MARK: - 軽微1〜3

@Suite("v0.5 第1回 軽微1〜3: フォルダ名の連番・削除済みフォルダの重複判定・ルール追加の初期値")
struct ReviewV05MinorTests {
    @Test("軽微1: 60 文字の同じ名前を 2 回作っても、番号の分だけ短くして別の名前になる")
    func longDuplicateTitle() {
        var f: [SnippetFolder] = []
        let long = String(repeating: "あ", count: SnippetLibrary.maxFolderTitleLength)
        let a = SnippetLibrary.addFolder(long, to: &f)
        let b = SnippetLibrary.addFolder(long, to: &f)
        let c = SnippetLibrary.addFolder(long, to: &f)
        #expect(a?.title == long)
        #expect(b?.title.hasSuffix(" 2") == true && b?.title.count == SnippetLibrary.maxFolderTitleLength)
        #expect(c?.title.hasSuffix(" 3") == true)
        #expect(Set(f.map { PanelSearch.normalize($0.title) }).count == 3)
        // 名前の変更でも同じ
        var g = [SnippetFolder(title: long), SnippetFolder(title: "x")]
        let renamed = SnippetLibrary.renameFolder(g[1].id, to: long, in: &g)
        #expect(renamed)
        #expect(g[1].title != g[0].title && g[1].title.count <= SnippetLibrary.maxFolderTitleLength)
    }

    @Test("軽微2: 削除済みのフォルダを指す既存の項目と、未分類で取り込む同じ内容の項目は重複として足さない")
    func deletedFolderDuplicate() {
        let existing = Snippet(title: "挨拶", body: "こんにちは", folderID: UUID()) // 削除済みのフォルダ → 未分類
        let parsed = SnippetTransfer.Parsed(source: .workKeying, folders: [], snippets: [Snippet(title: "挨拶", body: "こんにちは")], skippedTooLarge: 0)
        let plan = SnippetTransfer.plan(parsed, currentFolders: SnippetFolder.defaults, currentSnippets: [existing])
        #expect(plan.report.addedSnippets == 0 && plan.report.skippedDuplicates == 1)
        #expect(SnippetLibrary.effectiveFolderID(existing.folderID, folders: SnippetFolder.defaults) == nil)
        #expect(SnippetLibrary.effectiveFolderID(SnippetFolder.promptsID, folders: SnippetFolder.defaults) == SnippetFolder.promptsID)
    }

    @Test("軽微3: 「ルールを追加 › スニペットフォルダを開く」は最初のフォルダ。フォルダが無ければ未選択（パネルを開くに置き換えない）")
    func defaultOpenFolderAction() {
        #expect(ShortcutAction.Kind.openSnippetFolder.defaultAction(snippets: [], folders: SnippetFolder.defaults)
                == .openSnippetFolder(id: SnippetFolder.phrasesID))
        let none = ShortcutAction.Kind.openSnippetFolder.defaultAction(snippets: [], folders: [])
        #expect(none == .openSnippetFolder(id: ShortcutAction.unselectedFolderID))
        #expect(none.kind == .openSnippetFolder)
        // 未選択のままでは実行しない（保存前にエラーを表示）
        var s = AppSettings(bindings: [])
        s.snippetFolders = []
        let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x6A), action: none)
        s.bindings = [b]
        #expect(!ShortcutValidator.isRunnable(b, in: s))
    }
}
