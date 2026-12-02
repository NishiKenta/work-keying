import Darwin
import Foundation
import Testing
@testable import WorkKeyingCore

// v0.6.0 第1回独立レビュー（docs/codex-review-v060.md）: 高3・中3 の回帰テスト（中2 のパネルの同時表示はアプリ側。
// docs/review-v060-fixes.md に確認の手順）。

private let fm = FileManager.default

/// 正規化した（途中にリンクの無い）一時フォルダ
private func realTempDir(_ name: String) -> URL {
    let u = fm.temporaryDirectory.appendingPathComponent("wk-r060-\(name)-\(UUID().uuidString)", isDirectory: true)
    try? fm.createDirectory(at: u, withIntermediateDirectories: true)
    guard let r = realpath(u.path, nil) else { return u }
    defer { free(r) }
    return URL(fileURLWithPath: String(cString: r), isDirectory: true)
}

private func text(_ u: URL) -> String { (try? String(contentsOf: u, encoding: .utf8)) ?? "<none>" }

private extension Result {
    var failure: Failure? { if case .failure(let e) = self { return e } else { return nil } }
}

/// 呼ばれた回数を数える（読み込みの途中の書き換えを、決めた回数だけ起こす）
private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        n += 1
        return n
    }
}

// MARK: - 高1: 読み込みの前後で状態がずれない

@Suite("v0.6.0 R 高1: 読み込みの途中で書き換えられたら読み直し、内容と照合する状態をそろえる")
struct ReviewV060ReadConsistencyTests {
    @Test("途中で 1 回書き換えられたら読み直して、新しい内容と新しい状態を返す（その状態で保存すると外部の変更を消さない）")
    func rereadOnChange() throws {
        let dir = realTempDir("reread")
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("t.md")
        try Data("- [ ] A\n".utf8).write(to: file)
        let target = try MarkdownSyncTarget.open(path: file.path).get()
        let count = Counter()
        let path = file.path
        target.afterFirstStat = {
            // 最初の読み込みの途中で、同じファイル（同じ inode）を外部のエディタが書き換えた
            if count.next() == 1 { _ = try? Data("- [ ] A\n- [ ] 外部\n".utf8).write(to: URL(fileURLWithPath: path)) }
        }
        let (doc, snap) = try target.read().get()
        #expect(doc.items().map(\.title) == ["A", "外部"])
        target.afterFirstStat = nil
        var mine = doc
        mine.apply(.add("自分"))
        #expect(target.write(mine, expected: snap).failure == nil)
        #expect(text(file) == "- [ ] A\n- [ ] 外部\n- [ ] 自分\n")
    }

    @Test("読むたびに書き換えられ続けたら changedConcurrently（古い内容と新しい状態の組を返さない）")
    func giveUpWhenUnstable() throws {
        let dir = realTempDir("unstable")
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("t.md")
        try Data("- [ ] A\n".utf8).write(to: file)
        let target = try MarkdownSyncTarget.open(path: file.path).get()
        let count = Counter()
        let path = file.path
        target.afterFirstStat = {
            let n = count.next()
            _ = try? Data(("- [ ] A\n" + String(repeating: "x", count: n)).utf8).write(to: URL(fileURLWithPath: path))
        }
        #expect(target.read().failure == .changedConcurrently)
        #expect(target.update(.add("B")).failure == .changedConcurrently)
    }

    @Test("update は途中で書き換えられた最新の内容に操作を当てる")
    func updateUsesFreshContent() throws {
        let dir = realTempDir("update")
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("t.md")
        try Data("- [ ] A\n".utf8).write(to: file)
        let target = try MarkdownSyncTarget.open(path: file.path).get()
        let count = Counter()
        let path = file.path
        target.afterFirstStat = {
            if count.next() == 1 { _ = try? Data("- [ ] A\n- [x] 外部で完了\n".utf8).write(to: URL(fileURLWithPath: path)) }
        }
        _ = try target.update(.setDone(TodoID.markdown(text: "A", occurrence: 0), true)).get()
        #expect(text(file) == "- [x] A\n- [x] 外部で完了\n")
    }
}

// MARK: - 高2: 選んだ実際のフォルダに固定する

@Suite("v0.6.0 R 高2: 同期先は選んだ実際のフォルダに固定し、親のリンク・差し替えで別のファイルを更新しない")
struct ReviewV060PinnedDirectoryTests {
    @Test("場所の正規化は途中のリンクを解決する。正規化していない（途中にリンクのある）場所では開かない")
    func canonical() throws {
        let root = realTempDir("canon")
        defer { try? fm.removeItem(at: root) }
        let real = root.appendingPathComponent("Vault", isDirectory: true)
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        try Data("- [ ] A\n".utf8).write(to: real.appendingPathComponent("t.md"))
        let link = root.appendingPathComponent("link")
        try fm.createSymbolicLink(at: link, withDestinationURL: real)
        let viaLink = link.appendingPathComponent("t.md").path
        #expect(try MarkdownSyncTarget.canonicalPath(viaLink).get() == real.appendingPathComponent("t.md").path)
        #expect(MarkdownSyncTarget.open(path: viaLink).failure == .directoryChanged)
        #expect(MarkdownSyncTarget.open(path: real.appendingPathComponent("t.md").path).failure == nil)
        #expect(MarkdownSyncTarget.canonicalPath(root.appendingPathComponent("none/t.md").path).failure == .missing)
    }

