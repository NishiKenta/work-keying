import Darwin
import Foundation

// MARK: - 設定のエクスポート / インポート（社内共有向け）

/// 書き出すファイルの中身。ショートカットのルールとスニペットだけを入れる。
///
/// 入れないもの: URL スキームの許可（このマシンで確認したアプリに結び付くため）、選んだアプリの場所
/// （ユーザー名を含むことがあり、ほかのマシンでは意味が無いため）、履歴・除外アプリなどのほかの設定。
public struct SettingsExport: Codable, Equatable, Sendable {
    public static let formatID = "work-keying.settings-export"
    /// 2 は v0.4 の項目（押し方・アプリの範囲・アプリの巡回）を使うルールを含むファイル（v0.3 までの版では読まない）。
    /// 3 は v0.5 の項目（複数キーの送出・スニペットフォルダを開く操作）を使うルールを含むファイル（v0.4 までの版では読まない）。
    /// 4 は v0.5.1 の操作（コピー・ペースト・カット・ミッションコントロール）を使うルールを含むファイル（v0.5.0 までの版では読まない）。
    /// 5 は v0.6.0 の操作（ToDo を開閉）を使うルールを含むファイル（v0.5.1 までの版では読まない）。ToDo の中身・同期する
    /// Markdown の場所は書き出さない（このマシンだけの情報で、ユーザー名を含むことがあるため）。
    /// 6 は v0.6.1 の操作（前のアプリに戻る）を使うルールを含むファイル（v0.6.0 までの版では読まない）。
    /// 使っていない項目の分だけ低い番号で書く（スニペットフォルダだけなら v0.4 でも読める。フォルダの分けは無視される）。
    public static let currentFormatVersion = 6
    public static let baseFormatVersion = 1

    public var format: String
    public var formatVersion: Int
    /// 書き出した Work Keying の版（表示用）
    public var appVersion: String
    public var exportedAt: Date
    public var bindings: [ShortcutBinding]
    public var snippets: [Snippet]
    /// スニペットフォルダ（v0.5。v0.4 までのファイルには無く nil）
    public var snippetFolders: [SnippetFolder]?

    public init(appVersion: String, exportedAt: Date, bindings: [ShortcutBinding], snippets: [Snippet], snippetFolders: [SnippetFolder]? = nil) {
        format = Self.formatID
        formatVersion = bindings.contains(where: \.usesV061Features) ? 6 : bindings.contains(where: \.usesV06Features) ? 5 : bindings.contains(where: \.usesV051Features) ? 4
            : bindings.contains(where: \.usesV05Features) ? 3 : bindings.contains(where: \.usesV04Features) ? 2 : Self.baseFormatVersion
        self.appVersion = appVersion
        self.exportedAt = exportedAt
        self.bindings = bindings
        self.snippets = snippets
        self.snippetFolders = snippetFolders
    }
}

public enum SettingsTransfer {
    /// 読み込むファイルの大きさの上限
    public static let maxFileBytes = 2 * 1024 * 1024
    public static let maxBindings = 500
    public static let maxSnippets = 1000
    public static let maxTitleLength = 200
    public static let maxKeywordLength = 100
    public static let maxTags = 20
    public static let maxTagLength = 40
    /// アプリ名・Bundle ID などの短い文字列
    public static let maxFieldLength = 1024
    /// スニペット本文の上限（履歴の1件と同じ。JSON に書いたときの大きさ）
    public static let maxSnippetBodyBytes = ClipboardItem.maxTextJSONBytes

    /// 書き出すファイル名の候補（例: work-keying-settings-20261130.json）
    public static func suggestedFileName(now: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd"
        return "work-keying-settings-\(f.string(from: now)).json"
    }

    // MARK: 書き出し

    /// ルールとスニペットを JSON にする。アプリの場所（path）は書かない。URL スキームの許可も書かない。
    public static func export(settings: AppSettings, snippets: [Snippet], appVersion: String, now: Date = Date()) throws -> Data {
        let bindings = settings.bindings.map { b -> ShortcutBinding in
            var b = b
            if case .activateApp(let id, let name, _) = b.action { b.action = .activateApp(bundleID: id, name: name, path: "") }
            if case .cycleApps(var cfg) = b.action {
                cfg.apps = cfg.apps.map { CycleApp(bundleID: $0.bundleID, name: $0.name) }
                b.action = .cycleApps(cfg)
            }
            return b
        }
        let e = SettingsExport(appVersion: appVersion, exportedAt: now, bindings: bindings, snippets: snippets, snippetFolders: settings.snippetFolders)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        let data = try enc.encode(e)
        // 読み込みと同じ検証を掛ける（同じ版で読み込めないファイルは書き出さない。v0.3 レビュー 軽微8）
        if case .failure(let err) = parse(data) { throw err }
        return data
    }

