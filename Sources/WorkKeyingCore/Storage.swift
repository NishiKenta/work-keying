import Darwin
import Foundation

// MARK: - データ置き場（固定）

/// データ置き場。v0.1 は `~/Library/Application Support/WorkKeying` に固定する。
///
/// 保存先の変更（環境変数 `WORK_KEYING_DATA_DIR`・共有フォルダの指定）は v0.1 の範囲外。
/// アプリが所有しないフォルダには書かない。
public struct DataPaths: Equatable, Sendable {
    public let root: URL
    public static let settingsName = "settings.json"
    public static let historyName = "history.json"
    public static let snippetsName = "snippets.json"
    /// ToDo（v0.6.0。Markdown 同期が OFF のときの保存先）
    public static let todosName = "todos.json"
    /// 削除予定・未確定の画像の記録（HistoryPersister）。
    /// 保存先のロックに対応する前の版は `pending-images.json` を使っていた。名前を変えたので、ロックに対応していない
    /// 旧版が同じ保存先で動いても、この版の取り込み中の画像を台帳から知って消すことはない。
    public static let pendingImagesName = "pending-images-v2.json"
    /// ロックに対応する前の版の台帳。読まない・書かない・消さない（旧版が取り込み中の画像を、この版が消さないため）。
    public static let legacyPendingImagesName = "pending-images.json"
    public static let imagesName = "images"
    public var settings: URL { root.appendingPathComponent(Self.settingsName) }
    public var history: URL { root.appendingPathComponent(Self.historyName) }
    public var snippets: URL { root.appendingPathComponent(Self.snippetsName) }
    public var todos: URL { root.appendingPathComponent(Self.todosName) }
    public var images: URL { root.appendingPathComponent(Self.imagesName, isDirectory: true) }

    /// テスト・見本データ用。アプリ本体は `default()` か `demo()` だけを使う。
    public init(root: URL) { self.root = root }

    /// アプリ専用の固定の場所。環境変数などでは変えられない。
    public static func `default`() -> DataPaths {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return DataPaths(root: base.appendingPathComponent("WorkKeying", isDirectory: true))
    }

    /// `--demo`（スクリーンショット用）の見本データ置き場。毎回新しい名前の一時ディレクトリで、既存のものには触れない。
    public static func demo() -> DataPaths {
        DataPaths(root: FileManager.default.temporaryDirectory
            .appendingPathComponent("work-keying-demo-\(UUID().uuidString)", isDirectory: true))
    }
}

/// アプリが所有を確認できたディレクトリ。書き込み・削除はここだけで行う。
public struct DataOwnership: Equatable, Sendable {
    public var root: Bool
    public var images: Bool
    public init(root: Bool, images: Bool) {
        self.root = root
        self.images = images
    }
}

// MARK: - 確認済みディレクトリ（fd 基準の操作）

/// 所有を確認したディレクトリをファイルディスクリプタで保持し、以後の読み書き・削除はすべてこの fd を基準に行う。
///
/// パスを毎回たどり直さないので、確認した後にパスがリンクや別のディレクトリに差し替えられても、
/// 差し替え先には書かない（確認したディレクトリが消されていれば操作は失敗する）。
/// ファイルは `O_NOFOLLOW` で開き、実ファイルの種類と所有者を確かめてから使う。
public final class OwnedDirectory: @unchecked Sendable {
    let fd: Int32

    private init(fd: Int32) { self.fd = fd }
    deinit { close(fd) } // 閉じるとロックも外れる（プロセスが終了・異常終了したときも OS が外す）

