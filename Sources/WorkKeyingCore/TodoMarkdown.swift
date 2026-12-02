import Darwin
import Foundation

// MARK: - Markdown のチェックリスト（v0.6.0）
//
// 指定した `.md` の標準のチェックリスト（`- [ ] 本文` / `- [x] 本文`。`*` `+` `1.` `1)` の箇条書きも可）を ToDo として読み書きする。
//
// **非破壊**: ファイルを改行（LF）で行に分け、チェックボックスの行だけを書き換える。見出し・メモ・ほかの節・空行・
// 行末の空白・改行の種類（LF / CRLF の混在も）・最後の改行の有無・先頭の BOM は、そのまま 1 バイトも変えない
// （`MarkdownChecklist.parse(x).encoded() == x`）。次の場所の `- [ ]` は ToDo として扱わない（触らない）:
// - コードブロック（``` / ~~~ で囲んだ範囲）
// - 先頭の YAML の前付け（`---` 〜 `---` / `...`）
// `- [/]` `- [-]` のような標準でない印の行も、ふつうの行として扱う（触らない）。

/// Markdown の項目の ID（本文と、同じ本文の中での出現順から決める。完了の切り替えでは変わらない）。
public enum TodoID {
    public static func markdown(text: String, occurrence: Int) -> UUID {
        let key = Array("work-keying.todo.md\u{1}\(text)\u{1}\(occurrence)".utf8)
        let a = fnv1a(key, seed: 0xcbf2_9ce4_8422_2325)
        let b = fnv1a(key, seed: 0x8422_2325_cbf2_9ce4 ^ 0x9e37_79b9_7f4a_7c15)
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            bytes[i] = UInt8(truncatingIfNeeded: a >> (UInt64(i) * 8))
            bytes[8 + i] = UInt8(truncatingIfNeeded: b >> (UInt64(i) * 8))
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x80 // version 8（独自の計算）
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // variant RFC 4122
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    private static func fnv1a(_ bytes: [UInt8], seed: UInt64) -> UInt64 {
        var h = seed
        for b in bytes {
            h ^= UInt64(b)
            h = h &* 0x0000_0100_0000_01B3
        }
        return h
    }
}

/// `.md` の中身。行は LF で分けたもの（CRLF の行は末尾に `\r` が残る）。
public struct MarkdownChecklist: Equatable, Sendable {
    /// LF で分けた行（最後の改行の後は空の行になる）。チェックボックスの行以外は読み込んだまま
    public private(set) var lines: [String]
    /// 先頭に UTF-8 の BOM があった（書くときも付ける）
    public let hasBOM: Bool

    public init(text: String, hasBOM: Bool = false) {
        lines = Self.splitLines(text)
        self.hasBOM = hasBOM
    }

    /// 1 つのチェックボックスの行。
    public struct Task: Equatable, Sendable {
        public var line: Int
        /// 行頭の空白（そのまま残す）
        public var indent: String
        /// 箇条書きの印（`-` `*` `+` `1.` `1)`）
        public var marker: String
        /// 印と `[` の間の空白
        public var markerGap: String
        /// `[` と `]` の間の 1 文字（` ` / `x` / `X`）
        public var mark: Character
        /// `]` と本文の間の空白（本文が無ければ空）
        public var gap: String
        public var text: String
        /// 行末の `\r`（CRLF の行）
        public var cr: Bool

        public var checked: Bool { mark != " " }
        public var title: String { text.trimmingCharacters(in: .whitespaces) }
        /// 字下げの幅（タブは 4）
        public var indentWidth: Int { indent.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } }

        public var rendered: String { indent + marker + markerGap + "[" + String(mark) + "]" + gap + text + (cr ? "\r" : "") }
    }

    // MARK: 読み書き

    /// ファイルのバイト列から読む。UTF-8 として正しくない・NUL を含む（バイナリ）なら nil。
    public static func decode(_ data: Data) -> MarkdownChecklist? {
        let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
        let hasBOM = data.count >= 3 && Array(data.prefix(3)) == bom
        let body = hasBOM ? data.dropFirst(3) : data[...]
        guard !body.contains(0), let text = String(bytes: body, encoding: .utf8),
              // String(bytes:encoding:) は正しくない UTF-8 を置き換えないので、往復して同じことも確かめる
              Data(text.utf8) == Data(body) else { return nil }
        return MarkdownChecklist(text: text, hasBOM: hasBOM)
    }

    public var text: String { lines.joined(separator: "\n") }

    /// ファイルに書くバイト列（読み込んだときと同じ BOM・改行）。
    public func encoded() -> Data {
        var d = Data()
        if hasBOM { d.append(contentsOf: [0xEF, 0xBB, 0xBF]) }
        d.append(contentsOf: Array(text.utf8))
        return d
    }