    @Test("親フォルダがリンクに差し替えられたら、読み込み・更新・監視・作成をしない（リンク先の同じ名前のファイルを変えない）")
    func parentSwappedToSymlink() throws {
        let root = realTempDir("swaplink")
        defer { try? fm.removeItem(at: root) }
        let vault = root.appendingPathComponent("Vault", isDirectory: true)
        let other = root.appendingPathComponent("Other", isDirectory: true)
        try fm.createDirectory(at: vault, withIntermediateDirectories: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        let mine = vault.appendingPathComponent("t.md")
        let victim = other.appendingPathComponent("t.md")
        try Data("- [ ] 同じ本文\n".utf8).write(to: mine)
        try Data("- [ ] 同じ本文\n- [x] 別のファイル\n".utf8).write(to: victim)
        let target = try MarkdownSyncTarget.open(path: mine.path).get()
        _ = try target.read().get()
        // 同期中に、親フォルダを移動してリンクに置き換えた
        try fm.moveItem(at: vault, to: root.appendingPathComponent("Vault-moved"))
        try fm.createSymbolicLink(at: vault, withDestinationURL: other)
        #expect(target.read().failure == .directoryChanged)
        #expect(target.update(.setDone(TodoID.markdown(text: "同じ本文", occurrence: 0), true)).failure == .directoryChanged)
        #expect(target.update(.clearCompleted).failure == .directoryChanged)
        #expect(target.openForEvents() == -1)
        #expect(text(victim) == "- [ ] 同じ本文\n- [x] 別のファイル\n")
        #expect(text(root.appendingPathComponent("Vault-moved/t.md")) == "- [ ] 同じ本文\n")
        // 場所を指定して開き直しても、途中のリンクは開かない
        #expect(MarkdownSyncTarget.open(path: mine.path).failure == .directoryChanged)
    }

    @Test("親フォルダが別の実際のフォルダに差し替えられても、固定したフォルダ以外は変えない")
    func parentReplacedByAnotherDirectory() throws {
        let root = realTempDir("swapdir")
        defer { try? fm.removeItem(at: root) }
        let vault = root.appendingPathComponent("Vault", isDirectory: true)
        try fm.createDirectory(at: vault, withIntermediateDirectories: true)
        let file = vault.appendingPathComponent("t.md")
        try Data("- [ ] A\n".utf8).write(to: file)
        let target = try MarkdownSyncTarget.open(path: file.path).get()
        try fm.moveItem(at: vault, to: root.appendingPathComponent("Vault-old"))
        try fm.createDirectory(at: vault, withIntermediateDirectories: true)
        try Data("- [ ] A\n".utf8).write(to: file)
        #expect(target.update(.setDone(TodoID.markdown(text: "A", occurrence: 0), true)).failure == .directoryChanged)
        #expect(text(file) == "- [ ] A\n")
        #expect(text(root.appendingPathComponent("Vault-old/t.md")) == "- [ ] A\n")
        let newName = vault.appendingPathComponent("new.md")
        #expect(try MarkdownSyncTarget.open(path: newName.path).get().createIfMissing().failure == nil) // 新しく開けば使える
        let stale = try MarkdownSyncTarget.open(path: file.path).get()
        try fm.removeItem(at: vault)
        try fm.createDirectory(at: vault, withIntermediateDirectories: true)
        #expect(stale.createIfMissing().failure == .directoryChanged)
        #expect(!fm.fileExists(atPath: file.path))
    }

    @Test("新規作成は一時ファイルから置く（既存を上書きしない・一時ファイルを残さない）。末端のリンクの先には作らない")
    func createAtomically() throws {
        let dir = realTempDir("create")
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("new.md")
        let t = try MarkdownSyncTarget.open(path: file.path).get()
        #expect(t.createIfMissing(initial: "# 今日\n").failure == nil)
        #expect(text(file) == "# 今日\n")
        #expect(t.createIfMissing(initial: "上書き\n").failure == nil)
        #expect(text(file) == "# 今日\n")
        #expect(try fm.contentsOfDirectory(atPath: dir.path) == ["new.md"])
        let link = dir.appendingPathComponent("link.md")
        try fm.createSymbolicLink(at: link, withDestinationURL: dir.appendingPathComponent("target.md"))
        #expect(try MarkdownSyncTarget.open(path: link.path).get().createIfMissing().failure == .symlink)
        #expect(!fm.fileExists(atPath: dir.appendingPathComponent("target.md").path))
        #expect(!MarkdownFileError.directoryChanged.message.isEmpty)
    }
}

// MARK: - 高3: コード・コメントの中の行を ToDo として扱わない

@Suite("v0.6.0 R 高3: 字下げのコードブロック・%% / <!-- --> のコメントの中の行は ToDo ではない")
struct ReviewV060ParserContextTests {
    private func titles(_ s: String) -> [String] { MarkdownChecklist(text: s).tasks().map(\.title) }

