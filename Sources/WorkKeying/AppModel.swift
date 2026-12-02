import AppKit
import Combine
import WorkKeyingCore

/// アプリ全体の状態（履歴・スニペット・設定）と保存。
/// 保存・読み込み・画像の削除はすべて DataStore 経由（所有を確認できない場所は使わない）。
@MainActor
final class AppModel: ObservableObject {
    let store: DataStore
    /// ToDo（v0.6.0）
    let todo: TodoModel
    var paths: DataPaths { store.paths }
    /// 旧版のカスタム保存先（WORK_KEYING_DATA_DIR）に残っているデータ。v0.1 では読み込まない。
    let legacyDataLocations: [URL]
    @Published private(set) var history: ClipboardHistory
    @Published var snippets: [Snippet] {
        didSet {
            // 取り込みで確定済みの値を反映するときは、保存し直さず、キーの登録も設定の反映と一緒に一度だけ行う
            guard !applyingCommittedImport else { return }
            saveSnippets()
            if oldValue.map(\.id) != snippets.map(\.id) { onSnippetsChanged?() }
        }
    }
    /// スニペットが増減した（削除済みのスニペットを指すルールの登録を外すため）
    var onSnippetsChanged: (() -> Void)?
    @Published var settings: AppSettings {
        didSet {
            // 処理中の画像の結果が、変更後の設定で無効になる場合は捨てる
            if (oldValue.saveImages && !settings.saveImages) || oldValue.excludedBundleIDs != settings.excludedBundleIDs {
                onImagesInvalidated?()
            }
            if settings.historyLimit != history.limit {
                var h = history
                let dropped = h.setLimit(settings.historyLimit)
                commit(h, removed: dropped)
            }
            if !applyingCommittedImport { saveSettings() }
            onSettingsChanged?(settings)
        }
    }
    /// 取り込みで確定済み（ファイルに保存済み）の値を反映している
    private var applyingCommittedImport = false
    /// 起動時に、途中で止まった取り込みを戻した・戻せなかった（AppDelegate が起動後に知らせる）
    private(set) var importRecovery: ImportRecovery = .none

    var onSettingsChanged: ((AppSettings) -> Void)?
    /// 処理中の画像の取り込み結果を捨てる合図
    var onImagesInvalidated: (() -> Void)?

    /// 履歴の保存（直列・最新優先）。不要になった画像は、その画像を参照しない履歴の保存が成功した後に消す
    let historyPersister: HistoryPersister
    /// `--demo`（見本データ）で起動した。保存先の表示に撮影環境の一時パスを出さない
    let isDemo: Bool

    /// 読み込めなかった保存ファイル（ファイル名）。この起動中は上書きしない（設定画面で退避して再開できる）。
    /// 未解決の取り込み（取り込み中の記録 import-in-progress.json）もここに入れる。
    @Published private(set) var unreadableFiles: [String] = []
    /// 未解決の取り込みがある（取り込み中の記録が保存先に残っている）。次の起動の復旧が取り込み前の複製に戻すので、
    /// 記録が片付く（再起動して復旧する・設定画面で退避する）まで、設定・スニペットを保存せず、取り込みもしない。
    var importUnresolved: Bool { unreadableFiles.contains(DataStore.importJournalName) }
    /// 直近の保存に失敗したファイル（ファイル名）。設定画面に表示し、もう一度保存できる。
    @Published private(set) var saveFailedFiles: Set<String> = []
    /// 履歴から外したが、まだ消せていない画像の数（保存の失敗・画像のロックなど）。保存のたびに再試行する。
    @Published private(set) var pendingImageDeletes = 0
    /// 保存先の履歴ファイル（複製・退避を含む）の参照を確かめられず、画像の削除を止めている。
    @Published private(set) var imageDeletesBlocked = false
    /// 起動時に作った保存ファイルの複製（設定の移行・件数の切り詰めの前）。設定 › 一般 に表示する。
    @Published private(set) var startupBackups: [String] = []
    private var settingsWritable: Bool
    private var snippetsWritable: Bool
    private var historyWritable: Bool

