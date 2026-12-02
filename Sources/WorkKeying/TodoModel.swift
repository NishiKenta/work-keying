import AppKit
import Combine
import Darwin
import WorkKeyingCore

/// ToDo の状態と保存（v0.6.0）。
///
/// - ローカル（既定）: DataStore の todos.json（0600・原子保存）。読めないファイルは上書きしない（設定 › ToDo で退避して再開）
/// - Markdown 同期: 指定した `.md` のチェックリスト。読み書きは専用の直列キューで行い、毎回最新のファイルを読んでから
///   操作を当てる（TodoMarkdownFile.update）。表示はすぐ更新し（同じ操作を手元の写しに当てる）、書いた結果で置き換える。
///   パネルを開くたび・ファイルが変わるたび（DispatchSource の監視）・60 秒ごとに読み直す
@MainActor
final class TodoModel: ObservableObject {
    enum Source: Equatable {
        case local
        case markdown(String)
    }

    @Published private(set) var items: [TodoItem] = []
    @Published private(set) var source: Source = .local
    /// 読み書きできない理由（表示用。nil なら問題なし）
    @Published private(set) var problem: String?
    /// todos.json を読めず、上書きしないで残している（退避すると再開できる）
    @Published private(set) var localUnreadable = false
    /// Markdown を読み終えるまでの間（最初の読み込み）
    @Published private(set) var loading = false

    var openItems: [TodoItem] { items.filter { !$0.done } }
    var completedItems: [TodoItem] { items.filter(\.done) }
    var openCount: Int { items.reduce(0) { $0 + ($1.done ? 0 : 1) } }

    private let store: DataStore
    private var local = TodoList()
    private var localWritable = true
    /// Markdown の手元の写し（操作をすぐ表示に反映するため）
    private var markdown: MarkdownChecklist?
    private let io = DispatchQueue(label: "work-keying.todo.markdown", qos: .userInitiated)
    /// 同期先（親フォルダに固定した MarkdownSyncTarget）。io のキューの中だけで使う
    private let targets = MarkdownTargets()
    private var watcher: MarkdownFileWatcher?
    private var reloadWork: DispatchWorkItem?
    private var pollTimer: Timer?
    /// 書き込み中の操作の数（その間に届いた読み直しの結果で、手元の写しを古い内容に戻さない）
    private var pendingWrites = 0

    init(store: DataStore) {
        self.store = store
        loadLocal()
    }

    // MARK: 保存先の切り替え