    /// 書き出したファイルを、自分だけが読める 0600 で保存する（スニペット本文を含む平文のため。v0.3 レビュー 中7）。
    /// 一時ファイルを最初から 0600 で作り、名前を置き換える（既存のファイルを上書きするときも 0600 になる）。
    ///
    /// 保存先のフォルダに継承される ACL（共有フォルダの「everyone allow read」など）があると、作った時点のファイルに
    /// その ACL が付き、POSIX の 0600 だけではほかのユーザーが開ける。作った後で ACL を外しても、外す前に開かれた
    /// ファイル記述子は取り消せない（v0.3 第3回レビュー 中4）。そのため ACL を外すことはせず、**中身を1バイトも書く前に、
    /// 作った時点から自分だけのファイルであること（`isPrivateSinceCreation`）を確かめる。満たさない保存先には書かない。**
    public static func writeExport(_ data: Data, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, SecureFile.fileMode)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // ここまで何も書いていない。作成時点の状態を確かめる（ACL・権限は、確かめる前に変えない）
        guard isPrivateSinceCreation(fd) else {
            close(fd)
            unlink(tmp.path)
            throw ExportPermissionError()
        }
        var ok = fchmod(fd, SecureFile.fileMode) == 0 // umask で所有者の権限が削られていても 0600 にする（広げるのは所有者の分だけ）
        if ok {
            data.withUnsafeBytes { buf in
                var off = 0
                while off < buf.count {
                    let n = write(fd, buf.baseAddress! + off, buf.count - off)
                    if n <= 0 { ok = false; break }
                    off += n
                }
            }
            if fsync(fd) != 0 { ok = false }
        }
        close(fd)
        guard ok else {
            unlink(tmp.path)
            throw POSIXError(.EIO)
        }
        guard rename(tmp.path, url.path) == 0 else {
            let e = errno
            unlink(tmp.path)
            throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO)
        }
    }

    /// 書き出しで、自分だけが読める状態のファイルを作れなかった（作ったファイルに共有の ACL が継承される保存先など）。
    public struct ExportPermissionError: Error, LocalizedError {
        public init() {}
        public var errorDescription: String? {
            "この場所に作るファイルには、フォルダの共有の権限（ACL）が引き継がれるため、自分だけが読める状態で保存できません。書類フォルダなど別の場所に書き出してください"
        }
    }

    /// 開いたばかりのファイルが、作った時点から自分だけのものか。
    ///
    /// 条件: 自分が所有する通常のファイルで、グループ・その他の権限が無く、拡張 ACL の項目が1つも無い。
    /// このファイルの権限・ACL を変えられるのは所有者（と root）だけなので、作ってから何も変えずに確かめた時点で
    /// 条件を満たしていれば、作った時点から満たしている（その間にほかのユーザーが開けた時間帯は無い）。
    static func isPrivateSinceCreation(_ fd: Int32) -> Bool {
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid(), st.st_mode & 0o077 == 0 else { return false }
        return aclEntryCount(fd: fd) == 0
    }

    /// 拡張 ACL の項目の数（ACL が無ければ 0。読めなければ nil）。
    static func aclEntryCount(fd: Int32) -> Int? {
        guard let acl = acl_get_fd_np(fd, ACL_TYPE_EXTENDED) else { return errno == ENOENT ? 0 : nil }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        var n = 0
        var id = ACL_FIRST_ENTRY.rawValue
        while acl_get_entry(acl, id, &entry) == 0 {
            n += 1
            id = ACL_NEXT_ENTRY.rawValue
        }
        return n
    }

    /// 取り込むファイルを読む（v0.3 レビュー 中3）。リンクはたどらず、開いたファイル記述子で通常のファイルかを確かめ、
    /// 読むのは上限＋1バイトまで（大きいファイルを丸ごと読まない）。FIFO などで止まらないよう O_NONBLOCK で開く。
    /// メインスレッド以外から呼ぶ。
    public static func readImportFile(path: String) -> Result<Data, ImportError> {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return .failure(.unreadableFile) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return .failure(.unreadableFile) }
        guard st.st_size <= off_t(maxFileBytes) else { return .failure(.tooLarge) }
        let cap = maxFileBytes + 1
        var data = Data(count: cap)
        var total = 0
        let ok = data.withUnsafeMutableBytes { buf -> Bool in
            while total < cap {
                let n = read(fd, buf.baseAddress! + total, cap - total)
                if n < 0 { return false }
                if n == 0 { break }
                total += n
            }
            return true
        }
        guard ok else { return .failure(.unreadableFile) }
        guard total <= maxFileBytes else { return .failure(.tooLarge) } // 確かめた後に大きくなった
        data.count = total
        return .success(data)
    }

    // MARK: 読み込み（検証）

    public enum ImportError: Error, Equatable, Sendable {
        case tooLarge
        case notJSON
        case wrongFormat
        case unsupportedVersion(Int)
        case invalidContent
        case tooManyBindings
        case tooManySnippets
        case fieldTooLong(String)
        /// リンク・通常のファイルでない・読めない
        case unreadableFile
        /// 取り込んだ内容を保存できなかった（今の設定はそのまま）
        case saveFailed
        /// 途中まで保存した内容を元に戻せなかった（取り込み中の記録が残る。次の起動で、取り込み前の複製から戻す）
        case rollbackFailed([String])
        /// 取り込み中の記録を片付けられなかった（記録が残る。次の起動で、取り込み前の複製から戻す）
        case commitUnconfirmed([String])
        /// 前の取り込みが未解決のまま（取り込み中の記録が残っている。復旧か退避が済むまで、新しい取り込みを始めない）
        case unresolvedImport

        public var message: String {
            switch self {
            case .tooLarge: return "ファイルが大きすぎます（\(SettingsTransfer.maxFileBytes / 1024 / 1024) MB まで）"
            case .notJSON: return "JSON として読めないファイルです"
            case .wrongFormat: return "Work Keying の設定ファイルではありません"
            case .unsupportedVersion(let v): return "新しい版の Work Keying で書き出した設定です（形式 \(v)）。この版では読み込めません"
            case .invalidContent: return "設定ファイルの内容が壊れているか、この版が知らない操作を含んでいます"
            case .tooManyBindings: return "ルールが多すぎます（\(SettingsTransfer.maxBindings) 件まで）"
            case .tooManySnippets: return "スニペットが多すぎます（\(SettingsTransfer.maxSnippets) 件まで）"
            case .fieldTooLong(let f): return "長すぎる項目があります（\(f)）"
            case .unreadableFile: return "ファイルを読めませんでした（リンク・通常のファイルでないものは読み込みません）"
            case .saveFailed: return "取り込んだ内容を保存できなかったため、取り込みをやめました（今の設定はそのまま）"
            case .rollbackFailed(let b):
                return "取り込みを途中で保存できず、元にも戻せませんでした。次の起動で取り込み前の設定（\(b.joined(separator: "、"))）に戻します。それまで設定・スニペットの変更は保存しません"
            case .commitUnconfirmed(let b):
                return "取り込みを確定できませんでした（取り込み中の記録を片付けられません）。次の起動で取り込み前の設定（\(b.joined(separator: "、"))）に戻します。それまで設定・スニペットの変更は保存しません"
            case .unresolvedImport:
                return "前回の設定の取り込みが完了していないため、取り込めません（設定 › 一般 を確認してください）"
            }
        }
    }

    /// ファイルの中身を検証して読む。形式・版・件数・各項目の長さを確かめ、1つでも外れたら何も読まない。
    public static func parse(_ data: Data) -> Result<SettingsExport, ImportError> {
        guard data.count <= maxFileBytes else { return .failure(.tooLarge) }
        guard let obj = try? JSONSerialization.jsonObject(with: data), let dict = obj as? [String: Any] else {
            return .failure(.notJSON)
        }
        guard dict["format"] as? String == SettingsExport.formatID else { return .failure(.wrongFormat) }
        guard let version = dict["formatVersion"] as? Int else { return .failure(.wrongFormat) }
        guard version >= 1, version <= SettingsExport.currentFormatVersion else { return .failure(.unsupportedVersion(version)) }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        guard let e = try? dec.decode(SettingsExport.self, from: data) else { return .failure(.invalidContent) }
        guard e.bindings.count <= maxBindings else { return .failure(.tooManyBindings) }
        guard e.snippets.count <= maxSnippets else { return .failure(.tooManySnippets) }
        if (e.snippetFolders?.count ?? 0) > SnippetLibrary.maxFolders { return .failure(.fieldTooLong("スニペットフォルダ（\(SnippetLibrary.maxFolders) 個まで）")) }
        if let f = firstTooLongField(e) { return .failure(.fieldTooLong(f)) }
        return .success(e)
    }

    private static func firstTooLongField(_ e: SettingsExport) -> String? {
        for s in e.snippets {
            let name = "スニペット「\(s.title.count > 20 ? String(s.title.prefix(20)) + "…" : s.title)」"
            if s.title.count > maxTitleLength { return "\(name)のタイトル（\(maxTitleLength) 文字まで）" }
            if s.keyword.count > maxKeywordLength { return "\(name)のキーワード（\(maxKeywordLength) 文字まで）" }
            if s.tags.count > maxTags || s.tags.contains(where: { $0.count > maxTagLength }) {
                return "\(name)のタグ（\(maxTags) 個・各 \(maxTagLength) 文字まで）"
            }
            if ClipboardItem.jsonEscapedLength(s.body) > maxSnippetBodyBytes { return "\(name)の本文（\(maxSnippetBodyBytes / 1024) KB まで）" }
        }
        for b in e.bindings {
            switch b.action {
            case .activateApp(let id, let name, let path):
                if id.count > maxFieldLength || name.count > maxFieldLength || path.count > maxFieldLength { return "アプリ" }
            case .voiceInput(let v):
                if v.appName.count > maxFieldLength || v.bundleID.count > maxFieldLength { return "音声入力のアプリ" }
            case .openURL(let u):
                if u.count > URLActionPolicy.maxLength { return "URL" }
            case .cycleApps(let cfg):
                if cfg.apps.count > CycleAppsConfig.maxApps { return "巡回するアプリ（\(CycleAppsConfig.maxApps) 個まで）" }
                if cfg.apps.contains(where: { $0.bundleID.count > maxFieldLength || $0.name.count > maxFieldLength || $0.path.count > maxFieldLength }) {
                    return "巡回するアプリ"
                }
            default: break
            }
            if b.scope.apps.count > AppScope.maxApps { return "有効にするアプリの範囲（\(AppScope.maxApps) 個まで）" }
            if b.scope.apps.contains(where: { $0.bundleID.count > maxFieldLength || $0.name.count > maxFieldLength }) {
                return "有効にするアプリの範囲"
            }
        }
        return nil
    }

    // MARK: 取り込み方

    public enum ImportMode: String, CaseIterable, Identifiable, Sendable {
        /// 今のルールとスニペットを、ファイルの内容に置き換える
        case replace
        /// 今のルールとスニペットの後ろに足す（同じキーのルールは足さない）
        case merge
        public var id: String { rawValue }
        public var label: String {
            switch self {
            case .replace: return "置き換える"
            case .merge: return "今の設定に追加する"
            }
        }
    }

    /// 取り込みで変えた・外したものの件数（確認画面と完了の通知に出す）。
    public struct ImportReport: Equatable, Sendable {
        public var importedBindings = 0
        public var importedSnippets = 0
        /// ⌘V（予約キー）をトリガー・送出に使うため取り込まなかったルール
        public var skippedReserved = 0
        /// 修飾キーだけのトリガーなど、トリガーにできないため取り込まなかったルール
        public var skippedInvalidTrigger = 0
        /// 追加のとき、同じキーのルールが既にあるため取り込まなかったルール
        public var skippedDuplicateKeys = 0
        /// 開けない URL（file: など危険なスキーム・形式の誤り）のため、無効にして取り込んだルール
        public var disabledURLs = 0
        /// 無効にして取り込んだ独自スキームの URL（このマシンで同じスキームを許可していても、取り込んだ URL は
        /// 編集画面で確認して有効にするまで動かさない。v0.3 レビュー 中2）
        public var disabledCustomURLs: [String] = []
        /// 取り込んだ独自スキームのうち、このマシンでまだ許可していないもの（開くアプリを確認して許可するまで開かない）
        public var unapprovedSchemes: [String] = []
        /// 対象のスニペットがファイルにも今の設定にも無いため、無効にして取り込んだルール
        public var disabledMissingSnippets = 0
        /// 取り込まなかった、アプリの場所の指定（Bundle ID・アプリ名だけを使う）
        public var clearedAppPaths = 0

        public init() {}

        /// 確認画面・通知に出す文（変えたものが無ければ空）。
        public var notes: [String] {
            var n: [String] = []
            if skippedReserved > 0 { n.append("⌘V（手動の貼り付け用に予約）を使うルール \(skippedReserved) 件は取り込みません") }
            if skippedInvalidTrigger > 0 { n.append("トリガーにできないキー（修飾キーだけ）のルール \(skippedInvalidTrigger) 件は取り込みません") }
            if skippedDuplicateKeys > 0 { n.append("同じキーのルールが既にあるため \(skippedDuplicateKeys) 件は追加しません") }
            if disabledURLs > 0 { n.append("開けない URL（file: など）のルール \(disabledURLs) 件は無効にして取り込みます") }
            if !disabledCustomURLs.isEmpty {
                let shown = disabledCustomURLs.prefix(5).map { $0.count > 60 ? String($0.prefix(60)) + "…" : $0 }
                n.append("独自スキームの URL \(disabledCustomURLs.count) 件は無効にして取り込みます（\(shown.joined(separator: "、"))\(disabledCustomURLs.count > 5 ? " ほか" : "")）。編集画面で URL と開くアプリを確認してから有効にしてください")
            }
            if !unapprovedSchemes.isEmpty {
                n.append("独自スキーム（\(unapprovedSchemes.map { $0 + ":" }.joined(separator: "、"))）はこのマシンで未許可です。許可するまで開きません")
            }
            if disabledMissingSnippets > 0 { n.append("対象のスニペット・フォルダが無いルール \(disabledMissingSnippets) 件は無効にして取り込みます") }
            if clearedAppPaths > 0 { n.append("アプリの場所の指定 \(clearedAppPaths) 件は取り込まず、Bundle ID・アプリ名で探します") }
            return n
        }
    }

    public struct ImportPlan: Sendable {
        /// 取り込んだ後のルール（今のルールを含む全体）
        public var bindings: [ShortcutBinding]
        /// 取り込んだ後のスニペット（今のスニペットを含む全体）
        public var snippets: [Snippet]
        public var report: ImportReport
        /// 取り込んだ後のスニペットフォルダ（v0.5）
        public var snippetFolders: [SnippetFolder]

        public init(bindings: [ShortcutBinding], snippets: [Snippet], report: ImportReport, snippetFolders: [SnippetFolder]) {
            self.bindings = bindings
            self.snippets = snippets
            self.report = report
            self.snippetFolders = snippetFolders
        }
    }

    /// 検証済みの内容を、今の設定にどう取り込むかを決める（今の設定はまだ変えない）。
    ///
    /// - ⌘V（予約キー）をトリガー・送出に使うルール、修飾キーだけのトリガーは取り込まない
    /// - URL スキームの許可は取り込まない（ファイルに書いてあっても読まない）。独自スキームは未許可として取り込む。
    ///   開けない URL（file:・javascript: など）は無効にして取り込む
    /// - アプリの場所（path）は取り込まない（Bundle ID・アプリ名で探す）
    /// - ID が重なるルール・スニペットには新しい ID を振り、スニペットを指すルールの参照も付け替える
    public static func plan(_ e: SettingsExport, current settings: AppSettings, currentSnippets: [Snippet], mode: ImportMode) -> ImportPlan {
        var report = ImportReport()

        // スニペットフォルダ（v0.5）: 追加のときは同じ名前の今のフォルダに合わせる。ファイルに無い（v0.4 まで）なら、
        // 今のフォルダのまま（取り込んだスニペットは未分類）
        var folders = mode == .merge || e.snippetFolders == nil ? settings.snippetFolders : []
        let folderRemap = SnippetTransfer.mergeFolders(e.snippetFolders ?? [], into: &folders)

        // スニペット: ファイルの中・今の設定（追加のとき）と ID が重なれば振り直す
        var usedSnippetIDs = mode == .merge ? Set(currentSnippets.map(\.id)) : []
        var remap: [UUID: UUID] = [:]
        var imported: [Snippet] = []
        for var s in e.snippets {
            let original = s.id
            if usedSnippetIDs.contains(s.id) { s.id = UUID() }
            usedSnippetIDs.insert(s.id)
            if remap[original] == nil { remap[original] = s.id }
            s.tags = Snippet.normalizedTags(s.tags)
            s.folderID = s.folderID.flatMap { folderRemap[$0] }
            imported.append(s)
        }
        let finalSnippets = (mode == .merge ? currentSnippets : []) + imported
        let snippetIDs = Set(finalSnippets.map(\.id))
        report.importedSnippets = imported.count

        let base = mode == .merge ? settings.bindings : []
        var usedBindingIDs = Set(base.map(\.id))
        var usedCombos = Set(base.map(\.combo))
        var bindings = base
        for var b in e.bindings {
            if ShortcutValidator.isReserved(b.combo) || b.action.sentCombos.contains(where: ShortcutValidator.isReserved) {
                report.skippedReserved += 1
                continue
            }
            if case .voiceInput(let v) = b.action, ShortcutValidator.isReserved(v.key) {
                report.skippedReserved += 1
                continue
            }
            if b.combo.isModifierKeyOnly {
                report.skippedInvalidTrigger += 1
                continue
            }
            if mode == .merge, usedCombos.contains(b.combo) {
                report.skippedDuplicateKeys += 1
                continue
            }
            if usedBindingIDs.contains(b.id) { b.id = UUID() }
            switch b.action {
            case .activateApp(let id, let name, let path):
                if !path.isEmpty {
                    report.clearedAppPaths += 1
                    b.action = .activateApp(bundleID: id, name: name, path: "")
                }
            case .cycleApps(var cfg):
                let withPath = cfg.apps.filter { !$0.path.isEmpty }.count
                if withPath > 0 {
                    report.clearedAppPaths += withPath
                    cfg.apps = cfg.apps.map { CycleApp(bundleID: $0.bundleID, name: $0.name) }
                    b.action = .cycleApps(cfg)
                }
            case .openURL(let raw):
                switch URLActionPolicy.validate(raw) {
                case .failure:
                    b.enabled = false
                    report.disabledURLs += 1
                case .success(let url):
                    let scheme = url.scheme?.lowercased() ?? ""
                    if !URLActionPolicy.webSchemes.contains(scheme) {
                        // 独自スキームは、既存の許可があっても無効にして取り込む（許可は URL ごとの確認ではないため）
                        if b.enabled { report.disabledCustomURLs.append(raw) }
                        b.enabled = false
                        let approved = settings.urlSchemeApprovals.contains { $0.scheme == scheme && $0.isUsable }
                        if !approved, !report.unapprovedSchemes.contains(scheme) { report.unapprovedSchemes.append(scheme) }
                    }
                }
            case .expandSnippet(let id):
                let target = remap[id] ?? id
                b.action = .expandSnippet(id: target)
                if !snippetIDs.contains(target) {
                    b.enabled = false
                    report.disabledMissingSnippets += 1
                }
            case .openSnippetFolder(let id):
                let target = folderRemap[id] ?? id
                b.action = .openSnippetFolder(id: target)
                if !folders.contains(where: { $0.id == target }) {
                    b.enabled = false
                    report.disabledMissingSnippets += 1
                }
            default: break
            }
            usedBindingIDs.insert(b.id)
            usedCombos.insert(b.combo)
            bindings.append(b)
            report.importedBindings += 1
        }
        return ImportPlan(bindings: bindings, snippets: finalSnippets, report: report, snippetFolders: folders)
    }

    /// 取り込みを設定に反映する。URL スキームの許可・ほかの設定は変えない。
    public static func apply(_ plan: ImportPlan, to settings: inout AppSettings, snippets: inout [Snippet]) {
        settings.bindings = plan.bindings
        settings.snippetFolders = plan.snippetFolders
        snippets = plan.snippets
    }
}