    /// LF だけで分ける（Swift の String は `\r\n` を 1 文字として扱うので、バイトで分ける）。
    static func splitLines(_ text: String) -> [String] {
        var out: [String] = []
        var cur: [UInt8] = []
        for b in text.utf8 {
            if b == 0x0A {
                out.append(String(decoding: cur, as: UTF8.self))
                cur.removeAll(keepingCapacity: true)
            } else {
                cur.append(b)
            }
        }
        out.append(String(decoding: cur, as: UTF8.self))
        return out
    }

    // MARK: 解釈

    /// 解釈の結果。
    struct Scan {
        var tasks: [Task] = []
        /// 文書の最後で閉じていない囲み（コードブロック・`%%` / `<!-- -->` のコメント・前付け）が始まった行
        /// （新しいタスクをその中に足さないため。v0.6.0 第1回レビュー 中1）
        var unclosedBlockStart: Int?
    }

    /// チェックボックスの行。次の中の行は ToDo として扱わない（v0.6.0 第1回レビュー 高3）:
    /// - コードブロック（``` / ~~~ の囲み・字下げ 4 つ以上のコードブロック。箇条書きの中の字下げは、項目の本文の位置から数える）
    /// - Obsidian のコメント（`%%` 〜 `%%`）・HTML のコメント（`<!--` 〜 `-->`）
    /// - 先頭の YAML の前付け
    public func tasks() -> [Task] { scan().tasks }

    func scan() -> Scan {
        var out = Scan()
        var fence: (char: Character, count: Int, line: Int)?
        var frontMatterStart: Int?
        var obsidianComment: Int? // 始まった行
        var htmlComment: Int?
        /// 今いる箇条書きの項目の本文の位置（字下げの幅）。外側から順に
        var listStack: [Int] = []
        var previousBlank = true // 文書の先頭は空行の後と同じ
        for (i, raw) in lines.enumerated() {
            let body = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
            if i == 0, body.trimmingCharacters(in: .whitespaces) == "---" { frontMatterStart = 0; continue }
            if frontMatterStart != nil {
                let t = body.trimmingCharacters(in: .whitespaces)
                if t == "---" || t == "..." { frontMatterStart = nil; previousBlank = true }
                continue
            }
            if let open = fence {
                if let f = Self.fenceMarker(body), f.char == open.char, f.count >= open.count, f.onlyFence { fence = nil }
                previousBlank = false
                continue
            }
            // コメントの中で始まった行は、どこで閉じても ToDo ではない
            let startedInComment = obsidianComment != nil || htmlComment != nil
            Self.updateComments(body, line: i, obsidian: &obsidianComment, html: &htmlComment)
            if startedInComment { previousBlank = false; continue }
            if Self.isBlank(body) { previousBlank = true; continue }
            let width = Self.indentWidth(body)
            if let marker = Self.listMarker(body) {
                // 同じ深さ・浅い項目なら、深い項目を閉じる
                while let top = listStack.last, top > width { listStack.removeLast() }
                // 項目の外で字下げ 4 つ以上・項目の本文より 4 つ以上深い行はコード（空行の後）か前の段落の続き。項目ではない
                let limit = (listStack.last ?? 0) + 4
                if width < limit {
                    listStack.append(marker.content)
                    if let t = Self.parseTask(raw, line: i) { out.tasks.append(t) }
                }
                previousBlank = false
                continue
            }
            if let f = Self.fenceMarker(body), width < (listStack.last ?? 0) + 4 {
                fence = (f.char, f.count, i)
                previousBlank = false
                continue
            }
            // 空行の後の、浅い段落・見出しは、深い項目を閉じる（空行の無い行は前の段落の続き）
            if previousBlank { while let top = listStack.last, top > width { listStack.removeLast() } }
            previousBlank = false
        }
        // 閉じていない前付けは含めない（前に足すと前付けでなくなる。足した後の確認で失敗にする）
        out.unclosedBlockStart = [fence?.line, obsidianComment, htmlComment].compactMap { $0 }.min()
        return out
    }

    /// 行の中の `%%` と `<!--` / `-->` を左から読んで、コメントの状態を進める（コードの中の行は呼ばない）。
    static func updateComments(_ line: String, line i: Int, obsidian: inout Int?, html: inout Int?) {
        let s = Array(line.unicodeScalars)
        var k = 0
        func at(_ p: String) -> Bool {
            let u = Array(p.unicodeScalars)
            return k + u.count <= s.count && Array(s[k..<(k + u.count)]) == u
        }
        while k < s.count {
            if html != nil {
                if at("-->") { html = nil; k += 3 } else { k += 1 }
            } else if obsidian != nil {
                if at("%%") { obsidian = nil; k += 2 } else { k += 1 }
            } else if at("<!--") {
                html = i; k += 4
            } else if at("%%") {
                obsidian = i; k += 2
            } else {
                k += 1
            }
        }
    }

