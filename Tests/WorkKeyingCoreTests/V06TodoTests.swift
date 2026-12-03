import Darwin
import Foundation
import Testing
@testable import WorkKeyingCore

// v0.6.0: ToDo トグルパネル（ToDo のモデル・Markdown のチェックリストの非破壊の読み書き・ファイルの安全な読み書き・
// toggleTodo の保存形式・設定の互換性・キー操作）。

private let fm = FileManager.default

private func v06TempDir(_ name: String) -> URL {
    let u = fm.temporaryDirectory.appendingPathComponent("wk-v06-\(name)-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: u, withIntermediateDirectories: true)
    return u
}

private func md(_ s: String) -> MarkdownChecklist { MarkdownChecklist(text: s) }

/// 2 つの文字列の、違う行の番号（LF で分けた行）
private func changedLines(_ a: String, _ b: String) -> [Int] {
    let x = MarkdownChecklist.splitLines(a), y = MarkdownChecklist.splitLines(b)
    return (0..<max(x.count, y.count)).filter { i in (i < x.count ? x[i] : nil) != (i < y.count ? y[i] : nil) }
}

// MARK: - 本文の整え方・ローカルの一覧

@Suite("v0.6.0 ToDo: 本文の整え方とローカルの一覧の操作")
struct V06TodoListTests {
    @Test("本文は 1 行に整える（改行・タブは空白、制御文字は除く、前後の空白を落とす、空なら nil、上限で切る）")
    func normalize() {
        #expect(TodoText.normalize("  買い物\nに行く\t ") == "買い物 に行く")
        #expect(TodoText.normalize("a\r\nb\u{2028}c") == "a  b c")
        #expect(TodoText.normalize("x\u{0}y\u{7}z\u{7F}") == "xyz")
        #expect(TodoText.normalize("   \n\t ") == nil)
        #expect(TodoText.normalize("") == nil)
        let long = String(repeating: "あ", count: TodoLimits.maxTitleLength + 50)
        #expect(TodoText.normalize(long)?.count == TodoLimits.maxTitleLength)
    }

    @Test("追加は未完了の最後（完了済みより前）。完了にすると完了済みの先頭へ、戻すと未完了の最後へ")
    func addAndDone() {
        var l = TodoList()
        #expect(l.apply(.add("A")) == .applied(changed: true))
        l.apply(.add("B"))
        l.apply(.add("C"))
        let a = l.items[0].id, b = l.items[1].id
        #expect(l.apply(.setDone(a, true), now: Date(timeIntervalSince1970: 100)) == .applied(changed: true))
        #expect(l.items.map(\.title) == ["B", "C", "A"])
        #expect(l.items[2].completedAt == Date(timeIntervalSince1970: 100))
        l.apply(.setDone(b, true))
        #expect(l.items.map(\.title) == ["C", "B", "A"]) // 最近完了したものが上
        l.apply(.add("D"))
        #expect(l.items.map(\.title) == ["C", "D", "B", "A"])
        #expect(l.openCount == 2 && l.openItems.map(\.title) == ["C", "D"] && l.completedItems.map(\.title) == ["B", "A"])
        // 同じ状態への指定は何もしない（反転ではない）
        #expect(l.apply(.setDone(b, true)) == .applied(changed: false))
        l.apply(.setDone(a, false))
        #expect(l.items.map(\.title) == ["C", "D", "A", "B"])
        #expect(l.items[2].completedAt == nil)
    }

    @Test("編集・削除・見つからない・空の本文")
    func renameRemove() {
        var l = TodoList()
        l.apply(.add("A"))
        let id = l.items[0].id
        #expect(l.apply(.rename(id, "  A2\n ")) == .applied(changed: true))
        #expect(l.items[0].title == "A2")
        #expect(l.apply(.rename(id, "A2")) == .applied(changed: false))
        #expect(l.apply(.rename(id, "   ")) == .invalid)
        #expect(l.apply(.add(" \n ")) == .invalid)
        #expect(l.apply(.remove(UUID())) == .notFound)
        #expect(l.apply(.setDone(UUID(), true)) == .notFound)
        #expect(l.apply(.remove(id)) == .applied(changed: true))
        #expect(l.items.isEmpty)
    }

    @Test("並べ替えは未完了の位置だけを入れ替え、完了済みの位置は変えない。並びが合わなければ notFound")
    func reorder() {
        var l = TodoList()
        for t in ["A", "B", "C", "D"] { l.apply(.add(t)) }
        let ids = l.items.map(\.id)
        l.apply(.setDone(ids[1], true)) // B を完了
        let open = l.openItems.map(\.id) // A C D
        #expect(l.apply(.reorderOpen([open[2], open[0], open[1]])) == .applied(changed: true))
        #expect(l.items.map(\.title) == ["D", "A", "C", "B"])
        #expect(l.apply(.reorderOpen([open[0]])) == .notFound) // 足りない
        #expect(l.apply(.reorderOpen([open[0], open[0], open[1]])) == .notFound) // 重複
        #expect(l.apply(.reorderOpen([open[0], open[1], ids[1]])) == .notFound) // 完了済みを含む
        #expect(l.apply(.reorderOpen(l.openItems.map(\.id))) == .applied(changed: false))
    }

    @Test("上下の移動と onMove（ドラッグ）の計算")
    func reorderMath() {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        #expect(TodoReorder.moved([a, b, c], id: b, by: -1) == [b, a, c])
        #expect(TodoReorder.moved([a, b, c], id: b, by: 1) == [a, c, b])
        #expect(TodoReorder.moved([a, b, c], id: a, by: -1) == nil)
        #expect(TodoReorder.moved([a, b, c], id: c, by: 1) == nil)
        #expect(TodoReorder.moved([a, b, c], id: d, by: 1) == nil)
        // SwiftUI の onMove と同じ規則（toOffset は移動前の並びでの挿入位置）
        #expect(TodoReorder.moved([a, b, c, d], fromOffsets: IndexSet(integer: 0), toOffset: 4) == [b, c, d, a])
        #expect(TodoReorder.moved([a, b, c, d], fromOffsets: IndexSet(integer: 3), toOffset: 0) == [d, a, b, c])
        #expect(TodoReorder.moved([a, b, c, d], fromOffsets: IndexSet(integer: 1), toOffset: 3) == [a, c, b, d])
        #expect(TodoReorder.moved([a, b, c, d], fromOffsets: IndexSet([0, 2]), toOffset: 4) == [b, d, a, c])
        #expect(TodoReorder.moved([a, b], fromOffsets: IndexSet(integer: 5), toOffset: 0) == [a, b])
    }

    @Test("完了済みを整理・件数の上限")
    func clearAndLimit() {
        var l = TodoList()
        for t in ["A", "B", "C"] { l.apply(.add(t)) }
        l.apply(.setDone(l.items[0].id, true))
        l.apply(.setDone(l.items[0].id, true))
        #expect(l.apply(.clearCompleted) == .applied(changed: true))
        #expect(l.items.map(\.title) == ["C"])
        #expect(l.apply(.clearCompleted) == .applied(changed: false))
        var full = TodoList(items: (0..<TodoLimits.maxItems).map { TodoItem(title: "t\($0)") })
        #expect(full.apply(.add("x")) == .full)
    }

    @Test("保存形式: 往復・版の無いファイルは 1・読み込み後の整え（ID の重複・空の本文・完了日時）")
    func codable() throws {
        var l = TodoList()
        l.apply(.add("A"))
        l.apply(.add("B"))
        l.apply(.setDone(l.items[0].id, true))
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let back = try dec.decode(TodoList.self, from: enc.encode(l))
        #expect(back.items.map(\.title) == l.items.map(\.title) && back.items.map(\.done) == l.items.map(\.done))
        #expect(back.version == TodoList.currentVersion)
        let noVersion = try dec.decode(TodoList.self, from: Data(#"{"items":[]}"#.utf8))
        #expect(noVersion.version == 1 && noVersion.items.isEmpty)
        let id = UUID()
        let dirty = TodoList(items: [TodoItem(id: id, title: "x"), TodoItem(id: id, title: "y"), TodoItem(title: " \n "),
                                     TodoItem(title: "z", done: false, completedAt: Date())])
        let s = dirty.sanitized()
        #expect(s.items.map(\.title) == ["x", "y", "z"])
        #expect(Set(s.items.map(\.id)).count == 3)
        #expect(s.items[2].completedAt == nil)
    }

    @Test("DataStore: todos.json は 0600 で保存し、読めないファイルは unreadable（上書きしない）")
    func dataStore() throws {
        let root = v06TempDir("store")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        guard case .missing = store.loadTodos() else { Issue.record("missing のはず"); return }
        var l = TodoList()
        l.apply(.add("牛乳を買う"))
        #expect(store.saveTodos(l))
        #expect(store.loadTodos().value?.items.map(\.title) == ["牛乳を買う"])
        let attrs = try fm.attributesOfItem(atPath: store.paths.todos.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        // 一時ファイルが残らない（原子保存）
        #expect(try fm.contentsOfDirectory(atPath: root.path).filter { $0.hasSuffix(".tmp") }.isEmpty)
        try Data("{ broken".utf8).write(to: store.paths.todos)
        guard case .unreadable = store.loadTodos() else { Issue.record("unreadable のはず"); return }
    }
}

// MARK: - Markdown の非破壊の読み書き

@Suite("v0.6.0 ToDo: Markdown のチェックリスト（非破壊）")
struct V06MarkdownTests {
    static let sample = """
    ---
    title: 今日
    tags: [daily]
    - [ ] 前付けの中は ToDo ではない
    ---
    # 2026-12-02

    メモ: 午前は集中する。\u{20}\u{20}
    - [ ] 週次レポート
    - [x] 請求書を送る
      - [ ] 子のタスク
        続きの文
    * [X] 大文字の X
    + [ ]  空白 2 つ
    1. [ ] 番号付き
    - [/] 標準でない印
    - [ ]abc
    - [ ]

    ```markdown
    - [ ] コードの中
    ```
    ~~~
    - [x] これも
    ~~~

    ## 別の節
    最後の行（改行なし）
    """

    @Test("読み込んで書き戻すと 1 バイトも変わらない（LF・CRLF・混在・BOM・最後の改行の有無・空のファイル）")
    func roundTrip() {
        let crlf = Self.sample.replacingOccurrences(of: "\n", with: "\r\n")
        var mixed = Self.sample
        mixed = mixed.replacingOccurrences(of: "週次レポート\n", with: "週次レポート\r\n")
        for text in [Self.sample, Self.sample + "\n", crlf, mixed, "", "\n", "\n\n", "- [ ] a", "\r\n", "  \t\n"] {
            let data = Data(text.utf8)
            #expect(MarkdownChecklist.decode(data)?.encoded() == data)
            var bom = Data([0xEF, 0xBB, 0xBF])
            bom.append(data)
            let d = MarkdownChecklist.decode(bom)
            #expect(d?.hasBOM == true && d?.encoded() == bom)
        }
    }

    @Test("チェックボックスの行だけを拾う（前付け・コードブロック・標準でない印・] の直後に空白の無い行は除く）")
    func detect() {
        let titles = md(Self.sample).tasks().map(\.title)
        #expect(titles == ["週次レポート", "請求書を送る", "子のタスク", "大文字の X", "空白 2 つ", "番号付き", ""])
        let checked = md(Self.sample).tasks().map(\.checked)
        #expect(checked == [false, true, false, true, false, false, false])
        #expect(md(Self.sample).openCount == 5)
        // CRLF の行も同じ
        #expect(md(Self.sample.replacingOccurrences(of: "\n", with: "\r\n")).tasks().map(\.title) == titles)
        // 閉じていないコードブロックの後は拾わない
        #expect(md("```\n- [ ] a\n").tasks().isEmpty)
        // 長い囲みは同じ長さ以上で閉じる
        #expect(md("````\n```\n- [ ] in\n````\n- [ ] out\n").tasks().map(\.title) == ["out"])
        // 先頭以外の --- は前付けではない
        #expect(md("# t\n---\n- [ ] a\n---\n").tasks().map(\.title) == ["a"])
    }

    @Test("UTF-8 として正しくない・NUL を含むデータは読まない")
    func invalidEncoding() {
        #expect(MarkdownChecklist.decode(Data([0x2D, 0x20, 0xFF, 0xFE])) == nil)
        #expect(MarkdownChecklist.decode(Data([0xC3])) == nil) // 途中で切れた文字
        #expect(MarkdownChecklist.decode(Data("- [ ] a\u{0}b".utf8)) == nil)
        #expect(MarkdownChecklist.decode(Data("日本語 OK".utf8)) != nil)
    }

    @Test("完了の切り替え・編集はその 1 行だけを変える（字下げ・印・空白・行末の CR は保つ）")
    func toggleRename() {
        let crlf = Self.sample.replacingOccurrences(of: "\n", with: "\r\n")
        for text in [Self.sample, crlf] {
            var d = md(text)
            let items = d.items()
            let child = items.first { $0.title == "子のタスク" }!
            #expect(d.apply(.setDone(child.id, true)) == .applied(changed: true))
            #expect(changedLines(text, d.text) == [10])
            #expect(d.lines[10] == "  - [x] 子のタスク" + (text == crlf ? "\r" : ""))
            let spaced = items.first { $0.title == "空白 2 つ" }!
            d.apply(.rename(spaced.id, "名前を変えた"))
            #expect(d.lines[13].hasPrefix("+ [ ]  名前を変えた")) // ] の後の空白 2 つはそのまま
            #expect(changedLines(text, d.text) == [10, 13])
            // 大文字の X を外して付け直すと x になる（標準の形）
            let upper = items.first { $0.title == "大文字の X" }!
            d.apply(.setDone(upper.id, false))
            #expect(d.lines[12].hasPrefix("* [ ] 大文字の X"))
            // 本文の無いチェックボックスに本文を入れると、] の後に空白を 1 つ入れる
            let empty = items.first { $0.title == "" }!
            d.apply(.rename(empty.id, "後から書いた"))
            #expect(d.lines[17].hasPrefix("- [ ] 後から書いた"))
            // ほかの行（見出し・メモ・行末の 2 つの空白・コード・最後の行）は変わらない
            #expect(Set(changedLines(text, d.text)) == [10, 12, 13, 17])
        }
    }

    @Test("ID は本文と出現順で決まる。完了の切り替え・関係ない行の追加では変わらない。同じ本文も区別する")
    func ids() {
        let a = md("- [ ] A\n- [ ] B\n- [ ] A\n")
        let ids = a.items().map(\.id)
        #expect(Set(ids).count == 3)
        var b = a
        b.apply(.setDone(ids[0], true))
        #expect(b.items().map(\.id) == ids)
        let c = md("# 見出し\n\nメモ\n- [x] A\n- [ ] B\n\n- [ ] A\n")
        #expect(c.items().map(\.id) == ids)
        #expect(TodoID.markdown(text: "A", occurrence: 0) == ids[0])
        #expect(TodoID.markdown(text: "A", occurrence: 1) == ids[2])
    }

    @Test("追加: 最後の未完了の項目（の子・続きの行）の後へ、同じ字下げ・印で足す。番号付きは次の番号")
    func addAfterLastOpen() {
        var d = md(Self.sample)
        d.apply(.add("新しいタスク"))
        // 最後の未完了は本文の無い「- [ ]」（17 行目）。その後ろの空行の前へ
        #expect(d.lines[18] == "- [ ] 新しいタスク")
        #expect(changedLines(Self.sample, d.text).first == 18)
        var nested = md("# T\n- [ ] A\n  - [ ] A1\n    続き\n- [x] done\n\nメモ\n")
        nested.apply(.add("B"))
        #expect(nested.text == "# T\n- [ ] A\n  - [ ] A1\n    続き\n- [ ] B\n- [x] done\n\nメモ\n")
        var ordered = md("1. [ ] a\n2. [ ] b\n")
        ordered.apply(.add("c"))
        #expect(ordered.text == "1. [ ] a\n2. [ ] b\n3. [ ] c\n")
        var star = md("* [ ] a\n")
        star.apply(.add("b"))
        #expect(star.text == "* [ ] a\n* [ ] b\n")
        // 未完了が無ければ最後の項目の後へ（ほかの節より前）
        var allDone = md("- [x] a\n\n## メモ\n本文\n")
        allDone.apply(.add("b"))
        #expect(allDone.text == "- [x] a\n- [ ] b\n\n## メモ\n本文\n")
        // 改行で終わらないファイルの最後の項目の後
        var noNL = md("- [ ] a")
        noNL.apply(.add("b"))
        #expect(noNL.text == "- [ ] a\n- [ ] b\n")
        // CRLF のファイルは足す行も CRLF
        var crlf = md("- [ ] a\r\n- [ ] b\r\n")
        crlf.apply(.add("c"))
        #expect(crlf.text == "- [ ] a\r\n- [ ] b\r\n- [ ] c\r\n")
    }

    @Test("追加: 項目が無いファイルは末尾へ（文章の直後なら空行を挟む。見出しの直後・空のファイルはそのまま）")
    func addWithoutTasks() {
        var empty = md("")
        empty.apply(.add("a"))
        #expect(empty.text == "- [ ] a\n")
        var heading = md("# 今日\n")
        heading.apply(.add("a"))
        #expect(heading.text == "# 今日\n- [ ] a\n")
        var para = md("# 今日\n\nメモ\n\n\n")
        para.apply(.add("a"))
        #expect(para.text == "# 今日\n\nメモ\n\n- [ ] a\n\n\n")
        var noNL = md("メモ")
        noNL.apply(.add("a"))
        #expect(noNL.text == "メモ\n\n- [ ] a\n")
        var code = md("```\n- [ ] x\n```\n")
        code.apply(.add("a"))
        #expect(code.text == "```\n- [ ] x\n```\n\n- [ ] a\n")
    }

    @Test("削除・完了済みの整理は、その行だけを消す（ほかの行・コードの中は残す）")
    func removeAndClear() {
        var d = md(Self.sample)
        let before = md(Self.sample).tasks()
        #expect(d.apply(.clearCompleted) == .applied(changed: true))
        #expect(d.tasks().allSatisfy { !$0.checked })
        #expect(MarkdownChecklist.splitLines(d.text).count == MarkdownChecklist.splitLines(Self.sample).count - 2)
        #expect(d.text.contains("- [x] これも")) // コードの中は消さない
        #expect(d.text.contains("メモ: 午前は集中する。  "))
        #expect(d.apply(.clearCompleted) == .applied(changed: false))
        var r = md(Self.sample)
        let target = r.items().first { $0.title == "週次レポート" }!
        r.apply(.remove(target.id))
        #expect(!r.text.contains("週次レポート"))
        #expect(r.tasks().count == before.count - 1)
        #expect(r.apply(.remove(target.id)) == .notFound)
    }

    @Test("並べ替え: 未完了の行どうしの中身を入れ替え、完了済み・ほかの行の位置は変えない")
    func reorder() {
        let text = "# T\n- [ ] A\nメモ\n- [x] B\n- [ ] C\n- [ ] D\n"
        var d = md(text)
        let open = d.items().filter { !$0.done }.map(\.id) // A C D
        #expect(d.apply(.reorderOpen([open[2], open[0], open[1]])) == .applied(changed: true))
        #expect(d.text == "# T\n- [ ] D\nメモ\n- [x] B\n- [ ] A\n- [ ] C\n")
        #expect(d.apply(.reorderOpen([open[0]])) == .notFound)
    }

    @Test("件数の上限・空の本文")
    func limits() {
        var big = md(String(repeating: "- [ ] t\n", count: TodoLimits.maxItems))
        #expect(big.apply(.add("x")) == .full)
        var d = md("- [ ] a\n")
        #expect(d.apply(.add("  ")) == .invalid)
        #expect(d.apply(.rename(d.items()[0].id, "\n")) == .invalid)
    }
}

// MARK: - ファイルの安全な読み書き

@Suite("v0.6.0 ToDo: .md ファイルの安全な読み書き（リンク・大きさ・文字コード・原子保存・同時の書き換え）")
struct V06MarkdownFileTests {
    @Test("場所の検証: 絶対パス・拡張子 .md / .markdown だけ")
    func paths() {
        #expect(TodoMarkdownFile.validatePath("/a/b.md") == nil)
        #expect(TodoMarkdownFile.validatePath("/a/b.MARKDOWN") == nil)
        #expect(TodoMarkdownFile.validatePath("a/b.md") == .invalidPath)
        #expect(TodoMarkdownFile.validatePath("/a/b.txt") == .invalidPath)
        #expect(TodoMarkdownFile.validatePath("/a/b") == .invalidPath)
        #expect(TodoMarkdownFile.validatePath("/a/b\0.md") == .invalidPath)
    }

    @Test("読み込み: 無い・リンク・フォルダ・大きすぎる・UTF-8 でない・NUL は読まない")
    func readGuards() throws {
        let dir = v06TempDir("read")
        defer { try? fm.removeItem(at: dir) }
        let real = dir.appendingPathComponent("real.md")
        try Data("- [ ] a\n".utf8).write(to: real)
        #expect(TodoMarkdownFile.read(path: dir.appendingPathComponent("none.md").path).failure == .missing)
        let link = dir.appendingPathComponent("link.md")
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(TodoMarkdownFile.read(path: link.path).failure == .symlink)
        let folder = dir.appendingPathComponent("folder.md")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(TodoMarkdownFile.read(path: folder.path).failure == .notRegularFile)
        let big = dir.appendingPathComponent("big.md")
        try Data(repeating: 0x61, count: TodoLimits.maxMarkdownBytes + 1).write(to: big)
        #expect(TodoMarkdownFile.read(path: big.path).failure == .tooLarge)
        let exact = dir.appendingPathComponent("exact.md")
        try Data(repeating: 0x61, count: TodoLimits.maxMarkdownBytes).write(to: exact)
        #expect(TodoMarkdownFile.read(path: exact.path).failure == nil)
        let bad = dir.appendingPathComponent("bad.md")
        try Data([0x2D, 0x20, 0xFF]).write(to: bad)
        #expect(TodoMarkdownFile.read(path: bad.path).failure == .invalidEncoding)
        let nul = dir.appendingPathComponent("nul.md")
        try Data([0x61, 0x00, 0x62]).write(to: nul)
        #expect(TodoMarkdownFile.read(path: nul.path).failure == .invalidEncoding)
        // 小さな上限でも同じ（読みながら大きくなった場合も上限 + 1 バイトまでしか読まない）
        #expect(TodoMarkdownFile.read(path: real.path, maxBytes: 3).failure == .tooLarge)
        guard case .success(let (doc, _)) = TodoMarkdownFile.read(path: real.path) else { Issue.record("読めるはず"); return }
        #expect(doc.items().map(\.title) == ["a"])
    }

    @Test("書き込み: 原子保存（一時ファイルを残さない）・権限は元のまま・ほかの行は変えない")
    func writeAtomically() throws {
        let dir = v06TempDir("write")
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("today.md")
        let original = "# 今日\n\nメモ\n- [ ] A\n- [ ] B\n\n## 振り返り\n"
        try Data(original.utf8).write(to: file)
        chmod(file.path, 0o640)
        guard case .success(let (doc0, _)) = TodoMarkdownFile.read(path: file.path) else { Issue.record("読めるはず"); return }
        let b = doc0.items()[1].id
        guard case .success(let (doc, r)) = TodoMarkdownFile.update(path: file.path, .setDone(b, true)) else {
            Issue.record("書けるはず")
            return
        }
        #expect(r == .applied(changed: true))
        let written = try String(contentsOf: file, encoding: .utf8)
        #expect(written == "# 今日\n\nメモ\n- [ ] A\n- [x] B\n\n## 振り返り\n")
        #expect(doc.text == written)
        let mode = try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o640)
        #expect(try fm.contentsOfDirectory(atPath: dir.path) == ["today.md"])
    }

    @Test("書く直前に外部で変わっていたら書かない（changedConcurrently）。update は読み直して当て直す")
    func concurrentChange() throws {
        let dir = v06TempDir("conc")
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("t.md")
        try Data("- [ ] A\n".utf8).write(to: file)
        guard case .success(let (doc, snap)) = TodoMarkdownFile.read(path: file.path) else { Issue.record("読めるはず"); return }
        // 外部のアプリ（Obsidian・AI）が書き換えた
        try Data("- [ ] A\n- [ ] 外部で足した\n".utf8).write(to: file)
        var mine = doc
        mine.apply(.add("自分の追加"))
        #expect(TodoMarkdownFile.write(mine, path: file.path, expected: snap).failure == .changedConcurrently)
        #expect(try String(contentsOf: file, encoding: .utf8) == "- [ ] A\n- [ ] 外部で足した\n")
        // update は最新を読んでから当てるので、外部の変更を消さない
        guard case .success = TodoMarkdownFile.update(path: file.path, .add("自分の追加")) else { Issue.record("書けるはず"); return }
        #expect(try String(contentsOf: file, encoding: .utf8) == "- [ ] A\n- [ ] 外部で足した\n- [ ] 自分の追加\n")
        #expect(try fm.contentsOfDirectory(atPath: dir.path) == ["t.md"])
    }

    @Test("書く直前にリンクへ差し替えられていたら書かない（リンク先も変えない）")
    func swappedToSymlink() throws {
        let dir = v06TempDir("swap")
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("t.md")
        let victim = dir.appendingPathComponent("victim.md")
        try Data("- [ ] A\n".utf8).write(to: file)
        try Data("大事なファイル\n".utf8).write(to: victim)
        guard case .success(let (doc, snap)) = TodoMarkdownFile.read(path: file.path) else { Issue.record("読めるはず"); return }
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: victim)
        var mine = doc
        mine.apply(.add("x"))
        #expect(TodoMarkdownFile.write(mine, path: file.path, expected: snap).failure == .symlink)
        #expect(try String(contentsOf: victim, encoding: .utf8) == "大事なファイル\n")
        #expect(TodoMarkdownFile.update(path: file.path, .add("x")).failure == .symlink)
    }

    @Test("変えない操作（すでにその状態・見つからない）は書かない（更新日時が変わらない）")
    func noWriteWhenUnchanged() throws {
        let dir = v06TempDir("nowrite")
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("t.md")
        try Data("- [x] A\n".utf8).write(to: file)
        let past = Date(timeIntervalSince1970: 1_700_000_000)
        try fm.setAttributes([.modificationDate: past], ofItemAtPath: file.path)
        let id = TodoID.markdown(text: "A", occurrence: 0)
        guard case .success(let (_, r1)) = TodoMarkdownFile.update(path: file.path, .setDone(id, true)) else { Issue.record(""); return }
        #expect(r1 == .applied(changed: false))
        guard case .success(let (_, r2)) = TodoMarkdownFile.update(path: file.path, .remove(UUID())) else { Issue.record(""); return }
        #expect(r2 == .notFound)
        #expect((try fm.attributesOfItem(atPath: file.path)[.modificationDate] as? Date) == past)
    }

    @Test("新規作成は既にあるファイルを上書きしない。リンクの先には作らない")
    func create() throws {
        let dir = v06TempDir("create")
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("new.md")
        #expect(TodoMarkdownFile.createIfMissing(path: file.path).failure == nil)
        #expect(try String(contentsOf: file, encoding: .utf8) == "# ToDo\n\n")
        try Data("既存\n".utf8).write(to: file)
        #expect(TodoMarkdownFile.createIfMissing(path: file.path).failure == nil)
        #expect(try String(contentsOf: file, encoding: .utf8) == "既存\n")
        let target = dir.appendingPathComponent("target.md")
        let link = dir.appendingPathComponent("link.md")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(TodoMarkdownFile.createIfMissing(path: link.path).failure == .symlink)
        #expect(!fm.fileExists(atPath: target.path))
        #expect(TodoMarkdownFile.createIfMissing(path: dir.appendingPathComponent("x.txt").path).failure == .invalidPath)
    }

    @Test("エラーの文言はどれも空でない")
    func messages() {
        let all: [MarkdownFileError] = [.invalidPath, .missing, .symlink, .notRegularFile, .notOwned, .tooLarge, .invalidEncoding,
                                        .changedConcurrently, .io(EACCES)]
        #expect(all.allSatisfy { !$0.message.isEmpty })
        #expect(MarkdownFileError.tooLarge.message.contains("1 MiB"))
    }
}

private extension Result {
    var failure: Failure? { if case .failure(let e) = self { return e } else { return nil } }
}

// MARK: - toggleTodo・設定の互換性

@Suite("v0.6.0 ToDo: toggleTodo の保存形式・設定と書き出しの互換性")
struct V06CompatTests {
    @Test("toggleTodo は {\"toggleTodo\":{}} で往復する。種類・ラベル・アイコン・初期値")
    func codable() throws {
        let json = String(data: try JSONEncoder().encode(ShortcutAction.toggleTodo), encoding: .utf8)
        #expect(json == #"{"toggleTodo":{}}"#)
        #expect(try JSONDecoder().decode(ShortcutAction.self, from: Data(#"{"toggleTodo":{}}"#.utf8)) == .toggleTodo)
        let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x11, modifiers: KeyCombo.control | KeyCombo.option), action: .toggleTodo)
        #expect(try JSONDecoder().decode(ShortcutBinding.self, from: JSONEncoder().encode(b)) == b)
        #expect(ShortcutAction.toggleTodo.kind == .toggleTodo)
        #expect(ShortcutAction.toggleTodo.label() == "ToDo を開閉")
        #expect(ShortcutAction.Kind.toggleTodo.symbol == "checklist")
        #expect(ShortcutAction.Kind.allCases.contains(.toggleTodo))
        #expect(ShortcutAction.Kind.toggleTodo.defaultAction(snippets: [], folders: []) == .toggleTodo)
        #expect(ShortcutAction.toggleTodo.sentCombos.isEmpty && ShortcutAction.toggleTodo.editCombo == nil)
        // 知らない操作と組み合わせた曖昧な形は読まない（今までどおり）
        #expect((try? JSONDecoder().decode(ShortcutAction.self, from: Data(#"{"toggleTodo":{},"copy":{}}"#.utf8))) == nil)
    }

    @Test("toggleTodo のルールはキーを送らないので、どのトリガーも塞がない")
    func runnable() {
        var s = AppSettings()
        let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x11, modifiers: KeyCombo.control | KeyCombo.option), action: .toggleTodo)
        s.bindings = [b]
        #expect(ShortcutValidator.isRunnable(b, in: s))
    }

    @Test("書き出し: toggleTodo を使うと形式 5（v0.5.1 までは読まない）。ToDo の中身・Markdown の場所は書かない")
    func exportFormat() throws {
        let b = ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .toggleTodo)
        #expect(b.usesV06Features && !b.usesV051Features)
        #expect(SettingsExport(appVersion: "0.6.0", exportedAt: Date(), bindings: [b], snippets: []).formatVersion == 5)
        #expect(SettingsExport(appVersion: "0.6.0", exportedAt: Date(),
                               bindings: [ShortcutBinding(combo: KeyCombo(keyCode: 0x69), action: .copy)], snippets: []).formatVersion == 4)
        var s = AppSettings()
        s.bindings = [b]
        s.todo = TodoSettings(markdownSyncEnabled: true, markdownPath: "/Volumes/Notes/Vault/today.md")
        let data = try SettingsTransfer.export(settings: s, snippets: [], appVersion: "0.6.0")
        let text = String(data: data, encoding: .utf8) ?? ""
        #expect(!text.contains("today.md") && !text.contains("markdownPath"))
        let parsed = try SettingsTransfer.parse(data).get()
        #expect(parsed.bindings.map(\.action) == [.toggleTodo])
        let plan = SettingsTransfer.plan(parsed, current: AppSettings(), currentSnippets: [], mode: .merge)
        #expect(plan.bindings.contains { $0.action == .toggleTodo })
        // 今の形式より新しい（未来の版の）ファイルは読まない（v0.6.1 で形式 6〔前のアプリに戻る〕を追加したので 7 で確かめる）
        let future = #"{"format":"work-keying.settings-export","formatVersion":7,"appVersion":"9","exportedAt":"2026-12-01T00:00:00Z","bindings":[],"snippets":[]}"#
        #expect(SettingsTransfer.parse(Data(future.utf8)) == .failure(.unsupportedVersion(7)))
    }

    @Test("設定: 形式 6 以上（v0.6.1 で 7）。ToDo の項目の無い v0.5.1 の設定は既定値（ローカル・ボタンと件数は ON）で読む")
    func settingsCompat() throws {
        #expect(AppSettings.currentVersion >= 6)
        let old = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"version":5,"bindings":[],"autoPaste":false}"#.utf8))
        #expect(old.todo == TodoSettings())
        #expect(old.todo.showsMenuBarButton && old.todo.showsBadge && !old.todo.markdownSyncEnabled)
        #expect(!old.autoPaste)
        // 一部だけの項目・知らない項目
        let partial = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"todo":{"showsBadge":false,"future":1}}"#.utf8))
        #expect(!partial.todo.showsBadge && partial.todo.showsMenuBarButton)
        var s = AppSettings()
        s.todo = TodoSettings(showsMenuBarButton: false, showsBadge: true, markdownSyncEnabled: true, markdownPath: "/tmp/a.md")
        let back = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(s))
        #expect(back.todo == s.todo)
    }

    @Test("v0.5.1 の設定は移行前に複製してから今の形式で保存する。今より新しい形式（未来）は上書きしない")
    func migration() throws {
        let root = v06TempDir("migrate")
        defer { try? fm.removeItem(at: root) }
        let store = DataStore(paths: DataPaths(root: root))
        try Data(#"{"version":5,"bindings":[],"historyLimit":400}"#.utf8).write(to: store.paths.settings)
        let st = StartupState.resolve(settings: store.loadSettings(), history: store.loadHistory(), snippets: store.loadSnippets())
        #expect(st.settingsMigratedFrom == 5 && st.saveSettingsNow && st.settingsWritable)
        #expect(st.settings.version == AppSettings.currentVersion && st.settings.todo == TodoSettings())
        try Data(#"{"version":\#(AppSettings.currentVersion + 1),"bindings":[]}"#.utf8).write(to: store.paths.settings)
        let future = StartupState.resolve(settings: store.loadSettings(), history: store.loadHistory(), snippets: store.loadSnippets())
        #expect(future.settingsFromNewerVersion && !future.settingsWritable)
    }

    @Test("Markdown の場所の検証（相対パス・長すぎる・NUL は使わない）と、同期に使う場所")
    func todoSettingsValidated() {
        #expect(TodoSettings(markdownPath: "relative.md").validated().markdownPath == "")
        #expect(TodoSettings(markdownPath: "/" + String(repeating: "a", count: TodoLimits.maxPathLength)).validated().markdownPath == "")
        #expect(TodoSettings(markdownPath: "/a\0b.md").validated().markdownPath == "")
        #expect(TodoSettings(markdownPath: "/a/b.md").validated().markdownPath == "/a/b.md")
        #expect(TodoSettings(markdownSyncEnabled: true, markdownPath: "/a/b.md").activeMarkdownPath == "/a/b.md")
        #expect(TodoSettings(markdownSyncEnabled: false, markdownPath: "/a/b.md").activeMarkdownPath == nil)
        #expect(TodoSettings(markdownSyncEnabled: true, markdownPath: "").activeMarkdownPath == nil)
        var s = AppSettings()
        s.todo.markdownPath = "x.md"
        #expect(s.validated().todo.markdownPath == "")
    }
}

// MARK: - キー操作・選択・件数

@Suite("v0.6.0 ToDo: パネルのキー操作・選択・メニューバーの件数")
struct V06TodoKeyTests {
    private func cmd(_ key: UInt16, _ m: PanelKeyCommand.Modifiers = [], input: Bool = true, sel: Bool = true, edit: Bool = false,
                     composing: Bool = false) -> TodoKeyCommand? {
        TodoKeyCommand.from(keyCode: key, modifiers: m, context: .init(inputEmpty: input, hasSelection: sel, editing: edit, composing: composing))
    }

    @Test("Esc で閉じる（編集中は編集をやめる）。変換中（日本語入力）のキーは入力に任せる")
    func escape() {
        #expect(cmd(0x35) == .close)
        #expect(cmd(0x35, edit: true) == .cancelEdit)
        #expect(cmd(0x35, composing: true) == nil)
        #expect(cmd(0x24, composing: true) == nil)
        #expect(cmd(0x7D, composing: true) == nil)
    }

    @Test("↑↓ で選択、⌘↑↓ / ⌥↑↓ で並べ替え、Space / ↩ で完了（入力欄が空で選んでいるときだけ）")
    func navigation() {
        #expect(cmd(0x7E) == .moveSelection(-1) && cmd(0x7D, sel: false) == .moveSelection(1))
        #expect(cmd(0x7E, [.command]) == .moveItem(-1) && cmd(0x7D, [.option]) == .moveItem(1))
        #expect(cmd(0x7D, [.command], sel: false) == nil)
        #expect(cmd(0x7D, [.shift]) == nil) // ⇧↓ は入力欄の選択に任せる
        #expect(cmd(0x31) == .toggleSelected)
        #expect(cmd(0x31, input: false) == nil) // 入力中の空白
        #expect(cmd(0x31, sel: false) == nil)
        #expect(cmd(0x24) == .toggleSelected && cmd(0x4C) == .toggleSelected)
        #expect(cmd(0x24, input: false) == nil) // 入力欄の確定（追加）に任せる
        #expect(cmd(0x24, edit: true) == nil) // 編集の確定
        #expect(cmd(0x7D, edit: true) == nil)
    }

    @Test("⌘E 編集・⌘⌫ 削除・⌘⇧⌫ 完了済みを整理・⌘D 完了済みの開閉")
    func editing() {
        #expect(cmd(0x0E, [.command]) == .editSelected && cmd(0x0E, [.command], sel: false) == nil)
        #expect(cmd(0x33, [.command]) == .deleteSelected && cmd(0x33, [.command], input: false) == nil)
        #expect(cmd(0x33) == nil) // ⌫ だけでは消さない（入力欄の文字の削除）
        #expect(cmd(0x33, [.command, .shift]) == .clearCompleted && cmd(0x75, [.command, .shift]) == .clearCompleted)
        #expect(cmd(0x02, [.command]) == .toggleCompletedSection)
        #expect(cmd(0x00, [.command]) == nil) // ⌘A は入力欄の全選択
    }

    @Test("選択の移動: 入力欄 ↔ 先頭・末尾で止まる・消えた後は同じ位置")
    func selection() {
        let a = UUID(), b = UUID(), c = UUID()
        #expect(TodoSelection.moved([a, b, c], from: nil, by: 1) == a)
        #expect(TodoSelection.moved([a, b, c], from: nil, by: -1) == nil)
        #expect(TodoSelection.moved([a, b, c], from: a, by: -1) == nil)
        #expect(TodoSelection.moved([a, b, c], from: b, by: 1) == c)
        #expect(TodoSelection.moved([a, b, c], from: c, by: 1) == c)
        #expect(TodoSelection.moved([], from: nil, by: 1) == nil)
        #expect(TodoSelection.moved([a, b], from: UUID(), by: 1) == a)
        #expect(TodoSelection.after(removalAt: 1, in: [a, c]) == c)
        #expect(TodoSelection.after(removalAt: 2, in: [a, b]) == b)
        #expect(TodoSelection.after(removalAt: 0, in: []) == nil)
    }

    @Test("メニューバーの件数: 0 件・OFF は出さない、100 件以上は 99+")
    func badge() {
        #expect(TodoBadge.text(openCount: 0, enabled: true) == nil)
        #expect(TodoBadge.text(openCount: 3, enabled: false) == nil)
        #expect(TodoBadge.text(openCount: 3, enabled: true) == "3")
        #expect(TodoBadge.text(openCount: 100, enabled: true) == "99+")
    }
}