public extension DataStore {
    /// 取り込みの前に、今の settings.json と snippets.json を `<名前>.backup-before-import-<日時>` に複製する。
    /// まだ無いファイルは複製しない。読めない・複製できないファイルが1つでもあれば nil（取り込みをやめる）。
    func backupBeforeImport(now: Date = Date()) -> [String]? {
        guard isAvailable else { return nil }
        var made: [String] = []
        for name in [DataPaths.settingsName, DataPaths.snippetsName] {
            switch read(name) {
            case .missing: continue
            case .unreadable: return nil
            case .data:
                guard let b = backupFile(name, label: "before-import", now: now) else { return nil }
                made.append(b)
            }
        }
        return made
    }
}

// MARK: - 取り込みの確定と、途中で止まったときの復旧（v0.3 第2回レビュー 中1・第3回レビュー 中1・中2）

/// 取り込み中の記録（`import-in-progress.json`）。2つのファイルを置き換える前に書き、両方を確定したら片付ける。
///
/// 不変条件: **片付いていない記録（`committed` でない・読めない記録）が保存先に残っている間は、設定とスニペットを
/// 保存しない・新しい取り込みを始めない**（`DataStore.hasUnresolvedImport`）。次の起動の復旧が取り込み前の複製に
/// 戻すので、その間に受け付けた保存は消えてしまうため。残っている記録は、次の起動の復旧か、利用者による退避で片付ける。
public struct ImportJournal: Codable, Equatable, Sendable {
    public var settingsBackup: String
    public var snippetsBackup: String
    /// 片付け済みの印（記録を消せなかったときに、消す代わりに書く）。この印のある記録では復旧せず、保存も止めない
    public var committed: Bool