    /// 箇条書きの印（`-` `*` `+` `1.` `1)` の後に空白か行末）。content は本文の位置（字下げの幅）。
    static func listMarker(_ body: String) -> (indent: Int, content: Int)? {
        let s = Array(body.unicodeScalars)
        var i = 0, w = 0
        while i < s.count, s[i] == " " || s[i] == "\t" { w += s[i] == "\t" ? 4 : 1; i += 1 }
        let indent = w
        guard i < s.count else { return nil }
        if s[i] == "-" || s[i] == "*" || s[i] == "+" {
            i += 1; w += 1
        } else {
            var digits = 0
            while i < s.count, ("0"..."9").contains(s[i]), digits < 9 { i += 1; digits += 1 }
            guard digits > 0, i < s.count, s[i] == "." || s[i] == ")" else { return nil }
            i += 1; w += digits + 1
        }
        if i == s.count { return (indent, w + 1) }
        guard s[i] == " " || s[i] == "\t" else { return nil }
        var gap = 0
        while i < s.count, s[i] == " " || s[i] == "\t" { gap += s[i] == "\t" ? 4 : 1; i += 1 }
        // 印の後の空白が 5 つ以上なら、本文の位置は印 + 1（残りは字下げのコード）
        return (indent, w + (gap > 4 ? 1 : gap))
    }

    /// コードブロックの囲み（``` / ~~~ を 3 個以上）。onlyFence は囲みの文字だけ（閉じる囲みになれる）か。
    static func fenceMarker(_ line: String) -> (char: Character, count: Int, onlyFence: Bool)? {
        let t = line.drop { $0 == " " || $0 == "\t" }
        guard let c = t.first, c == "`" || c == "~" else { return nil }
        let n = t.prefix { $0 == c }.count
        guard n >= 3 else { return nil }
        let rest = t.dropFirst(n).trimmingCharacters(in: .whitespaces)
        return (c, n, rest.isEmpty)
    }

    /// チェックボックスの行を分解する（当てはまらなければ nil）。
    static func parseTask(_ raw: String, line: Int) -> Task? {
        let cr = raw.hasSuffix("\r")
        let s = Array((cr ? String(raw.dropLast()) : raw).unicodeScalars)
        var i = 0
        while i < s.count, s[i] == " " || s[i] == "\t" { i += 1 }
        let indent = String(String.UnicodeScalarView(s[0..<i]))
        let markerStart = i
        guard i < s.count else { return nil }
        if s[i] == "-" || s[i] == "*" || s[i] == "+" {
            i += 1
        } else {
            var digits = 0
            while i < s.count, ("0"..."9").contains(s[i]), digits < 9 { i += 1; digits += 1 }
            guard digits > 0, i < s.count, s[i] == "." || s[i] == ")" else { return nil }
            i += 1
        }
        let marker = String(String.UnicodeScalarView(s[markerStart..<i]))
        let gapStart = i
        while i < s.count, s[i] == " " || s[i] == "\t" { i += 1 }
        guard i > gapStart, i + 2 < s.count else { return nil }
        let markerGap = String(String.UnicodeScalarView(s[gapStart..<i]))
        guard s[i] == "[", s[i + 2] == "]" else { return nil }
        let m = s[i + 1]
        guard m == " " || m == "x" || m == "X" else { return nil }
        i += 3
        let textGapStart = i
        while i < s.count, s[i] == " " || s[i] == "\t" { i += 1 }
        // `]` の直後は空白か行末（`- [ ]abc` はチェックボックスではない）
        guard i > textGapStart || i == s.count else { return nil }
        let gap = String(String.UnicodeScalarView(s[textGapStart..<i]))
        let text = String(String.UnicodeScalarView(s[i...]))
        return Task(line: line, indent: indent, marker: marker, markerGap: markerGap, mark: Character(m), gap: gap, text: text, cr: cr)
    }

    /// 項目（表示用）と、その ID。
    public func indexedTasks() -> [(id: UUID, task: Task)] {
        var seen: [String: Int] = [:]
        return tasks().map { t in
            let key = t.title
            let n = seen[key, default: 0]
            seen[key] = n + 1
            return (TodoID.markdown(text: key, occurrence: n), t)
        }
    }

    /// 表示用の項目（本文が空のチェックボックスも出す。並びはファイルの順）。
    public func items() -> [TodoItem] {
        indexedTasks().map { TodoItem(id: $0.id, title: $0.task.title, done: $0.task.checked, createdAt: Date(timeIntervalSince1970: 0)) }
    }

    public var openCount: Int { tasks().reduce(0) { $0 + ($1.checked ? 0 : 1) } }

    // MARK: 更新

    /// 改行に CRLF を使っている行が多ければ、足す行も CRLF にする。
    private var usesCRLF: Bool {
        let withCR = lines.dropLast().filter { $0.hasSuffix("\r") }.count
        return withCR * 2 > max(lines.count - 1, 0)
    }