    init(paths: DataPaths = .default(), environment: [String: String] = ProcessInfo.processInfo.environment, isDemo: Bool = false) {
        self.isDemo = isDemo
        // 固定の場所を用意し、所有を確認する（所有できなければ保存せずメモリ上だけで動く）
        let store = DataStore(paths: paths)
        self.store = store
        // ToDo（v0.6.0）。保存先の切り替え（ローカル / Markdown）は設定の反映（AppDelegate.applySettings）で行う
        todo = TodoModel(store: store)
        // 設定を読む前に、途中で止まった取り込みがあれば取り込み前の設定に戻す（新旧の設定を混在させない）
        importRecovery = store.recoverInterruptedImport()
        legacyDataLocations = LegacyDataLocation.detect(environment: environment, current: paths)
        // 「まだ無い」と「あるのに読めない」を区別する。読めないファイルは上書きしない
        let historyLoad = store.loadHistory()
        let st = StartupState.resolve(settings: store.loadSettings(), history: historyLoad, snippets: store.loadSnippets())
        // 前回の削除予定の記録は、起動時に履歴を読めたときだけ使う（欠けた・壊れた履歴とは対応を確かめられない）
        historyPersister = HistoryPersister(store: store, trustSavedLedger: historyLoad.value != nil)
        settingsWritable = st.settingsWritable
        historyWritable = st.historyWritable
        snippetsWritable = st.snippetsWritable
        var unreadable = st.unreadableFiles
        var backups: [String] = []
        // 旧版（v0.1）の設定は、新しい形式で保存する前に別名で複製する（元に戻せるように）
        if st.settingsMigratedFrom != nil, st.settingsWritable {
            if let b = store.backupFile(DataPaths.settingsName, label: "v\(st.settingsMigratedFrom ?? 1)") {
                backups.append(b)
            } else {
                settingsWritable = false // 複製できなければ旧ファイルを上書きしない
                unreadable.append(DataPaths.settingsName)
            }
        }
        // 上限の適用で既存の履歴が切り詰められる場合は、保存する前に今の history.json を複製する（画像も消さない）
        if st.historyBackupBeforeSave, st.historyWritable {
            if let b = store.backupFile(DataPaths.historyName, label: "before-limit") {
                backups.append(b)
            } else {
                historyWritable = false
                unreadable.append(DataPaths.historyName)
            }
        }
        // 復旧を完了できなかった取り込みの記録が残っている間は、設定・スニペットを保存しない
        if store.hasUnresolvedImport { unreadable.append(DataStore.importJournalName) }
        // 切り詰めた項目の画像は、複製した history.json.backup-* が参照するので消えない（消す直前に履歴ファイルを確かめる）
        unreadableFiles = unreadable
        startupBackups = backups
        settings = st.settings
        history = st.history
        snippets = st.snippets
        if st.saveSettingsNow { saveSettings() }
        if st.saveSnippetsNow { saveSnippets() }
        // 起動時に画像を消す処理（孤立画像の掃除）はしない。画像は保存が成功した後に、外れたものだけ消す
        observeHistorySaves()
    }