    /// 設定に合わせて保存先を決める（同じなら何もしない）。
    func apply(settings: TodoSettings) {
        let next: Source = settings.activeMarkdownPath.map { .markdown($0) } ?? .local
        guard next != source else { return }
        source = next
        watcher = nil
        pollTimer?.invalidate()
        pollTimer = nil
        markdown = nil
        switch next {
        case .local:
            problem = localUnreadable ? Self.localUnreadableMessage : nil
            items = local.items
            loading = false
        case .markdown:
            items = []
            problem = nil
            loading = true
            reload()
            // 監視できない場所（ネットワークのボリュームなど）・取りこぼしに備えて、ときどき読み直す
            pollTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.reload() }
            }
        }
    }

    var markdownPath: String? { if case .markdown(let p) = source { return p } else { return nil } }

    // MARK: 読み込み

    private static let localUnreadableMessage = "todos.json を読み込めないため、上書きせずに残しています（設定 › ToDo で退避して再開できます）"

    private func loadLocal() {
        switch store.loadTodos() {
        case .missing:
            local = TodoList()
        case .loaded(let l):
            local = l.sanitized()
            if l.version > TodoList.currentVersion { // 新しい版の形式は上書きしない
                localWritable = false
                localUnreadable = true
            }
        case .unreadable:
            localWritable = false
            localUnreadable = true
        case .unavailable:
            localWritable = false
        }
        if source == .local {
            items = local.items
            problem = localUnreadable ? Self.localUnreadableMessage : (store.isAvailable ? nil : "保存先を使えないため、ToDo は保存されません")
        }
    }

    /// 読み直す（パネルを開いたとき・ファイルが変わったとき）。ローカルは手元の内容が正本なので何もしない。
    func reload() {
        guard case .markdown(let path) = source else { return }
        // TodoModel はアプリの終了まで残るので、強い参照で受け取る
        let wantWatcher = !(watcher?.isValid ?? false)
        io.async { [self] in
            // 同期を始めたときに固定したフォルダの中だけを読む（親のリンク・差し替えで別のファイルを読まない。第1回レビュー 高2）
            let target = targets.target(for: path)
            let r = target.flatMap { $0.read() }
            let eventFD: Int32 = {
                guard wantWatcher, case .success = r, case .success(let t) = target else { return -1 }
                return t.openForEvents()
            }()
            DispatchQueue.main.async { [self] in
                MainActor.assumeIsolated {
                    guard self.source == .markdown(path) else {
                        if eventFD >= 0 { close(eventFD) }
                        return
                    }
                    self.loading = false
                    switch r {
                    case .success(let (doc, _)):
                        // 書き込み中なら、その結果（より新しい内容）を待つ
                        if self.pendingWrites == 0 { self.show(doc) }
                        self.problem = nil
                        self.armWatcher(path, fd: eventFD)
                    case .failure(let e):
                        if eventFD >= 0 { close(eventFD) }
                        self.markdown = nil
                        self.items = []
                        self.problem = e.message
                        self.watcher = nil
                    }
                }
            }
        }
    }

    private func show(_ doc: MarkdownChecklist) {
        markdown = doc
        items = doc.items()
    }

    /// ファイルの変化を監視する（書き換え・置き換え・削除）。置き換えられたら（多くのエディタは別のファイルに書いて名前を
    /// 置き換える）、読み直した後に新しいファイルで監視し直す。
    private func armWatcher(_ path: String, fd: Int32) {
        if let w = watcher, w.path == path, w.isValid {
            if fd >= 0 { close(fd) }
            return
        }
        guard fd >= 0 else { return }
        watcher = MarkdownFileWatcher(path: path, fd: fd) { [weak self] in
            MainActor.assumeIsolated { self?.scheduleReload() }
        }
    }

    /// 同期先のフォルダを開き直してから読み直す（設定 › ToDo の「読み直す」。フォルダを移動したときなど）。
    func repinAndReload() {
        io.async { [targets] in targets.reset() }
        watcher = nil
        reload()
    }

    private func scheduleReload() {
        watcher = watcher?.isValid == true ? watcher : nil
        reloadWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.reload() } }
        reloadWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    // MARK: 操作

    /// 操作を当てる。結果は completion で返す（Markdown は書き終えた後）。
    /// 保存できなかったときは手元の内容も変えず、completion に failed を返す（入力欄を空にしない・成功と表示しない）。
    func perform(_ op: TodoOperation, completion: (@MainActor @Sendable (TodoOutcome) -> Void)? = nil) {
        switch source {
        case .local:
            var next = local
            let r = next.apply(op)
            guard r.changed else { completion?(.applied(r)); return }
            if localWritable {
                guard store.saveTodos(next) else {
                    let message = "todos.json を保存できませんでした（保存先を確認してください）"
                    problem = message
                    Toast.show(message, symbol: "exclamationmark.triangle.fill")
                    completion?(.failed(message))
                    return
                }
                if problem != nil, !localUnreadable { problem = nil }
            }
            local = next
            items = local.items
            completion?(.applied(r))
        case .markdown(let path):
            // すぐ表示に反映する（同じ操作を手元の写しに当てる。ID は本文から決まるので、書いた結果とそろう）
            if var doc = markdown {
                let r = doc.apply(op)
                if r.changed { show(doc) }
            }
            pendingWrites += 1
            io.async { [self] in
                let r = targets.target(for: path).flatMap { $0.update(op) }
                DispatchQueue.main.async { [self] in
                    MainActor.assumeIsolated {
                        self.pendingWrites -= 1
                        guard self.source == .markdown(path) else { return }
                        switch r {
                        case .success(let (doc, result)):
                            if self.pendingWrites == 0 { self.show(doc) }
                            self.problem = nil
                            if result == .notFound {
                                Toast.show("項目が見つかりませんでした（ファイルが外部で変更されたため、最新の内容を読み込みました）",
                                           symbol: "arrow.triangle.2.circlepath")
                            }
                            completion?(.applied(result))
                        case .failure(let e):
                            self.problem = e.message
                            Toast.show("ToDo を保存できませんでした: \(e.message)", symbol: "exclamationmark.triangle.fill")
                            self.reload()
                            completion?(.failed(e.message))
                        }
                    }
                }
            }
        }
    }

    /// 読めない todos.json を別名で退避し、今の内容で保存を再開する。
    func preserveUnreadableLocal() {
        guard localUnreadable else { return }
        if store.preserveUnreadable(DataPaths.todosName) != nil || store.loadTodos().value == nil {
            localUnreadable = false
            localWritable = store.isAvailable
            if localWritable { store.saveTodos(local) }
            if source == .local { problem = nil }
        }
    }

    // MARK: ローカルの集計（設定画面）

    var localOpenCount: Int { local.openCount }
    var localCount: Int { local.items.count }
}

/// 同期先（MarkdownSyncTarget）を場所ごとに 1 つ持つ。io のキューの中だけで使う。
/// 開けたものは同期中ずっと使い（フォルダを固定）、開けなかったときは次の読み込みで開き直す。
final class MarkdownTargets: @unchecked Sendable {
    private var pinned: MarkdownSyncTarget?

    func target(for path: String) -> Result<MarkdownSyncTarget, MarkdownFileError> {
        if let p = pinned, p.path == path { return .success(p) }
        let r = MarkdownSyncTarget.open(path: path)
        if case .success(let t) = r { pinned = t } else { pinned = nil }
        return r
    }

    func reset() { pinned = nil }
}

/// `.md` の変化の監視（DispatchSource。末端のリンクはたどらない）。置き換え・削除で無効になる。
final class MarkdownFileWatcher: @unchecked Sendable {
    let path: String
    private let source: DispatchSourceFileSystemObject?
    private let lock = NSLock()
    private var cancelled = false

    /// fd は MarkdownSyncTarget.openForEvents で開いたもの（固定したフォルダの中のファイル。閉じるのはこの監視）
    init(path: String, fd: Int32, onChange: @escaping @Sendable () -> Void) {
        self.path = path
        guard fd >= 0 else {
            source = nil
            return
        }
        let s = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .attrib, .revoke],
                                                          queue: .main)
        source = s
        s.setEventHandler { [weak self] in
            guard let self else { return }
            let ev = s.data
            if !ev.intersection([.delete, .rename, .revoke]).isEmpty { self.cancel() }
            onChange()
        }
        s.setCancelHandler { close(fd) }
        s.resume()
    }

    var isValid: Bool {
        lock.lock()
        defer { lock.unlock() }
        return source != nil && !cancelled
    }

    func cancel() {
        lock.lock()
        let already = cancelled
        cancelled = true
        lock.unlock()
        if !already { source?.cancel() }
    }

    deinit { cancel() }
}