    private static func indentWidth(_ line: String) -> Int {
        var w = 0
        for c in line {
            if c == " " { w += 1 } else if c == "\t" { w += 4 } else { break }
        }
        return w
    }

    private static func isBlank(_ line: String) -> Bool {
        line.allSatisfy { $0 == " " || $0 == "\t" || $0 == "\r" }
    }

    @discardableResult
    public mutating func apply(_ op: TodoOperation) -> TodoApplyResult {
        let indexed = indexedTasks()
        func find(_ id: UUID) -> Task? { indexed.first { $0.id == id }?.task }
        switch op {
        case .add(let raw):
            guard let t = TodoText.normalize(raw) else { return .invalid }
            guard indexed.count < TodoLimits.maxItems else { return .full }
            let before = self
            insertTask(t, tasks: indexed.map(\.task))
            // 足した行が ToDo として読めること（コメント・コードの中に入っていない）を確かめる。読めなければ元に戻す
            let after = indexedTasks()
            guard after.count == indexed.count + 1, after.contains(where: { $0.task.title == t && !$0.task.checked }) else {
                self = before
                return .invalid
            }
            return .applied(changed: true)
        case .setDone(let id, let done):
            guard var task = find(id) else { return .notFound }
            guard task.checked != done else { return .applied(changed: false) }
            task.mark = done ? "x" : " "
            lines[task.line] = task.rendered
            return .applied(changed: true)
        case .rename(let id, let raw):
            guard let t = TodoText.normalize(raw) else { return .invalid }
            guard var task = find(id) else { return .notFound }
            guard task.title != t else { return .applied(changed: false) }
            task.text = t
            if task.gap.isEmpty { task.gap = " " }
            lines[task.line] = task.rendered
            return .applied(changed: true)
        case .remove(let id):
            guard let task = find(id) else { return .notFound }
            lines.remove(at: task.line)
            return .applied(changed: true)
        case .reorderOpen(let order):
            // 未完了の行どうしで、行の中身（字下げ・印ごと）を入れ替える。ほかの行の位置は変えない
            guard let permuted = TodoReorder.permuteOpen(indexed, id: \.id, isOpen: { !$0.task.checked }, newOrder: order) else {
                return .notFound
            }
            // 行末の改行（CRLF の \r）は行の位置に残す（最後の行に改行が無いファイルでも崩さない。v0.6.0 第1回レビュー 中1）
            let original = lines
            func body(_ l: String) -> String { l.hasSuffix("\r") ? String(l.dropLast()) : l }
            var changed = false
            for (slot, moved) in zip(indexed, permuted) where slot.task.line != moved.task.line {
                let slotCR = original[slot.task.line].hasSuffix("\r") ? "\r" : ""
                lines[slot.task.line] = body(original[moved.task.line]) + slotCR
                changed = true
            }
            return .applied(changed: changed)
        case .clearCompleted:
            let done = indexed.filter(\.task.checked).map(\.task.line)
            for l in done.sorted(by: >) { lines.remove(at: l) }
            return .applied(changed: !done.isEmpty)
        }
    }