    @Test("文書の最上位の字下げ 4 つ以上の行（空行の後のコード・段落の続き）は ToDo ではなく、整理でも消さない")
    func indentedCode() {
        let s = "メモ\n\n    - [x] コード例\n    - [ ] コード例2\n\n- [x] 本物\n- [ ] 未完了\n"
        #expect(titles(s) == ["本物", "未完了"])
        var d = MarkdownChecklist(text: s)
        d.apply(.clearCompleted)
        #expect(d.text == "メモ\n\n    - [x] コード例\n    - [ ] コード例2\n\n- [ ] 未完了\n")
        var t = MarkdownChecklist(text: s)
        #expect(t.apply(.setDone(TodoID.markdown(text: "コード例2", occurrence: 0), true)) == .notFound)
        #expect(t.text == s)
        #expect(titles("段落\n    - [ ] 段落の続き\n").isEmpty)
        #expect(titles("    - [ ] 文書の先頭のコード\n").isEmpty)
    }

    @Test("箇条書きの入れ子（2・4 つの空白・タブ・番号付き・空行を挟む項目）は今までどおり ToDo")
    func nestedListsStillWork() {
        #expect(titles("- [ ] a\n    - [ ] b\n        - [ ] c\n\t- [ ] d\n") == ["a", "b", "c", "d"])
        #expect(titles("- [ ] a\n  - [ ] b\n    - [ ] c\n") == ["a", "b", "c"])
        #expect(titles("1. [ ] a\n   - [ ] b\n") == ["a", "b"])
        #expect(titles("- [ ] a\n\n  - [ ] b\n\n- [ ] c\n") == ["a", "b", "c"])
        #expect(titles("- 普通の箇条書き\n    - [ ] 子のタスク\n") == ["子のタスク"])
        // 項目の本文より 4 つ以上深い行は、空行の後ならその項目の中のコード
        #expect(titles("- [ ] a\n\n      - [ ] コード\n") == ["a"])
        // 項目の中のフェンス
        #expect(titles("- [ ] a\n  ```\n  - [ ] コード\n  ```\n- [ ] b\n") == ["a", "b"])
        // 見出しの後は箇条書きの外（字下げ 4 つはコード）
        #expect(titles("- [ ] a\n\n# 見出し\n\n    - [ ] コード\n") == ["a"])
    }

    @Test("Obsidian の %% コメントの中は ToDo ではなく、整理でも消さない。行の中の %% … %% は影響しない")
    func obsidianComments() {
        let s = "%%\n- [x] 隠したメモ\n- [ ] 隠した未完了\n%%\n- [x] 見える完了\n- [ ] 見える %%注%% 未完了\n"
        #expect(titles(s) == ["見える完了", "見える %%注%% 未完了"])
        var d = MarkdownChecklist(text: s)
        d.apply(.clearCompleted)
        #expect(d.text == "%%\n- [x] 隠したメモ\n- [ ] 隠した未完了\n%%\n- [ ] 見える %%注%% 未完了\n")
        // ToDo の行の途中から始まるコメント: その行は ToDo、続く行はコメント
        #expect(titles("- [ ] a %%\n- [x] 隠した\n%%\n- [ ] b\n") == ["a %%", "b"])
        #expect(titles("%% - [ ] 1 行のコメント %%\n").isEmpty)
    }