    public init(settingsBackup: String, snippetsBackup: String, committed: Bool = false) {
        self.settingsBackup = settingsBackup
        self.snippetsBackup = snippetsBackup
        self.committed = committed
    }

    /// 記録に書かれた複製の名前が、取り込み前の複製として正しいか（手で書き換えられた記録で別のファイルを使わない）。
    var isValid: Bool {
        func ok(_ n: String, _ base: String) -> Bool { n.hasPrefix(base + ".backup-before-import-") && !n.contains("/") }
        return ok(settingsBackup, DataPaths.settingsName) && ok(snippetsBackup, DataPaths.snippetsName)
    }
}

public enum ImportRecovery: Equatable, Sendable {
    /// 途中で止まった取り込みは無い
    case none
    /// 途中で止まった取り込みを、取り込み前の設定に戻した
    case restored
    /// 途中で止まった取り込みの記録があるが、復旧を完了できなかった（記録は残る。残っている間は設定・スニペットを保存しない）
    case failed
}

public struct CommittedImport: Sendable {
    public var settings: AppSettings
    public var snippets: [Snippet]
    /// 取り込み前の複製
    public var backups: [String]
}

public extension DataStore {
    static let importJournalName = "import-in-progress.json"

    /// 未解決の取り込みがあるか: 取り込み中の記録が保存先に残っていて、片付け済みの印が無い（読めない記録も未解決）。
    /// true の間、`saveSettings` / `saveSnippets` は書かず、`commitImport` は始めない。
    var hasUnresolvedImport: Bool {
        guard isAvailable else { return false }
        switch read(Self.importJournalName) {
        case .missing: return false
        case .unreadable: return true
        case .data(let d): return (try? JSONDecoder().decode(ImportJournal.self, from: d))?.committed != true
        }
    }