    /// 新しいチェックボックスの行を足す。
    /// - 未完了の項目があれば、最後の未完了の項目（の下に続く、より深い字下げの行）の後へ。無ければ最後の項目の後へ
    /// - 字下げ・印は、その位置より前で一番浅い項目に合わせる（番号付きなら次の番号）
    /// - 項目が 1 つも無ければ、ファイルの末尾へ（直前が文章の行なら空行を 1 つ挟む）。文書が閉じていないコードブロック・
    ///   コメントで終わるときは、その始まりの前へ（中に入れない。v0.6.0 第1回レビュー 中1）
    /// - 改行で終わっていないファイルの最後に足すときは、元の最後の行に、ファイルの改行（LF / CRLF）を付ける
    private mutating func insertTask(_ text: String, tasks: [Task]) {
        let crlf = usesCRLF
        let cr = crlf ? "\r" : ""
        guard let anchor = tasks.last(where: { !$0.checked }) ?? tasks.last else {
            let newLine = "- [ ] " + text + cr
            let regionEnd = scan().unclosedBlockStart ?? lines.count
            guard let last = lines[..<regionEnd].lastIndex(where: { !Self.isBlank($0) }) else {
                // 空のファイル（空白・改行だけ）・閉じていない囲みだけのファイル。先頭に足す
                lines.insert(contentsOf: regionEnd < lines.count ? [newLine, cr] : [newLine], at: 0)
                return
            }
            var insert: [String] = []
            let prev = lines[last].trimmingCharacters(in: .whitespaces)
            if !prev.hasPrefix("#") { insert.append(cr) } // 文章の直後なら空行を挟む（見出しの直後はそのまま）
            insert.append(newLine)
            if regionEnd < lines.count, last + 1 == regionEnd { insert.append(cr) } // 閉じていない囲みとの間も空ける
            let atEnd = last + 1 == lines.count
            if atEnd, crlf, !lines[last].hasSuffix("\r") { lines[last] += "\r" }
            lines.insert(contentsOf: insert, at: last + 1)
            // ファイルの末尾に足したときは、最後に改行を付ける
            if atEnd { lines.append("") }
            return
        }
        let anchorIdx = tasks.firstIndex(of: anchor)!
        let upTo = tasks[...anchorIdx]
        let minIndent = upTo.map(\.indentWidth).min() ?? anchor.indentWidth
        let template = upTo.last { $0.indentWidth == minIndent } ?? anchor
        var marker = template.marker
        if let delim = marker.last, delim == "." || delim == ")", let n = Int(marker.dropLast()) {
            marker = "\(n + 1)\(delim)"
        }
        let newLine = template.indent + marker + template.markerGap + "[ ] " + text + (anchor.cr || crlf ? "\r" : "")
        // 最後の項目の下に続く、より深い字下げの行（子の項目・続きの文）の後へ
        var j = anchor.line + 1
        while j < lines.count, !Self.isBlank(lines[j]), Self.indentWidth(lines[j]) > template.indentWidth,
              Self.fenceMarker(lines[j]) == nil {
            j += 1
        }
        if j == lines.count {
            // 最後の行の後（改行で終わっていないファイル）。前の行をファイルの改行で終わらせてから足す
            if crlf, !lines[j - 1].hasSuffix("\r") { lines[j - 1] += "\r" }
            lines.append(newLine)
            lines.append("")
            return
        }
        lines.insert(newLine, at: j)
    }
}

// MARK: - `.md` ファイルの安全な読み書き

/// 読み込んだときのファイルの状態（書く直前に、外部で変わっていないことを確かめる）。
public struct MarkdownFileSnapshot: Equatable, Sendable {
    public var device: Int64
    public var inode: UInt64
    public var size: Int64
    public var mtimeSec: Int
    public var mtimeNsec: Int
    public var mode: UInt16

    init(_ st: stat) {
        device = Int64(st.st_dev)
        inode = UInt64(st.st_ino)
        size = Int64(st.st_size)
        mtimeSec = st.st_mtimespec.tv_sec
        mtimeNsec = st.st_mtimespec.tv_nsec
        mode = UInt16(st.st_mode)
    }

    func sameFile(_ st: stat) -> Bool {
        let o = MarkdownFileSnapshot(st)
        return o.device == device && o.inode == inode && o.size == size && o.mtimeSec == mtimeSec && o.mtimeNsec == mtimeNsec
    }
}

public enum MarkdownFileError: Error, Equatable, Sendable {
    /// 絶対パスでない・拡張子が .md / .markdown でない
    case invalidPath
    case missing
    /// シンボリックリンク（たどらない）
    case symlink
    /// 通常のファイルでない（フォルダ・FIFO など）
    case notRegularFile
    /// 自分が所有するファイルでない
    case notOwned
    /// 上限（1 MiB）より大きい
    case tooLarge
    /// UTF-8 として正しくない・NUL を含む
    case invalidEncoding
    /// 書く直前に外部で変わった（何度か読み直しても落ち着かなかった）
    case changedConcurrently
    /// 同期先のフォルダが、選んだときの実際のフォルダでなくなった（移動・差し替え・途中のシンボリックリンク）
    case directoryChanged
    case io(Int32)

    public var message: String {
        switch self {
        case .invalidPath: return "拡張子が .md / .markdown のファイルを選んでください"
        case .missing: return "ファイルが見つかりません（移動・削除・名前の変更をしていないか確認してください）"
        case .symlink: return "シンボリックリンクは使えません（リンク先のファイルを直接選んでください）"
        case .notRegularFile: return "通常のファイルではありません"
        case .notOwned: return "自分が所有するファイルではないため使いません"
        case .tooLarge: return "ファイルが大きすぎます（\(TodoLimits.maxMarkdownBytes / 1024 / 1024) MiB まで）"
        case .invalidEncoding: return "UTF-8 のテキストとして読めません（文字コードを確認してください）"
        case .changedConcurrently: return "ほかのアプリが同時に書き換えているため、保存できませんでした。もう一度試してください"
        case .directoryChanged: return "同期先のフォルダが移動・差し替えられたか、途中にシンボリックリンクがあります（設定 › ToDo でファイルを選び直してください）"
        case .io(let e): return "読み書きできませんでした（\(String(cString: strerror(e)))）"
        }
    }
}