    /// 履歴の保存結果と、画像の取り込み時の記録（pending-images-v2.json）の書き込み結果をメインで表示に反映する
    /// （保存キュー・画像の取り込みのキューから届く）。記録を書けない間は canCaptureImages が false になる。
    private func observeHistorySaves() {
        historyPersister.onResult { [weak self] r in
            guard let self else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { self.recordHistory(r) } }
        }
    }

    private func recordHistory(_ r: HistoryPersister.Result) {
        record(DataPaths.historyName, r.saved)
        // 削除予定の記録は、履歴とは別に表示する（書けない間は新しい画像も取り込まない）
        record(DataPaths.pendingImagesName, r.ledgerSaved)
        if r.failedImageDeletes > 0, pendingImageDeletes == 0 {
            Toast.show("履歴から外した画像を削除できませんでした。設定 › 一般 から再試行できます", symbol: "exclamationmark.triangle.fill")
        }
        pendingImageDeletes = r.pendingImageDeletes
        imageDeletesBlocked = r.imageDeletesBlocked
    }

    /// 新しい画像をディスクへ取り込んでよいか。履歴を保存できない間（読めない履歴を退避する前）は取り込まない
    /// （保存されない履歴の画像がディスクに溜まり、終了すると参照も削除予定も失われるため）。
    var canCaptureImages: Bool {
        ImageCapturePolicy.allowed(historyWritable: historyWritable, imagesAvailable: store.imagesAvailable, saveImages: settings.saveImages,
                                   historySaveFailing: saveFailedFiles.contains(DataPaths.historyName)
                                       || saveFailedFiles.contains(DataPaths.pendingImagesName))
    }

    /// 設定画面に表示する保存先。見本データ（--demo）では、撮影環境の一時パスではなく本来の保存先を示す。
    var displayDataPath: String {
        let path = isDemo ? DataPaths.default().root.path : paths.root.path
        return (path as NSString).abbreviatingWithTildeInPath
    }

    private func record(_ name: String, _ ok: Bool) {
        if ok {
            saveFailedFiles.remove(name)
        } else if saveFailedFiles.insert(name).inserted {
            Toast.show("\(name) を保存できませんでした。設定 › 一般 を確認してください", symbol: "exclamationmark.triangle.fill")
        }
    }

    /// 表示する履歴。画像フォルダを使えないときは画像の項目を隠す（履歴データからは消さない）。
    var visibleHistory: [ClipboardItem] { history.visibleItems(imagesAvailable: store.imagesAvailable) }

    /// 読めないファイルを退避して、この起動中の内容で保存を再開する（元のファイルは別名で残す）。
    /// 表示は実際の書き込みの結果で更新する（書けなければ「保存できませんでした」に残る）。
    /// 履歴の保存と画像の照合は保存キューで行い、結果は onResult で届く（メインスレッドでは待たない）。
    ///
    /// 未解決の取り込みの記録（import-in-progress.json）を退避したときは、いまの設定・スニペットをそのまま保存して再開する
    /// （次の起動で取り込み前には戻さない。取り込み前の複製は残る）。
    func preserveUnreadableAndResume() {
        var remaining: [String] = []
        var preserved: Set<String> = []
        for name in unreadableFiles {
            if store.preserveUnreadable(name) != nil { preserved.insert(name) } else { remaining.append(name) }
        }
        unreadableFiles = remaining // ここで importUnresolved も決まる（記録を退避できていれば false）
        if preserved.contains(DataPaths.settingsName) { settingsWritable = true }
        if preserved.contains(DataPaths.snippetsName) { snippetsWritable = true }
        let resumedImport = preserved.contains(DataStore.importJournalName)
        if resumedImport || preserved.contains(DataPaths.settingsName) { saveSettings() }
        if resumedImport || preserved.contains(DataPaths.snippetsName) { saveSnippets() }
        if preserved.contains(DataPaths.historyName) {
            historyWritable = true
            historyPersister.schedule(history)
        }
    }

    /// 保存に失敗したファイルをもう一度保存する。履歴の保存と画像の照合・削除は保存キューで行い、
    /// 結果は onResult で届く（履歴が大きいと照合に時間がかかるので、メインスレッドでは待たない）。
    func retryFailedSaves() {
        if saveFailedFiles.contains(DataPaths.settingsName) { saveSettings() }
        if saveFailedFiles.contains(DataPaths.snippetsName) { saveSnippets() }
        // 履歴の保存の失敗と、画像の削除の失敗（保存は成功）のどちらも、保存し直して再試行する
        if saveFailedFiles.contains(DataPaths.historyName) || saveFailedFiles.contains(DataPaths.pendingImagesName)
            || pendingImageDeletes > 0 || imageDeletesBlocked, historyWritable {
            historyPersister.schedule(history)
        }
    }

    // MARK: 履歴

    func addToHistory(_ item: ClipboardItem) {
        var h = history
        let dropped = h.add(item)
        commit(h, removed: dropped)
    }

    func touch(_ id: UUID) {
        var h = history
        let dropped = h.touch(id: id)
        commit(h, removed: dropped)
    }

    func togglePin(_ id: UUID) {
        var h = history
        // ピン留めが上限を超えている間にピンを外すと、その項目が履歴から外れることがある（画像は保存後に消す）
        let dropped = h.togglePin(id: id)
        commit(h, removed: dropped)
    }

    func removeItem(_ id: UUID) {
        var h = history
        let removed = h.remove(id: id).map { [$0] } ?? []
        commit(h, removed: removed)
    }

    func clearUnpinned() {
        var h = history
        let removed = h.clearUnpinned()
        onImagesInvalidated?()
        commit(h, removed: removed)
    }

    func imageURL(for item: ClipboardItem) -> URL? {
        item.imageFileName.flatMap(store.imageURL)
    }

    /// 履歴を確定して保存を予約する。参照されなくなった画像は、保存が成功した後に消す（失敗中は消さない）。
    private func commit(_ newHistory: ClipboardHistory, removed: [ClipboardItem]) {
        history = newHistory
        let names = ImageJanitor.filesToDelete(removed: removed, remaining: newHistory.items)
        for n in names { ThumbnailCache.shared.evict(n) }
        if historyWritable {
            historyPersister.schedule(newHistory, deleting: names)
        } else {
            historyPersister.holdDeletes(names)
        }
    }

    func flush() {
        historyPersister.flush()
    }

    // MARK: 設定・スニペット

    // 未解決の取り込みがある間は保存しない（DataStore の保存の窓口も同じ条件で書かない）
    private func saveSettings() { if settingsWritable, !importUnresolved { record(DataPaths.settingsName, store.saveSettings(settings)) } }
    private func saveSnippets() { if snippetsWritable, !importUnresolved { record(DataPaths.snippetsName, store.saveSnippets(snippets)) } }

    // MARK: スニペットフォルダ（v0.5）

    /// フォルダを作る（上限に達していれば nil）。
    @discardableResult
    func addSnippetFolder(_ title: String) -> SnippetFolder? {
        var folders = settings.snippetFolders
        guard let f = SnippetLibrary.addFolder(title, to: &folders) else { return nil }
        settings.snippetFolders = folders
        return f
    }

    func renameSnippetFolder(_ id: UUID, to title: String) {
        var folders = settings.snippetFolders
        if SnippetLibrary.renameFolder(id, to: title, in: &folders) { settings.snippetFolders = folders }
    }

    func moveSnippetFolder(_ id: UUID, by d: Int) {
        var folders = settings.snippetFolders
        SnippetLibrary.moveFolder(id, by: d, in: &folders)
        settings.snippetFolders = folders
    }

    /// フォルダを消す。中のスニペットは deletingSnippets なら一緒に消し、そうでなければ未分類に移す。
    func deleteSnippetFolder(_ id: UUID, deletingSnippets: Bool) {
        var folders = settings.snippetFolders
        var sn = snippets
        SnippetLibrary.deleteFolder(id, folders: &folders, snippets: &sn, deletingSnippets: deletingSnippets)
        snippets = sn
        settings.snippetFolders = folders
    }

    /// 履歴の項目をフォルダのスニペットとして保存する（⌘S）。
    func promoteToSnippet(_ item: ClipboardItem, folder: UUID?) -> SnippetLibrary.PromoteResult {
        var sn = snippets
        let r = SnippetLibrary.promote(item, to: folder, snippets: &sn)
        if case .added = r { snippets = sn }
        return r
    }

    /// フォルダとスニペットを JSON にする（スニペットの書き出し）。
    func exportSnippetsData() throws -> Data {
        try SnippetTransfer.export(folders: settings.snippetFolders, snippets: snippets, appVersion: appVersion)
    }

    /// スニペットの取り込み（今のスニペットに追加する）。設定の取り込みと同じ確定の仕組み（複製・取り込み中の記録）で反映する。
    func applySnippetImport(_ plan: SnippetTransfer.Plan) -> Result<[String], ImportFailure> {
        applyImport(SnippetTransfer.importPlan(plan, currentBindings: settings.bindings))
    }

    func resetShortcutsToPreset() {
        settings.bindings = ShortcutBinding.defaultPreset()
    }

    // MARK: 設定のエクスポート / インポート

    var appVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev" }

    /// ルールとスニペットを JSON にする（アプリの場所・URL スキームの許可は書かない）。
    func exportSettingsData() throws -> Data {
        try SettingsTransfer.export(settings: settings, snippets: snippets, appVersion: appVersion)
    }

    /// 取り込めない理由（読めない設定・スニペットを退避する前など）。取り込めるなら nil。
    var importBlockedReason: String? {
        if importUnresolved { return SettingsTransfer.ImportError.unresolvedImport.message }
        if !unreadableFiles.isEmpty { return "読み込めなかった保存ファイルがあるため、取り込めません（設定 › 一般 で退避してから）" }
        if !settingsWritable || !snippetsWritable { return "設定を保存できない状態のため、取り込めません" }
        return nil
    }

    /// 検証済みの取り込みを反映する。反映の前に今の settings.json と snippets.json を複製し、
    /// 複製できなければ何も変えない。成功したら作った複製の名前を返す。
    /// 成功を返すのは、2つのファイルを保存し、取り込み中の記録も片付けられたときだけ（メモリ上の値もそのときだけ切り替える）。
    func applyImport(_ plan: SettingsTransfer.ImportPlan) -> Result<[String], ImportFailure> {
        if let reason = importBlockedReason { return .failure(ImportFailure(message: reason)) }
        guard store.isAvailable else {
            // 保存先を使えない（メモリ上だけで動いている）ときは、メモリ上の値だけを変える
            var s = settings
            var sn = snippets
            SettingsTransfer.apply(plan, to: &s, snippets: &sn)
            snippets = sn
            settings = s
            return .success([])
        }
        // 2つのファイルを先に確定し（取り込み中の記録・失敗時の巻き戻しつき）、確定できてから一度に切り替える
        switch store.commitImport(plan, settings: settings, snippets: snippets) {
        case .failure(let e):
            // 取り込み中の記録が残った（確定・巻き戻しを完了できなかった）なら、片付くまで保存と取り込みを止める
            if store.hasUnresolvedImport, !importUnresolved { unreadableFiles.append(DataStore.importJournalName) }
            return .failure(ImportFailure(message: e.message))
        case .success(let r):
            applyingCommittedImport = true
            snippets = r.snippets
            settings = r.settings // ここでキーを一度だけ登録し直す（新しいスニペットの一覧で）
            applyingCommittedImport = false
            return .success(r.backups)
        }
    }

    struct ImportFailure: Error { let message: String }

    // MARK: オンボーディング

    /// オンボーディングを終える（スキップを含む）。template を選んだときは、その割り当てを足す。足した件数を返す。
    @discardableResult
    func completeOnboarding(template: OnboardingTemplate?) -> Int {
        var s = settings
        let added = template?.apply(to: &s.bindings) ?? 0
        s.onboardingCompleted = true
        settings = s
        return added
    }

    /// 起動時にオンボーディングを出すか（初回だけ。読めない設定があるときは出さない）。
    var needsOnboarding: Bool { !settings.onboardingCompleted && unreadableFiles.isEmpty }
}