    /// 取り込みを2つのファイルに確定する。成功を返すのは、次の起動でも「確定済み」と分かる状態にできたときだけ。
    ///
    /// 0. 未解決の取り込みが残っていれば始めない（`unresolvedImport`）
    /// 1. 両方のファイルがあることを確かめ（無ければ今の値で作り）、取り込み前の複製を作る
    /// 2. 取り込み中の記録を書く（以後、途中で終了しても次の起動で両方を複製から戻す）
    /// 3. スニペット → 設定の順に保存する。設定を保存できなければスニペットを元に戻す。戻せなければ記録を残して
    ///    `rollbackFailed`（次の起動で戻す）
    /// 4. 記録を片付ける（消す。消せなければ片付け済みの印に書き換える）。**片付けられたときだけ成功**を返す
    ///    （呼び出し側は、その後で一度にメモリとキーの登録を切り替える）。片付けられなければ `commitUnconfirmed`
    ///    （記録が残るので、次の起動で取り込み前に戻る。メモリ上の値も切り替えない）
    ///
    /// 失敗のうち `rollbackFailed` / `commitUnconfirmed` では記録が残り、`hasUnresolvedImport` が true になる。
    /// saveSettings / saveSnippets はテストで失敗を起こすためのもの（省略時はこの保存先に保存する）。
    func commitImport(_ plan: SettingsTransfer.ImportPlan, settings: AppSettings, snippets: [Snippet], now: Date = Date(),
                      saveSettings: ((AppSettings) -> Bool)? = nil, saveSnippets: (([Snippet]) -> Bool)? = nil)
        -> Result<CommittedImport, SettingsTransfer.ImportError> {
        // 記録を書いた後の保存は、未解決の間の保存を止める窓口（saveSettings / saveSnippets）を通さない
        let putSettings = saveSettings ?? { self.save($0, DataPaths.settingsName) }
        let putSnippets = saveSnippets ?? { self.save($0, DataPaths.snippetsName) }
        guard isAvailable else { return .failure(.saveFailed) }
        // 0. 未解決の記録を、新しい記録で上書きしない
        guard !hasUnresolvedImport else { return .failure(.unresolvedImport) }
        // 1. 複製（無いファイルは今の値で先に作り、必ず両方の複製がある状態にする）
        if read(DataPaths.settingsName) == .missing, !self.saveSettings(settings) { return .failure(.saveFailed) }
        if read(DataPaths.snippetsName) == .missing, !self.saveSnippets(snippets) { return .failure(.saveFailed) }
        guard let sb = backupFile(DataPaths.settingsName, label: "before-import", now: now),
              let nb = backupFile(DataPaths.snippetsName, label: "before-import", now: now) else { return .failure(.saveFailed) }
        // 2. 取り込み中の記録
        let journal = ImportJournal(settingsBackup: sb, snippetsBackup: nb)
        guard writeJournal(journal) else { return .failure(.saveFailed) }
        // 3. 確定
        var newSettings = settings
        var newSnippets = snippets
        SettingsTransfer.apply(plan, to: &newSettings, snippets: &newSnippets)
        guard putSnippets(newSnippets) else {
            // 2つのファイルは取り込み前のまま
            return .failure(settleJournal(journal) ? .saveFailed : .commitUnconfirmed([sb, nb]))
        }
        guard putSettings(newSettings) else {
            guard putSnippets(snippets) else { return .failure(.rollbackFailed([sb, nb])) } // 記録は残す（次の起動で戻す）
            return .failure(settleJournal(journal) ? .saveFailed : .commitUnconfirmed([sb, nb]))
        }
        // 4. 記録を片付けられたときだけ成功（片付けられなければ、次の起動で取り込み前に戻る）
        guard settleJournal(journal) else { return .failure(.commitUnconfirmed([sb, nb])) }
        return .success(CommittedImport(settings: newSettings, snippets: newSnippets, backups: [sb, nb]))
    }