/// 同期先の `.md`。**選んだ実際のフォルダに固定する**（v0.6.0 第1回レビュー 高2）。
///
/// 開くときに親フォルダを `O_DIRECTORY` で開いて fd を持ち、以後の読み込み・書き込み・作成・監視はすべてこの fd を基準に
/// `openat` / `renameat` で行う（パスを毎回たどり直さない）。開く場所は正規化した場所（途中にシンボリックリンクの無い
/// 場所。`canonicalPath`）だけで、開いたフォルダの実際の場所（`F_GETPATH`）が指定と違えば開かない。操作のたびに、
/// fd のフォルダがまだその場所にあり、その場所の名前が同じフォルダ（device / inode）を指していることを確かめ、
/// 移動・差し替え・途中のリンクへの置き換えがあれば何もしない（`directoryChanged`）。
public final class MarkdownSyncTarget: @unchecked Sendable {
    public let path: String
    public let directory: String
    public let name: String
    private let dirFD: Int32
    private let dirDevice: dev_t
    private let dirInode: ino_t
    /// テスト用: 読み込みで、最初の状態を取った直後に呼ぶ（読んでいる途中の書き換えを再現する）
    var afterFirstStat: (@Sendable () -> Void)?

    private init(path: String, directory: String, name: String, fd: Int32, st: stat) {
        self.path = path
        self.directory = directory
        self.name = name
        dirFD = fd
        dirDevice = st.st_dev
        dirInode = st.st_ino
    }

    deinit { close(dirFD) }

    /// 選んだ場所を正規化する（親フォルダの途中のシンボリックリンクを解決した場所。末端のファイル名はそのまま）。
    /// 設定に保存する前に使う（同期先は正規化した場所で開く）。
    public static func canonicalPath(_ path: String) -> Result<String, MarkdownFileError> {
        if let e = TodoMarkdownFile.validatePath(path) { return .failure(e) }
        let dir = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard let real = realpath(dir.isEmpty ? "/" : dir, nil) else { return .failure(errno == ENOENT ? .missing : .io(errno)) }
        defer { free(real) }
        let base = String(cString: real)
        let out = base == "/" ? "/" + name : base + "/" + name
        if let e = TodoMarkdownFile.validatePath(out) { return .failure(e) }
        return .success(out)
    }