    /// このディレクトリを排他ロックする（`flock`）。ロックは、この fd を閉じるまで続く。
    ///
    /// ロックは開いたファイルごとに付くので、別のプロセスだけでなく、同じプロセスで同じディレクトリを
    /// もう一度開いたものとも排他になる。戻り値: 取れた / ほかが使用中 / ロックできない（対応していないボリュームなど）。
    ///
    /// ほかが使用中のときは、waitUpTo 秒まで短い間隔で取り直す。直前まで使っていた側の解放（終了した直後の
    /// 起動し直しや、子プロセスの起動の瞬間に fd が一時的に複製されている間）を待つためで、待っても取れなければ使用中。
    public enum LockResult: Equatable, Sendable { case acquired, heldByAnother, failed }
    public func lockExclusive(waitUpTo: TimeInterval = 0) -> LockResult {
        let deadline = Date().addingTimeInterval(waitUpTo)
        while true {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return .acquired }
            guard errno == EWOULDBLOCK else { return .failed }
            guard Date() < deadline else { return .heldByAnother }
            usleep(10_000)
        }
    }

    /// 末端がリンクでない、自分が所有するディレクトリとして開く。無ければ 0700 で作る。権限を 0700 にできなければ使わない。
    public static func open(path: String) -> OwnedDirectory? {
        open(path: path, enforcingMode: true)
    }

    /// enforcingMode が false のときは、種類と所有者だけを確かめ、権限は変えない（ロックを取る前に開く用。
    /// ロックを取れたら `enforceMode()` で 0700 にする。ロックを取れない側が保存先の権限を書き換えないため）。
    /// 無いときに作るディレクトリは、最初から 0700。
    public static func open(path: String, enforcingMode: Bool) -> OwnedDirectory? {
        var fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0, errno == ENOENT {
            let parent = (path as NSString).deletingLastPathComponent
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
            guard mkdir(path, SecureFile.directoryMode) == 0 || errno == EEXIST else { return nil }
            fd = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        }
        return enforcingMode ? verified(fd) : owned(fd)
    }

    /// 権限を 0700 にする（ロックを取った後に呼ぶ）。できなければ false（このディレクトリは使わない）。
    public func enforceMode() -> Bool {
        var st = stat()
        return fchmod(fd, SecureFile.directoryMode) == 0 && fstat(fd, &st) == 0 && (st.st_mode & 0o777) == SecureFile.directoryMode
    }

    /// 自分が所有する実ディレクトリか（権限は変えない）。
    private static func owned(_ fd: Int32) -> OwnedDirectory? {
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid() else {
            close(fd)
            return nil
        }
        return OwnedDirectory(fd: fd)
    }

    /// このディレクトリの中の子ディレクトリとして開く（無ければ作る）。
    public func openChild(_ name: String) -> OwnedDirectory? {
        var child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if child < 0, errno == ENOENT {
            guard mkdirat(fd, name, SecureFile.directoryMode) == 0 || errno == EEXIST else { return nil }
            child = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        }
        return Self.verified(child)
    }

    private static func verified(_ fd: Int32) -> OwnedDirectory? {
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == getuid(),
              fchmod(fd, SecureFile.directoryMode) == 0,
              fstat(fd, &st) == 0, (st.st_mode & 0o777) == SecureFile.directoryMode else {
            close(fd)
            return nil
        }
        return OwnedDirectory(fd: fd)
    }

    public enum FileRead: Equatable, Sendable {
        case missing
        case data(Data)
        /// 読めない（リンク・通常のファイルでない・他人のファイル・入出力エラー・大きすぎる）
        case unreadable
    }

    /// 自分が所有する通常のファイルだけを読む（リンクはたどらない）。
    public func read(_ name: String, maxBytes: Int) -> FileRead {
        // O_NONBLOCK: FIFO などで開く時点で止まらないようにし、開いた fd で種類を確かめる（通常のファイルでは影響しない）
        let f = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if f < 0 { return errno == ENOENT ? .missing : .unreadable }
        defer { close(f) }
        var st = stat()
        guard fstat(f, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid(),
              st.st_size >= 0, Int(st.st_size) <= maxBytes else { return .unreadable }
        var data = Data(count: Int(st.st_size))
        var off = 0
        let ok = data.withUnsafeMutableBytes { buf -> Bool in
            while off < buf.count {
                let n = Darwin.read(f, buf.baseAddress! + off, buf.count - off)
                if n < 0 { return false }
                if n == 0 { break }
                off += n
            }
            return true
        }
        guard ok else { return .unreadable }
        data.count = off
        return .data(data)
    }

    /// 0600 の一時ファイルに書いて、同じディレクトリの中で名前を置き換える。
    public func write(_ data: Data, name: String) throws {
        let tmp = ".\(name).\(UUID().uuidString).tmp"
        let f = openat(fd, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, SecureFile.fileMode)
        guard f >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var ok = true
        data.withUnsafeBytes { buf in
            var off = 0
            while off < buf.count {
                let n = Darwin.write(f, buf.baseAddress! + off, buf.count - off)
                if n <= 0 { ok = false; break }
                off += n
            }
        }
        if fsync(f) != 0 { ok = false }
        close(f)
        guard ok, renameat(fd, tmp, fd, name) == 0 else {
            let e = errno
            unlinkat(fd, tmp, 0)
            throw POSIXError(POSIXErrorCode(rawValue: ok ? e : EIO) ?? .EIO)
        }
    }

    public enum RemoveResult: Equatable, Sendable {
        case removed
        /// もう無い（削除済み）
        case missing
        /// 消せなかった（ロック・権限・通常のファイルでない・他人のファイル）。後でもう一度試す
        case failed
    }

    /// 自分が所有する通常のファイルだけを消す（ディレクトリ・リンク先には触れない。再帰削除はしない）。
    /// 「消した」「もう無い」「消せなかった」を区別して返す。公開しない（アプリから消す経路は HistoryPersister だけ）。
    func removeFileResult(_ name: String) -> RemoveResult {
        var st = stat()
        guard fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT ? .missing : .failed }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid() else { return .failed }
        if unlinkat(fd, name, 0) == 0 { return .removed }
        return errno == ENOENT ? .missing : .failed
    }

    /// 既存の名前を上書きせずに、ファイルの中身を別名へ複製する（移行前のバックアップ用）。
    public func copyNoReplace(_ from: String, to: String, maxBytes: Int) -> Bool {
        guard case .data(let d) = read(from, maxBytes: maxBytes) else { return false }
        let tmp = ".\(to).\(UUID().uuidString).tmp"
        do { try write(d, name: tmp) } catch { return false }
        if renameNoReplace(tmp, to: to) { return true }
        unlinkat(fd, tmp, 0)
        return false
    }

    /// 自分が所有する通常のファイルを 0600 にする（リンクはたどらない）。
    public func secure(_ name: String) {
        let f = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard f >= 0 else { return }
        defer { close(f) }
        var st = stat()
        guard fstat(f, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid() else { return }
        fchmod(f, SecureFile.fileMode)
    }

    /// 既存の名前を上書きせずに名前を変える（読めないファイルの退避用）。
    public func renameNoReplace(_ from: String, to: String) -> Bool {
        renameatx_np(fd, from, fd, to, UInt32(RENAME_EXCL)) == 0
    }

    /// 中にある名前の一覧（このディレクトリの fd から読む）。
    /// 一覧を取れなかった（権限・入出力エラー）ときは nil。「空」と「分からない」を区別する。
    public func fileNames() -> [String]? {
        let d = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NONBLOCK)
        guard d >= 0 else { return nil }
        guard let dir = fdopendir(d) else { close(d); return nil }
        defer { closedir(dir) }
        var names: [String] = []
        while true {
            errno = 0
            guard let ent = readdir(dir) else {
                if errno != 0 { return nil } // 途中で読めなくなった（最後まで読めたときは errno が 0 のまま）
                break
            }
            let name = withUnsafePointer(to: ent.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names.sorted()
    }
}

public enum DataDirectory {
    /// データ置き場を用意して所有を判定し、アプリのファイルの権限を移行する（テスト・診断用。アプリ本体は DataStore を使う）。
    @discardableResult
    public static func prepare(_ paths: DataPaths) -> DataOwnership {
        DataStore(paths: paths).ownership
    }
}

// MARK: - 読み込みの結果

/// 保存ファイルの読み込み結果。「まだ無い」と「あるのに読めない」を区別する。
public enum StoredLoad<Value: Sendable>: Sendable {
    /// ファイルが無い（初回）。既定値で始めて保存してよい。
    case missing
    case loaded(Value)
    /// ファイルはあるが読めない・解釈できない。上書きせず、関連する掃除もしない。
    case unreadable
    /// 保存先そのものを使えない。
    case unavailable

    public var value: Value? {
        if case .loaded(let v) = self { return v }
        return nil
    }

    /// このファイルに書いてよいか（読めないファイルを上書きしない）。
    public var writable: Bool {
        switch self {
        case .missing, .loaded: return true
        case .unreadable, .unavailable: return false
        }
    }
}

// MARK: - 保存の窓口

/// 設定・履歴・スニペット・画像の読み書きと削除の唯一の窓口。
///
/// 起動時に所有を確認したディレクトリを fd で保持し、所有できない場所は使わない（読み込まず、書かず、消さない）。
///
/// **1つの保存先を同時に使えるのは DataStore 1つだけ。** 作るときに保存先のディレクトリを排他ロック（`flock`）し、
/// 取れなければ（別のプロセス、または同じプロセスの別の DataStore が使用中）この DataStore は保存先を使わない
/// （読み込まず、書かず、消さない。`lockedByAnotherInstance` が true になる）。ロックは DataStore を解放するか、
/// プロセスが終了するまで続く。履歴・画像・台帳を2つのプロセスが同時に更新することは無い。
public final class DataStore: Sendable {
    public let paths: DataPaths
    private let rootDir: OwnedDirectory?
    private let imagesDir: OwnedDirectory?
    /// 保存先をほかの DataStore（別のプロセスの Work Keying など）が使用中で、この DataStore は使えない。
    public let lockedByAnotherInstance: Bool
    /// 読み書きする JSON の上限（読み込みでは超えたら読めないものとして扱い、書き込みでは超えるなら書かない）
    public static let maxJSONBytes = 256 * 1024 * 1024
    /// 読めないファイルを退避するときの接尾辞
    public static let unreadableMarker = ".unreadable-"

    /// この保存先で使う JSON の上限（読み書きで同じ値。テストでは小さくできる）
    public let jsonLimit: Int
    /// 保存先が使用中のときに、解放を待つ時間（秒）。これを過ぎても取れなければ、使用中として扱う
    public static let lockWait: TimeInterval = 0.5

    public init(paths: DataPaths, jsonLimit: Int = DataStore.maxJSONBytes) {
        self.paths = paths
        self.jsonLimit = jsonLimit
        // 権限を変えずに開き、何かを読む・書く・権限を直す前にロックを取る。取れなければ、この保存先には一切触れない
        // （権限の補正もしない。v0.2 第5回レビュー 軽微1）
        let opened = OwnedDirectory.open(path: paths.root.path, enforcingMode: false)
        let lock = opened?.lockExclusive(waitUpTo: Self.lockWait)
        lockedByAnotherInstance = lock == .heldByAnother
        // ロックを取れたら 0700 にする。できなければ使わない（ロックは fd を閉じると外れる）
        let root = lock == .acquired && opened?.enforceMode() == true ? opened : nil
        rootDir = root
        imagesDir = root?.openChild(DataPaths.imagesName)
        if let root {
            for n in [DataPaths.settingsName, DataPaths.historyName, DataPaths.snippetsName, DataPaths.pendingImagesName, DataPaths.todosName] {
                root.secure(n)
            }
        }
        if let imagesDir {
            for n in imagesDir.fileNames() ?? [] where ImageJanitor.isManagedFileName(n) { imagesDir.secure(n) }
        }
    }

    public var ownership: DataOwnership { DataOwnership(root: rootDir != nil, images: imagesDir != nil) }
    /// 設定・履歴・スニペットを保存できるか。false ならアプリ終了で消える（メモリ上だけで動く）。
    public var isAvailable: Bool { rootDir != nil }
    /// 画像を保存できるか。
    public var imagesAvailable: Bool { imagesDir != nil }

    public func loadSettings() -> StoredLoad<AppSettings> { load(DataPaths.settingsName) }
    public func loadSnippets() -> StoredLoad<[Snippet]> { load(DataPaths.snippetsName) }
    public func loadHistory() -> StoredLoad<ClipboardHistory> { load(DataPaths.historyName) }
    /// ToDo（v0.6.0）。ToDo の上限（1000 件 × 500 文字）に見合う 8 MiB を上限にする（超えたら読めないものとして扱う）
    public func loadTodos() -> StoredLoad<TodoList> {
        guard let rootDir else { return .unavailable }
        switch rootDir.read(DataPaths.todosName, maxBytes: min(jsonLimit, Self.maxTodosBytes)) {
        case .missing: return .missing
        case .unreadable: return .unreadable
        case .data(let d):
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            guard let v = try? dec.decode(TodoList.self, from: d) else { return .unreadable }
            return .loaded(v)
        }
    }
    /// ToDo を 0600 の一時ファイルに書いて名前を置き換える（原子保存）。
    @discardableResult public func saveTodos(_ v: TodoList) -> Bool {
        guard let rootDir else { return false }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(v), data.count <= min(jsonLimit, Self.maxTodosBytes) else { return false }
        do { try rootDir.write(data, name: DataPaths.todosName); return true } catch { return false }
    }
    public static let maxTodosBytes = 8 * 1024 * 1024

    /// 保存先にある履歴ファイルが参照する画像（照合キー）。画像を消す直前に、消してよいかを確かめるために使う。
    ///
    /// 対象は、保存先の直下にある、名前に `history` を含むファイルすべて（大文字・小文字を区別しない。
    /// `history.json`、その複製・退避 `history.json.*`、手で作った写しなど）。
    /// 次のどれか1つでも当てはまれば nil を返す（どの画像が使われているか確かめられないので、呼び出し側は何も消さない）:
    /// 保存先を使えない・一覧を取れない・読めないファイルがある・JSON として解釈できないファイルがある。
    public func imageKeysInHistoryFiles() -> Set<UUID>? {
        guard let rootDir, let files = rootDir.fileNames() else { return nil }
        var keys = Set<UUID>()
        for file in files where Self.isHistoryFileName(file) {
            // 一覧にあったのに読めない・消えたファイルも「確かめられない」に含める
            guard case .data(let d) = rootDir.read(file, maxBytes: jsonLimit),
                  let found = Self.imageKeys(inHistoryJSON: d) else { return nil }
            keys.formUnion(found)
        }
        return keys
    }

    /// 履歴（の複製・退避・写し）として扱うファイル名か。名前に `history` を含むもの（大文字・小文字を区別しない）。
    static func isHistoryFileName(_ name: String) -> Bool {
        name.range(of: "history", options: .caseInsensitive) != nil
    }

    /// 履歴の JSON が名前を含む画像の照合キー。確かめられないデータ（UTF-8 でない・JSON として解釈できない）は nil。
    ///
    /// - UTF-16 / UTF-32 の JSON は必ず NUL を含むので、NUL を含むデータは対象外にする（UTF-8 のテキストとして探せない）
    /// - JSON のどの位置にあるか（キー名・入れ子・重複したキー）は見ない。テキスト全体から探すので、
    ///   JSON の読み取り方の違いで参照を見落とさない。`\u002e` のような `\uXXXX` 表記は文字に戻してから探す
    static func imageKeys(inHistoryJSON data: Data) -> Set<UUID>? {
        let hasNUL = data.withUnsafeBytes { buf in buf.baseAddress.map { memchr($0, 0, buf.count) != nil } ?? false }
        guard !hasNUL, let text = String(data: data, encoding: .utf8),
              (try? JSONSerialization.jsonObject(with: data)) != nil else { return nil }
        return imageKeys(inText: unescapingASCII(text))
    }

    private static let unicodeEscape = try! NSRegularExpression(pattern: "\\\\u([0-9A-Fa-f]{4})")
    private static let imageName = try! NSRegularExpression(
        pattern: "([0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12})\\.[Pp][Nn][Gg]")

    /// JSON の `\uXXXX` 表記のうち ASCII の文字を、その文字に戻す。
    ///
    /// 画像ファイル名（UUID.png）の文字はすべて ASCII で、JSON でほかの書き方ができるのは `\uXXXX` だけなので、
    /// これで「JSON として読むと UUID.png になる文字列」は必ず元の綴りで現れる。文字列の区切りは見ない
    /// （`\\u0041` のような本来は戻さない並びも戻すが、照合が増える側＝消さない側にしか働かない）。
    static func unescapingASCII(_ text: String) -> String {
        guard text.contains("\\u") else { return text }
        let ns = text as NSString
        var out = ""
        var last = 0
        unicodeEscape.enumerateMatches(in: text, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let m, let v = UInt8(ns.substring(with: m.range(at: 1)), radix: 16), v < 0x80 else { return }
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            out.unicodeScalars.append(Unicode.Scalar(v))
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }

    /// テキストの中に現れる画像ファイル名（UUID.png。大文字・小文字は区別しない）の照合キー。
    static func imageKeys(inText text: String) -> Set<UUID> {
        let ns = text as NSString
        var keys = Set<UUID>()
        imageName.enumerateMatches(in: text, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            if let m, let id = UUID(uuidString: ns.substring(with: m.range(at: 1))) { keys.insert(id) }
        }
        return keys
    }

    /// 保存先の直下のファイルを読む（JSON と同じ上限）。保存先を使えなければ読めない扱い。
    func read(_ name: String) -> OwnedDirectory.FileRead {
        rootDir?.read(name, maxBytes: jsonLimit) ?? .unreadable
    }

    /// 保存先の直下にファイルを書く（JSON と同じ上限）。
    func write(_ data: Data, name: String) -> Bool {
        guard let rootDir, data.count <= jsonLimit else { return false }
        do { try rootDir.write(data, name: name); return true } catch { return false }
    }

    private func load<V: Decodable & Sendable>(_ name: String) -> StoredLoad<V> {
        guard let rootDir else { return .unavailable }
        switch rootDir.read(name, maxBytes: jsonLimit) {
        case .missing: return .missing
        case .unreadable: return .unreadable
        case .data(let d):
            let dec = JSONDecoder()
            dec.dateDecodingStrategy = .iso8601
            guard let v = try? dec.decode(V.self, from: d) else { return .unreadable }
            return .loaded(v)
        }
    }

    /// 設定・スニペットを保存する。未解決の取り込み（取り込み中の記録）が残っている間は書かずに false を返す
    /// （次の起動の復旧が取り込み前の複製に戻すので、その間の保存は消えてしまうため。v0.3 第3回レビュー 中2）。
    @discardableResult public func saveSettings(_ v: AppSettings) -> Bool { !hasUnresolvedImport && save(v, DataPaths.settingsName) }
    @discardableResult public func saveSnippets(_ v: [Snippet]) -> Bool { !hasUnresolvedImport && save(v, DataPaths.snippetsName) }
    @discardableResult public func saveHistory(_ v: ClipboardHistory) -> Bool { save(v, DataPaths.historyName) }

    /// 保存先の直下に JSON を書く。設定・スニペットは、取り込みの確定（commitImport）以外では上の窓口を通す。
    func save<V: Encodable>(_ value: V, _ name: String) -> Bool {
        guard let rootDir else { return false }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        do {
            let data = try enc.encode(value)
            // 次回の起動で読めない大きさのファイルは書かない（読み込みと同じ上限）
            guard data.count <= jsonLimit else { return false }
            try rootDir.write(data, name: name)
            return true
        } catch { return false }
    }

    /// 保存先の直下の、自分が所有する通常のファイルを消す（取り込み中の記録の後始末に使う）。消えた・もう無いなら true。
    func removeFile(_ name: String) -> Bool {
        guard let rootDir else { return false }
        switch rootDir.removeFileResult(name) {
        case .removed, .missing: return true
        case .failed: return false
        }
    }

    /// 読めないファイルを `<名前>.unreadable-<日時>` に退避する（上書きしない）。退避できれば元の名前は空く。
    @discardableResult
    public func preserveUnreadable(_ name: String, now: Date = Date()) -> String? {
        guard let rootDir else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let backup = name + Self.unreadableMarker + f.string(from: now) + "-" + String(UUID().uuidString.prefix(8))
        return rootDir.renameNoReplace(name, to: backup) ? backup : nil
    }

    /// アプリが作った画像（UUID.png）の場所。images を所有しなければ nil。表示用の読み込みは readImage を使う。
    public func imageURL(_ fileName: String) -> URL? {
        guard imagesAvailable, ImageJanitor.isManagedFileName(fileName) else { return nil }
        return paths.images.appendingPathComponent(fileName)
    }

    /// アプリが作った画像を、確認済みの images から読む（リンク・他人のファイルは読まない）。
    public func readImage(_ fileName: String) -> Data? {
        guard let imagesDir, ImageJanitor.isManagedFileName(fileName),
              case .data(let d) = imagesDir.read(fileName, maxBytes: ImagePolicy.maxImageBytes) else { return nil }
        return d
    }

    public func writeImage(_ data: Data, fileName: String) throws {
        guard let imagesDir, ImageJanitor.isManagedFileName(fileName) else { throw POSIXError(.EACCES) }
        try imagesDir.write(data, name: fileName)
    }

    /// 画像を消し、「片付いた名前（消した・もう無い）」と「消せなかった名前」に分けて返す。
    /// 消せなかった名前は、呼び出し側が保留に残して後で再試行する。images を使えないときは全件「消せなかった」。
    ///
    /// 公開しない。アプリから画像を消す経路は HistoryPersister だけ（消す直前に、保存先の履歴ファイルの参照を確かめる）。
    func removeImages(_ fileNames: [String]) -> (done: [String], failed: [String]) {
        var done: [String] = []
        var failed: [String] = []
        for n in fileNames {
            // アプリが作った名前でないものは消さない（保留からは外す。再試行しても消さないため）
            guard ImageJanitor.isManagedFileName(n) else { done.append(n); continue }
            guard let imagesDir else { failed.append(n); continue }
            switch imagesDir.removeFileResult(n) {
            case .removed, .missing: done.append(n)
            case .failed: failed.append(n)
            }
        }
        return (done, failed)
    }

    /// 保存ファイルを `<名前>.backup-<ラベル>-<日時>` に複製する（元のファイルはそのまま。上書きしない）。
    /// 設定の移行や、起動時に件数を切り詰める前に使う。複製できた名前を返す。
    @discardableResult
    public func backupFile(_ name: String, label: String, now: Date = Date()) -> String? {
        guard let rootDir else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let backup = "\(name).backup-\(label)-\(f.string(from: now))-\(UUID().uuidString.prefix(8))"
        return rootDir.copyNoReplace(name, to: backup, maxBytes: jsonLimit) ? backup : nil
    }
}

// MARK: - 履歴の保存と画像の削除の順序

/// 削除予定・未確定の画像（`pending-images-v2.json`）。再起動しても削除を再試行できるように保存する。
public struct PendingImages: Codable, Equatable, Sendable {
    /// 履歴から外した画像（その画像を参照しない履歴の保存が成功した後に消す）
    public var deletes: [String]
    /// ディスクに書いたが、まだどの保存済み履歴にも載っていない画像（保存が成功して参照されれば確定）
    public var unconfirmed: [String]
    public init(deletes: [String] = [], unconfirmed: [String] = []) {
        self.deletes = deletes
        self.unconfirmed = unconfirmed
    }
    public var isEmpty: Bool { deletes.isEmpty && unconfirmed.isEmpty }
}

public extension DataStore {
    /// 削除予定・未確定の画像を読む。無い・読めないときは空（このファイルは掃除の手掛かりで、正本ではない）。
    func loadPendingImages() -> PendingImages {
        if case .loaded(let v) = loadPending() { return v }
        return PendingImages()
    }

    private func loadPending() -> StoredLoad<PendingImages> {
        guard isAvailable else { return .unavailable }
        switch read(DataPaths.pendingImagesName) {
        case .missing: return .missing
        case .unreadable: return .unreadable
        case .data(let d):
            guard let v = try? JSONDecoder().decode(PendingImages.self, from: d) else { return .unreadable }
            return .loaded(v)
        }
    }

    @discardableResult
    func savePendingImages(_ v: PendingImages) -> Bool {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? enc.encode(v) else { return false }
        return write(data, name: DataPaths.pendingImagesName)
    }
}

/// 履歴の保存と、不要になった画像の削除を順序付ける。
///
/// - 画像は「その画像を参照しない履歴の保存が成功した後」にだけ消す。保存に失敗している間は消さずに持ち越す
/// - **画像を消す場所は `sweepImages` の1か所だけ。消す直前に、保存先にある履歴ファイル（名前に `history` を含む
///   ファイルすべて。`history.json` と、その複製・退避・写し）を読み、どれかが名前を含む画像は消さない。
///   保存先の一覧を取れない・読めないファイルがある・JSON として解釈できないファイルがある、のどれか1つでも
///   当てはまれば何も消さない**（`DataStore.imageKeysInHistoryFiles`）。削除予定の記録（`pending-images-v2.json`）が
///   古い・書けなかった・履歴ファイルが入れ替わった場合でも、残っている履歴が参照する画像を守る
/// - 画像の名前は UUID の値（`ImageJanitor.imageKey`）で比べる。大文字・小文字や JSON の書き方が違っても、
///   同じファイルを指す名前を別の画像として扱わない
/// - 画像そのものを消せなかった（ロックなど）ときも保留に残し、次の保存で再試行する
/// - 削除予定と、ディスクに書いたがまだ保存済み履歴に載っていない画像（未確定）は `pending-images-v2.json` に保存し、
///   再起動後も再試行・回収する。ただし起動時に履歴を読めなかった（欠けている・壊れている）ときは、前回の記録を使わない
///   （`trustSavedLedger: false`。記録と履歴の対応を確かめられないため。画像は残る）
/// - 新しい画像は、記録できたときだけ書く（`registerUnconfirmed` が false なら書かない）。記録の書き込みの失敗は、
///   履歴の保存を伴わないとき（画像の取り込み・取り消し）も `onResult` で知らせる
/// - 起動時に履歴と画像フォルダを突き合わせて消す処理（孤立画像の掃除）はしない
/// - 取り消し（`discard`）は呼び出し元を待たせない。履歴ファイルの照合と削除は、保存と同じ直列キューで行う
///   （履歴が大きいと照合に数秒かかるため。メインスレッドから呼んでも止まらない）
/// - 保存先を同時に使えるのは DataStore 1つだけ（`flock`）。2つのプロセスの HistoryPersister が同じ台帳・
///   履歴・画像を同時に更新することは無い
public final class HistoryPersister: @unchecked Sendable {
    /// 1回の保存の結果。
    public struct Result: Equatable, Sendable {
        /// 履歴 JSON を保存できたか
        public var saved: Bool
        /// まだ消せていない画像の数（保存に失敗している・画像の削除に失敗した・参照を確かめられない）
        public var pendingImageDeletes: Int
        /// この保存で画像の削除に失敗した数
        public var failedImageDeletes: Int
        /// 削除予定の記録（pending-images-v2.json）を保存できたか（直近の書き込みの結果）
        public var ledgerSaved: Bool
        /// 保存先の履歴ファイルの参照を確かめられず、画像の削除を止めている
        /// （一覧を取れない・読めないファイルがある・JSON として解釈できないファイルがある）
        public var imageDeletesBlocked: Bool
        public init(saved: Bool, pendingImageDeletes: Int = 0, failedImageDeletes: Int = 0, ledgerSaved: Bool = true,
                    imageDeletesBlocked: Bool = false) {
            self.saved = saved
            self.pendingImageDeletes = pendingImageDeletes
            self.failedImageDeletes = failedImageDeletes
            self.ledgerSaved = ledgerSaved
            self.imageDeletesBlocked = imageDeletesBlocked
        }
    }

    private let store: DataStore
    private let lock = NSLock()
    /// pending-images-v2.json の書き込みを直列にする
    private let fileLock = NSLock()
    /// 結果の通知を直列にする（古い状態が新しい状態の後に届かないように）
    private let publishLock = NSLock()
    private var deletes: Set<String>
    private var unconfirmed: Set<String>
    /// 未確定のうち、まだどの予約済みの履歴にも入っていない（取り込み中の）画像。この起動中は消さない
    private var inflight: Set<String> = []
    /// 取り消された（discard）が、まだ照合・削除をしていない画像。保存キューでまとめて片付ける
    private var discarded: Set<String> = []
    /// 最後に予約した履歴が参照する画像（古い版の保存の後でも、これは消さない）
    private var latestReferenced: Set<String> = []
    private var ledgerOK = true
    private var lastResult = Result(saved: true)
    private var resultHandler: (@Sendable (Result) -> Void)?
    private var writer: CoalescingWriter<ClipboardHistory>?

    /// trustSavedLedger: 前回の削除予定の記録を使うか（起動時に履歴を読めたときだけ true にする）。
    public init(store: DataStore, delay: TimeInterval = 0.4, trustSavedLedger: Bool = true) {
        self.store = store
        let saved = trustSavedLedger ? store.loadPendingImages() : PendingImages()
        deletes = Set(saved.deletes)
        unconfirmed = Set(saved.unconfirmed)
        writer = CoalescingWriter(label: "work-keying.history", delay: delay) { [weak self] in self?.persist($0) }
    }

    /// 保存の結果（保存の成否と、画像の削除の残り）を受け取る。保存キュー・画像の取り込みのキューから呼ばれる。
    /// 履歴の保存のたびと、履歴の保存を伴わない記録の書き込み（画像の取り込み・取り消し）で状態が変わったときに届く。
    public func onResult(_ handler: @escaping @Sendable (Result) -> Void) {
        lock.lock(); resultHandler = handler; lock.unlock()
    }

    /// 保存を予約する。names は、この更新で履歴から外れた画像（保存が成功した後に消す）。
    public func schedule(_ history: ClipboardHistory, deleting names: [String] = []) {
        let refs = Set(history.items.compactMap(\.imageFileName))
        lock.lock()
        deletes.formUnion(names)
        latestReferenced = refs
        inflight.subtract(refs.union(names))
        lock.unlock()
        writer?.schedule(history)
    }

    /// 保存はしない（履歴を書けない間）が、外れた画像は覚えておき、保存を再開して成功したときに消す。
    public func holdDeletes(_ names: [String]) {
        lock.lock(); deletes.formUnion(names); lock.unlock()
        savePending()
        publish()
    }

    /// これから画像ファイルを書く。記録できたときだけ true（false なら画像を書かない。終了しても回収できないため）。
    /// 記録できなかったことは onResult にも届く（`ledgerSaved == false`。呼び出し側は復旧まで取り込みを止められる）。
    @discardableResult
    public func registerUnconfirmed(_ name: String) -> Bool {
        lock.lock(); unconfirmed.insert(name); inflight.insert(name); lock.unlock()
        let ok = savePending()
        if !ok { lock.lock(); unconfirmed.remove(name); inflight.remove(name); lock.unlock() }
        publish()
        return ok
    }

    /// 書いた画像を使わなかった（取り込みの取り消し・書き込み失敗）。削除予定に移し、ほかの画像と同じ確認をしてから消す
    /// （消せない・確かめられないときは削除予定に残り、次の保存で再試行する）。
    ///
    /// すぐ戻る。ファイルの読み書き（履歴ファイルの照合・削除・台帳の保存）はここではせず、保存と同じ直列キューで行う
    /// （メインスレッドから呼べる）。続けて何件取り消しても、照合は溜まった分をまとめて1回で行う。
    /// 結果は onResult に届く。flush は、この処理が終わるのも待つ。
    public func discard(_ name: String) {
        lock.lock()
        unconfirmed.remove(name)
        inflight.remove(name)
        deletes.insert(name)
        let start = discarded.isEmpty // 空でなければ、予約済みの処理がこの名前も片付ける
        discarded.insert(name)
        lock.unlock()
        if start { writer?.perform { [weak self] in self?.sweepDiscarded() } }
    }

    /// 取り消された画像を片付ける（保存キューで実行する）。
    private func sweepDiscarded() {
        lock.lock()
        let names = discarded
        discarded = []
        lock.unlock()
        let swept = sweepImages(only: names)
        savePending()
        // 確かめられなかったときだけ「止めている」にする（取り消した分だけの確認では、ほかの保留の状態は分からない）
        publish(failedImageDeletes: swept.failed, blocked: swept.blocked ? true : nil)
    }

    /// 未保存の最新値を今すぐ書き、書き終わるまで待つ。最後の保存で履歴 JSON を保存できたかを返す。
    @discardableResult
    public func flush() -> Bool { flushResult().saved }

    /// flush と同じだが、画像の削除の残りも返す。
    public func flushResult() -> Result {
        writer?.flush()
        lock.lock(); defer { lock.unlock() }
        return lastResult
    }

    /// 削除を保留している画像の数（保存が成功するまで残る）。
    public var pendingDeleteCount: Int {
        lock.lock(); defer { lock.unlock() }
        return deletes.count
    }

    /// 未確定の画像の数（書いたが、まだ保存済みの履歴に載っていない）。
    public var unconfirmedCount: Int {
        lock.lock(); defer { lock.unlock() }
        return unconfirmed.count
    }

    /// 記録を書く。書けたか（空で、まだファイルも無いときは書かずに true）。
    @discardableResult
    private func savePending() -> Bool {
        fileLock.lock(); defer { fileLock.unlock() }
        lock.lock()
        let v = PendingImages(deletes: deletes.sorted(), unconfirmed: unconfirmed.sorted())
        lock.unlock()
        let ok = (v.isEmpty && store.read(DataPaths.pendingImagesName) == .missing) || store.savePendingImages(v)
        lock.lock(); ledgerOK = ok; lock.unlock()
        return ok
    }

    private func persist(_ history: ClipboardHistory) {
        savePending() // 保存の前に、削除予定・未確定を残す（保存の途中で終了しても再起動後に再試行できる）
        let ok = store.saveHistory(history)
        var swept = (failed: 0, blocked: false)
        if ok {
            let referenced = Set(history.items.compactMap(\.imageFileName))
            // 保存した履歴が参照する未確定の画像は確定
            lock.lock(); unconfirmed.subtract(referenced); lock.unlock()
            swept = sweepImages(alsoReferenced: referenced)
        }
        savePending()
        publish(saved: ok, failedImageDeletes: swept.failed, blocked: ok ? swept.blocked : nil)
    }

    /// 画像を消す唯一の場所。削除予定・未確定の画像（only を渡したときはその名前だけ）のうち、
    /// メモリ上の履歴も保存先の履歴ファイルも参照していないものを消す。
    ///
    /// - 名前は照合キー（UUID の値）で比べる。キーを作れない名前（アプリが作った名前でない）は消さずに保留から外す
    /// - 保存先の履歴ファイルを確かめられない（`imageKeysInHistoryFiles` が nil）ときは何も消さず、blocked を返す
    /// - 履歴ファイルが参照する画像は、その履歴のものとして保留から外す（消さない）
    /// - 片付いた（消した・もう無い）名前だけを保留から外す。消せなかった名前は残して次の保存で再試行する
    private func sweepImages(only: Set<String>? = nil, alsoReferenced: Set<String> = []) -> (failed: Int, blocked: Bool) {
        lock.lock()
        let inUse = Set(alsoReferenced.union(latestReferenced).union(inflight).compactMap(ImageJanitor.imageKey))
        var pending = deletes.union(unconfirmed)
        if let only { pending.formIntersection(only) }
        var candidates: [String: UUID] = [:]
        for name in pending {
            if let key = ImageJanitor.imageKey(name) {
                if !inUse.contains(key) { candidates[name] = key }
            } else {
                deletes.remove(name)
                unconfirmed.remove(name)
            }
        }
        lock.unlock()
        guard !candidates.isEmpty else { return (0, false) }
        guard let onDisk = store.imageKeysInHistoryFiles() else { return (0, true) }
        let kept = candidates.filter { onDisk.contains($0.value) }.keys
        let deletable = candidates.filter { !onDisk.contains($0.value) }.keys.sorted()
        let (done, failed) = store.removeImages(deletable)
        lock.lock()
        deletes.subtract(kept)
        unconfirmed.subtract(kept)
        deletes.subtract(done)
        unconfirmed.subtract(done)
        for n in failed where unconfirmed.remove(n) != nil { deletes.insert(n) }
        lock.unlock()
        return (failed.count, false)
    }

    /// 今の状態を結果として記録し、知らせる。saved を渡した（履歴を保存した）ときは必ず、
    /// それ以外（記録の書き込みだけ）は状態が変わったときだけ知らせる。
    private func publish(saved: Bool? = nil, failedImageDeletes: Int = 0, blocked: Bool? = nil) {
        publishLock.lock(); defer { publishLock.unlock() }
        lock.lock()
        var r = lastResult
        if let saved { r.saved = saved }
        r.pendingImageDeletes = deletes.count
        r.failedImageDeletes = failedImageDeletes
        r.ledgerSaved = ledgerOK
        if let blocked { r.imageDeletesBlocked = blocked }
        let changed = r != lastResult
        lastResult = r
        let handler = resultHandler
        lock.unlock()
        if saved != nil || changed { handler?(r) }
    }
}

// MARK: - 旧版の保存先

/// 旧版で `WORK_KEYING_DATA_DIR` に保存していたデータを見つける（読み込みも移動もしない）。
///
/// 起動環境に旧変数が残っている場合だけ検出できる。変数が無い場合の移し方は README に書いてある。
public enum LegacyDataLocation {
    public static let environmentKey = "WORK_KEYING_DATA_DIR"
    static let dataFiles = ["settings.json", "history.json", "snippets.json"]

    /// データが残っている旧保存先（指定フォルダの直下と、その中の `WorkKeying/`）。
    public static func detect(environment: [String: String], current: DataPaths) -> [URL] {
        guard let raw = environment[environmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return [] }
        let base = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
        let candidates = [base, base.appendingPathComponent("WorkKeying", isDirectory: true)]
        let currentRoot = current.root.standardizedFileURL.path
        return candidates.filter { dir in
            dir.path != currentRoot && dataFiles.contains { FileManager.default.fileExists(atPath: dir.appendingPathComponent($0).path) }
        }
    }
}

// MARK: - 起動時の読み込み方針

/// 起動時に読み込んだ結果から、使う値と「どのファイルに書いてよいか」を決める。
///
/// - 読めないファイルは上書きしない（この起動中は保存しない。設定画面で別名に退避すると再開できる）
/// - 履歴の件数の上限は、設定と履歴で同じ検証済みの値（50〜2000件）を使う。設定を読めず履歴を読めたときは、
///   既定の件数ではなく履歴自身の上限（を同じ範囲に収めた値）を使う
/// - その上限で既存の履歴が切り詰められる場合（旧版の範囲外の上限など）は、切り詰める前の履歴 JSON を
///   別名で複製してから保存する（`historyBackupBeforeSave`）。外れた項目の画像は複製が参照するので消さない
/// - 画像フォルダが使えなくても、画像の項目は履歴に残す（表示だけ隠す）
public struct StartupState: Sendable {
    public var settings: AppSettings
    public var history: ClipboardHistory
    public var snippets: [Snippet]
    public var unreadableFiles: [String]
    public var settingsWritable: Bool
    public var historyWritable: Bool
    public var snippetsWritable: Bool
    /// 初回（ファイルが無い）なので既定値を保存する
    public var saveSettingsNow: Bool
    public var saveSnippetsNow: Bool
    /// 起動時の上限の適用で履歴から外れた項目（画像は消さない。履歴 JSON の複製が参照する）
    public var trimmedAtStartup: [ClipboardItem] = []
    /// 最初の保存の前に、今の history.json を別名で複製する（切り詰めた項目を失わないため）
    public var historyBackupBeforeSave: Bool { !trimmedAtStartup.isEmpty }
    /// 旧版の設定ファイルを読んだ（v0.1 は 1）。移行前の settings.json を別名で複製してから新しい形式で保存する
    public var settingsMigratedFrom: Int?
    /// この版より新しい版の設定ファイル。上書きしない（unreadableFiles にも入れ、設定画面で退避すると保存を再開できる）
    public var settingsFromNewerVersion = false

    public static func resolve(settings sl: StoredLoad<AppSettings>, history hl: StoredLoad<ClipboardHistory>,
                               snippets nl: StoredLoad<[Snippet]>) -> StartupState {
        var h = hl.value ?? ClipboardHistory()
        var s = sl.value ?? AppSettings()
        if sl.value == nil, let loaded = hl.value {
            s.historyLimit = loaded.limit // 設定が無い・読めないときは履歴自身の上限（下で範囲に収める）
        }
        // 設定と履歴で同じ検証済みの上限を使う（範囲外の旧設定を正規化してから履歴に適用する）
        s = s.validated()
        let trimmed = h.setLimit(s.historyLimit)
        let migratedFrom: Int? = {
            guard let v = sl.value?.version, v < AppSettings.currentVersion else { return nil }
            return v
        }()
        // 新しい版で保存された設定（この版が知らない項目を含みうる）は、読めた内容で動くが上書きしない
        let newer = (sl.value?.version ?? 0) > AppSettings.currentVersion
        s.version = AppSettings.currentVersion
        var unreadable: [String] = []
        if case .unreadable = sl { unreadable.append(DataPaths.settingsName) }
        if newer { unreadable.append(DataPaths.settingsName) }
        if case .unreadable = hl { unreadable.append(DataPaths.historyName) }
        if case .unreadable = nl { unreadable.append(DataPaths.snippetsName) }
        func isMissing<V>(_ l: StoredLoad<V>) -> Bool { if case .missing = l { return true } else { return false } }
        return StartupState(
            settings: s, history: h, snippets: nl.value ?? Snippet.defaults, unreadableFiles: unreadable,
            settingsWritable: sl.writable && !newer, historyWritable: hl.writable, snippetsWritable: nl.writable,
            saveSettingsNow: isMissing(sl) || migratedFrom != nil, saveSnippetsNow: isMissing(nl),
            trimmedAtStartup: trimmed, settingsMigratedFrom: migratedFrom, settingsFromNewerVersion: newer)
    }
}

public extension ClipboardHistory {
    /// 表示する項目。画像フォルダを使えないときは画像の項目を隠す（履歴データからは消さない）。
    func visibleItems(imagesAvailable: Bool) -> [ClipboardItem] {
        imagesAvailable ? items : items.filter { $0.kind != .image }
    }
}