    /// 起動時（設定を読み込む前）に呼ぶ。途中で止まった取り込みがあれば、取り込み前の複製から両方のファイルを戻す。
    /// 戻して記録を片付けられたときだけ `restored`。どこかで失敗したら記録を残して `failed`（次の起動でもう一度戻す。
    /// 記録が残っている間は設定・スニペットを保存しないので、何度やり直しても同じ結果になる）。
    func recoverInterruptedImport() -> ImportRecovery {
        guard isAvailable else { return .none }
        switch read(Self.importJournalName) {
        case .missing: return .none
        case .unreadable: return .failed
        case .data(let d):
            guard let j = try? JSONDecoder().decode(ImportJournal.self, from: d) else { return .failed }
            if j.committed {
                _ = removeFile(Self.importJournalName) // 片付け済みの印。消せなくても復旧せず、保存も止めない
                return .none
            }
            guard j.isValid, case .data(let st) = read(j.settingsBackup), case .data(let sn) = read(j.snippetsBackup),
                  write(sn, name: DataPaths.snippetsName), write(st, name: DataPaths.settingsName),
                  settleJournal(j) else { return .failed }
            return .restored
        }
    }

    /// 取り込み中の記録を片付ける: 消す。消せなければ、片付け済みの印に書き換える。どちらもできなければ false
    /// （記録が未解決のまま残る）。2つのファイルが「確定した」か「取り込み前のまま・取り込み前に戻した」状態で呼ぶ。
    internal func settleJournal(_ j: ImportJournal) -> Bool {
        if removeFile(Self.importJournalName) { return true }
        var settled = j
        settled.committed = true
        return writeJournal(settled)
    }

    internal func writeJournal(_ j: ImportJournal) -> Bool {
        guard let d = try? JSONEncoder().encode(j) else { return false }
        return write(d, name: Self.importJournalName)
    }
}