    /// 正規化した場所の同期先を開く（親フォルダに固定する）。途中にリンクがある・場所が違えば directoryChanged。
    public static func open(path: String) -> Result<MarkdownSyncTarget, MarkdownFileError> {
        if let e = TodoMarkdownFile.validatePath(path) { return .failure(e) }
        let dir = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return .failure(.invalidPath) }
        let fd = Darwin.open(dir.isEmpty ? "/" : dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return .failure(errno == ENOENT || errno == ENOTDIR ? .missing : .io(errno)) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            close(fd)
            return .failure(.directoryChanged)
        }
        guard currentPath(fd) == (dir.isEmpty ? "/" : dir) else {
            close(fd)
            return .failure(.directoryChanged)
        }
        return .success(MarkdownSyncTarget(path: path, directory: dir.isEmpty ? "/" : dir, name: name, fd: fd, st: st))
    }

    /// fd のフォルダの今の実際の場所
    private static func currentPath(_ fd: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buf) == 0 else { return nil }
        return String(cString: buf)
    }

    /// 固定したフォルダが、まだ選んだ場所にあり、その場所の名前が同じフォルダを指しているか。
    public func verifyDirectory() -> MarkdownFileError? {
        var st = stat()
        guard fstat(dirFD, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_dev == dirDevice, st.st_ino == dirInode,
              Self.currentPath(dirFD) == directory else { return .directoryChanged }
        var named = stat()
        guard stat(directory, &named) == 0, named.st_dev == dirDevice, named.st_ino == dirInode else { return .directoryChanged }
        return nil
    }

    /// 自分が所有する通常のファイルだけを、上限まで読む（末端のリンクはたどらない）。
    /// 読む前と後の状態（device / inode・大きさ・更新日時）を比べ、読んでいる途中に書き換えられていたら読み直す
    /// （返す内容と、保存の前に照合する状態をそろえる。v0.6.0 第1回レビュー 高1）。何度読み直しても落ち着かなければ
    /// changedConcurrently。
    public func read(maxBytes: Int = TodoLimits.maxMarkdownBytes, attempts: Int = 3)
        -> Result<(MarkdownChecklist, MarkdownFileSnapshot), MarkdownFileError> {
        if let e = verifyDirectory() { return .failure(e) }
        for _ in 0..<max(attempts, 1) {
            switch readOnce(maxBytes: maxBytes) {
            case .success(let r): return .success(r)
            case .failure(.changedConcurrently): continue
            case .failure(let e): return .failure(e)
            }
        }
        return .failure(.changedConcurrently)
    }

    private func readOnce(maxBytes: Int) -> Result<(MarkdownChecklist, MarkdownFileSnapshot), MarkdownFileError> {
        // O_NONBLOCK: FIFO で開く時点で止まらない。O_NOFOLLOW: 末端がリンクなら ELOOP
        let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            switch errno {
            case ENOENT, ENOTDIR: return .failure(.missing)
            case ELOOP: return .failure(.symlink)
            default: return .failure(.io(errno))
            }
        }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0 else { return .failure(.io(errno)) }
        guard (before.st_mode & S_IFMT) == S_IFREG else { return .failure(.notRegularFile) }
        guard before.st_uid == getuid() else { return .failure(.notOwned) }
        guard before.st_size >= 0, Int(before.st_size) <= maxBytes else { return .failure(.tooLarge) }
        afterFirstStat?()
        // 大きさを確かめた後に伸びても、上限 + 1 バイトまでしか読まない
        var data = Data(count: maxBytes + 1)
        var off = 0
        let ok = data.withUnsafeMutableBytes { buf -> Bool in
            while off < buf.count {
                let n = Darwin.read(fd, buf.baseAddress! + off, buf.count - off)
                if n < 0 { if errno == EINTR { continue }; return false }
                if n == 0 { break }
                off += n
            }
            return true
        }
        guard ok else { return .failure(.io(errno)) }
        guard off <= maxBytes else { return .failure(.tooLarge) }
        var after = stat()
        guard fstat(fd, &after) == 0 else { return .failure(.io(errno)) }
        let snap = MarkdownFileSnapshot(before)
        // 読む前と後で状態が違う・読めた大きさが違うなら、途中で書き換えられた
        guard snap.sameFile(after), off == Int(before.st_size) else { return .failure(.changedConcurrently) }
        data.count = off
        guard let doc = MarkdownChecklist.decode(data) else { return .failure(.invalidEncoding) }
        return .success((doc, snap))
    }

    /// 同じフォルダの一時ファイルに書いて、名前を置き換える（原子保存）。権限は元のファイルと同じにする。
    /// 置き換える直前に、元のファイルが読んだときのまま（同じファイル・大きさ・更新日時）であることを確かめる。
    /// 置き換えた後にフォルダも fsync する。
    public func write(_ doc: MarkdownChecklist, expected: MarkdownFileSnapshot,
                      maxBytes: Int = TodoLimits.maxMarkdownBytes) -> Result<MarkdownFileSnapshot, MarkdownFileError> {
        if let e = verifyDirectory() { return .failure(e) }
        let data = doc.encoded()
        guard data.count <= maxBytes else { return .failure(.tooLarge) }
        let tmp = ".\(name).wk-\(UUID().uuidString.prefix(8)).tmp"
        let f = openat(dirFD, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard f >= 0 else { return .failure(.io(errno)) }
        var ok = fchmod(f, mode_t(expected.mode & 0o777)) == 0
        if ok { ok = Self.writeAll(f, data) && fsync(f) == 0 }
        guard ok else {
            let e = errno
            close(f)
            unlinkat(dirFD, tmp, 0)
            return .failure(.io(e == 0 ? EIO : e))
        }
        // 置き換える直前の確認（フォルダ・リンク・別のファイルに差し替わった・外部で書き換えられた）
        if let e = verifyDirectory() {
            close(f)
            unlinkat(dirFD, tmp, 0)
            return .failure(e)
        }
        var cur = stat()
        guard fstatat(dirFD, name, &cur, AT_SYMLINK_NOFOLLOW) == 0 else {
            let e = errno
            close(f)
            unlinkat(dirFD, tmp, 0)
            return .failure(e == ENOENT ? .missing : .io(e))
        }
        guard (cur.st_mode & S_IFMT) == S_IFREG else {
            close(f)
            unlinkat(dirFD, tmp, 0)
            return .failure((cur.st_mode & S_IFMT) == S_IFLNK ? .symlink : .notRegularFile)
        }
        guard expected.sameFile(cur) else {
            close(f)
            unlinkat(dirFD, tmp, 0)
            return .failure(.changedConcurrently)
        }
        guard renameat(dirFD, tmp, dirFD, name) == 0 else {
            let e = errno
            close(f)
            unlinkat(dirFD, tmp, 0)
            return .failure(.io(e))
        }
        _ = fsync(dirFD) // 名前の置き換えをディスクへ（失敗しても置き換えは済んでいる）
        var st = stat()
        let got = fstat(f, &st) == 0
        close(f)
        return got ? .success(MarkdownFileSnapshot(st)) : .failure(.io(errno))
    }

    /// 最新のファイルを読み、操作を当てて書く。書く直前に外部で変わっていたら、読み直して当て直す（attempts 回まで）。
    /// 変えなかった（すでにその状態・対象が無い・内容が正しくない）ときは書かない。
    public func update(_ op: TodoOperation, attempts: Int = 3, maxBytes: Int = TodoLimits.maxMarkdownBytes)
        -> Result<(doc: MarkdownChecklist, result: TodoApplyResult), MarkdownFileError> {
        var last: MarkdownFileError = .changedConcurrently
        for _ in 0..<max(attempts, 1) {
            switch read(maxBytes: maxBytes) {
            case .failure(let e): return .failure(e)
            case .success(let (doc0, snap)):
                var doc = doc0
                let r = doc.apply(op)
                guard r.changed else { return .success((doc0, r)) }
                switch write(doc, expected: snap, maxBytes: maxBytes) {
                case .success: return .success((doc, r))
                case .failure(.changedConcurrently): last = .changedConcurrently; continue
                case .failure(let e): return .failure(e)
                }
            }
        }
        return .failure(last)
    }

    /// 新しい `.md` を作る（既にあれば何もしない。リンクの先には作らない）。一時ファイルに書いてから、既存の名前を
    /// 置き換えない名前の変更（RENAME_EXCL）で置くので、途中で失敗しても空・書きかけのファイルは残らない。
    public func createIfMissing(initial: String = "# ToDo\n\n") -> Result<Void, MarkdownFileError> {
        if let e = verifyDirectory() { return .failure(e) }
        var st = stat()
        if fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            // 既にある。使えるファイルかどうかは読み込みで確かめる
            if case .failure(let e) = read() { return .failure(e) }
            return .success(())
        }
        let tmp = ".\(name).wk-\(UUID().uuidString.prefix(8)).tmp"
        let f = openat(dirFD, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard f >= 0 else { return .failure(.io(errno)) }
        let ok = Self.writeAll(f, Data(initial.utf8)) && fsync(f) == 0
        close(f)
        guard ok else {
            unlinkat(dirFD, tmp, 0)
            return .failure(.io(EIO))
        }
        if renameatx_np(dirFD, tmp, dirFD, name, UInt32(RENAME_EXCL)) != 0 {
            let e = errno
            unlinkat(dirFD, tmp, 0)
            if e == EEXIST {
                if case .failure(let err) = read() { return .failure(err) }
                return .success(())
            }
            return .failure(.io(e))
        }
        _ = fsync(dirFD)
        return .success(())
    }

    /// 変化の監視に使う fd（`O_EVTONLY`。末端のリンクはたどらない）。開けなければ -1。呼び出し側が閉じる。
    public func openForEvents() -> Int32 {
        guard verifyDirectory() == nil else { return -1 }
        return openat(dirFD, name, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
    }

    private static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { buf -> Bool in
            var off = 0
            while off < buf.count {
                let n = Darwin.write(fd, buf.baseAddress! + off, buf.count - off)
                if n < 0, errno == EINTR { continue }
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }
}

/// 場所を指定する読み書き（設定画面でファイルを選んだときの確認・テスト用）。場所を正規化してから
/// `MarkdownSyncTarget` を開いて行う。アプリの同期は、同期を始めたときに開いた `MarkdownSyncTarget` を使い続ける。
public enum TodoMarkdownFile {
    public static let allowedExtensions: Set<String> = ["md", "markdown"]

    /// 使える場所か（絶対パス・.md / .markdown・NUL を含まない・長すぎない）。
    public static func validatePath(_ path: String) -> MarkdownFileError? {
        guard path.hasPrefix("/"), !path.contains("\0"), path.count <= TodoLimits.maxPathLength,
              allowedExtensions.contains((path as NSString).pathExtension.lowercased()) else {
            return .invalidPath
        }
        return nil
    }

    static func target(_ path: String) -> Result<MarkdownSyncTarget, MarkdownFileError> {
        MarkdownSyncTarget.canonicalPath(path).flatMap { MarkdownSyncTarget.open(path: $0) }
    }

    public static func read(path: String, maxBytes: Int = TodoLimits.maxMarkdownBytes)
        -> Result<(MarkdownChecklist, MarkdownFileSnapshot), MarkdownFileError> {
        target(path).flatMap { $0.read(maxBytes: maxBytes) }
    }

    public static func write(_ doc: MarkdownChecklist, path: String, expected: MarkdownFileSnapshot,
                             maxBytes: Int = TodoLimits.maxMarkdownBytes) -> Result<MarkdownFileSnapshot, MarkdownFileError> {
        target(path).flatMap { $0.write(doc, expected: expected, maxBytes: maxBytes) }
    }

    public static func update(path: String, _ op: TodoOperation, attempts: Int = 3, maxBytes: Int = TodoLimits.maxMarkdownBytes)
        -> Result<(doc: MarkdownChecklist, result: TodoApplyResult), MarkdownFileError> {
        target(path).flatMap { $0.update(op, attempts: attempts, maxBytes: maxBytes) }
    }

    public static func createIfMissing(path: String, initial: String = "# ToDo\n\n") -> Result<Void, MarkdownFileError> {
        target(path).flatMap { $0.createIfMissing(initial: initial) }
    }
}