    @Test("HTML の <!-- --> コメントの中は ToDo ではない（複数行・1 行・行の後ろのコメント）")
    func htmlComments() {
        let s = "<!--\n- [x] 隠した\n-->\n- [x] 完了\n<!-- - [ ] 1 行 -->\n- [ ] a <!-- 注 -->\n"
        #expect(titles(s) == ["完了", "a <!-- 注 -->"])
        var d = MarkdownChecklist(text: s)
        d.apply(.clearCompleted)
        #expect(d.text == "<!--\n- [x] 隠した\n-->\n<!-- - [ ] 1 行 -->\n- [ ] a <!-- 注 -->\n")
        // コメントの中のフェンスは開かない。コードの中の <!-- はコメントを始めない
        #expect(titles("<!--\n```\n-->\n- [ ] a\n") == ["a"])
        #expect(titles("```\n<!--\n```\n- [ ] a\n") == ["a"])
    }
}

// MARK: - 中1: 追加・並べ替えの崩れ

@Suite("v0.6.0 R 中1: 閉じていない囲みで終わるノートへの追加・改行の無い CRLF の並べ替え")
struct ReviewV060EditShapeTests {
    @Test("閉じていないコードブロック・コメントで終わるノートでは、その前に足す（足したタスクが一覧に出る）")
    func addBeforeUnclosedBlock() {
        var a = MarkdownChecklist(text: "メモ\n```\n- [ ] コード")
        #expect(a.apply(.add("x")) == .applied(changed: true))
        #expect(a.text == "メモ\n\n- [ ] x\n\n```\n- [ ] コード")
        #expect(a.tasks().map(\.title) == ["x"])
        var b = MarkdownChecklist(text: "```\ncode\n")
        b.apply(.add("x"))
        #expect(b.text == "- [ ] x\n\n```\ncode\n")
        var c = MarkdownChecklist(text: "# T\n%%\nメモ\n")
        c.apply(.add("x"))
        #expect(c.text == "# T\n- [ ] x\n\n%%\nメモ\n")
        #expect(c.tasks().map(\.title) == ["x"])
        var h = MarkdownChecklist(text: "本文\n<!--\n下書き")
        h.apply(.add("x"))
        #expect(h.tasks().map(\.title) == ["x"])
    }

    @Test("足した行が ToDo として読めない場所になるときは足さない（invalid・中身はそのまま）")
    func addVerified() {
        let s = "---\ntitle: 閉じていない前付け\n"
        var d = MarkdownChecklist(text: s)
        #expect(d.apply(.add("x")) == .invalid)
        #expect(d.text == s)
    }

    @Test("改行で終わらない CRLF のファイル: 並べ替えで \\r が崩れない・最後に足しても CRLF のまま")
    func crlfWithoutTrailingNewline() {
        let s = "- [ ] a\r\n- [ ] b"
        var d = MarkdownChecklist(text: s)
        let ids = d.items().map(\.id)
        #expect(d.apply(.reorderOpen([ids[1], ids[0]])) == .applied(changed: true))
        #expect(d.text == "- [ ] b\r\n- [ ] a")
        var e = MarkdownChecklist(text: s)
        e.apply(.add("c"))
        #expect(e.text == "- [ ] a\r\n- [ ] b\r\n- [ ] c\r\n")
        var f = MarkdownChecklist(text: "メモ\r\nend")
        f.apply(.add("x"))
        #expect(f.text == "メモ\r\nend\r\n\r\n- [ ] x\r\n")
        // 改行のある CRLF・LF のファイルの並べ替えは今までどおり
        var g = MarkdownChecklist(text: "- [ ] a\r\n- [ ] b\r\n")
        let gi = g.items().map(\.id)
        g.apply(.reorderOpen([gi[1], gi[0]]))
        #expect(g.text == "- [ ] b\r\n- [ ] a\r\n")
    }
}

// MARK: - 中3: 失敗を成功として扱わない

@Suite("v0.6.0 R 中3: 保存の失敗で入力を消さない・整理の失敗を成功と出さない")
struct ReviewV060OutcomeTests {
    @Test("成功（変えて保存できた）だけが succeeded。失敗・上限・見つからない・変えなかったは成功ではない")
    func succeeded() {
        #expect(TodoOutcome.applied(.applied(changed: true)).succeeded)
        #expect(!TodoOutcome.applied(.applied(changed: false)).succeeded)
        #expect(!TodoOutcome.applied(.full).succeeded && !TodoOutcome.applied(.invalid).succeeded)
        #expect(!TodoOutcome.applied(.notFound).succeeded && !TodoOutcome.failed("x").succeeded)
        #expect(TodoOutcome.failed("書けません").failureMessage == "書けません")
        #expect(TodoOutcome.applied(.full).failureMessage?.contains("\(TodoLimits.maxItems)") == true)
        #expect(TodoOutcome.applied(.applied(changed: true)).failureMessage == nil)
    }

    @Test("入力欄を空にするのは、追加して保存でき、送った後に書き換えていないときだけ")
    func clearInput() {
        let ok = TodoOutcome.applied(.applied(changed: true))
        #expect(TodoOutcome.shouldClearInput(after: ok, submitted: "牛乳", current: "牛乳"))
        #expect(!TodoOutcome.shouldClearInput(after: ok, submitted: "牛乳", current: "牛乳を買う")) // 保存を待つ間に書き足した
        #expect(!TodoOutcome.shouldClearInput(after: .failed("x"), submitted: "牛乳", current: "牛乳"))
        #expect(!TodoOutcome.shouldClearInput(after: .applied(.full), submitted: "牛乳", current: "牛乳"))
    }
}
