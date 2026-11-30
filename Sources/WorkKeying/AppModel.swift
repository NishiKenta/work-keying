import AppKit
import Combine
import WorkKeyingCore

/// アプリ全体の状態（履歴・スニペット・設定）と保存。
/// 保存・読み込み・画像の削除はすべて DataStore 経由（所有を確認できない場所は使わない）。
@MainActor
final class AppModel: ObservableObject {
    let store: DataStore
    var paths: DataPaths { store.paths }
    /// 旧版のカスタム保存先（WORK_KEYING_DATA_DIR）に残っているデータ。v0.1 では読み込まない。
    let legacyDataLocations: [URL]
    @Published private(set) var history: ClipboardHistory
    @Published var snippets: [Snippet] { didSet { saveSnippets() } }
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
            saveSettings()
            onSettingsChanged?(settings)
        }
    }

    var onSettingsChanged: ((AppSettings) -> Void)?
    /// 処理中の画像の取り込み結果を捨てる合図
    var onImagesInvalidated: (() -> Void)?

    /// 履歴の保存（直列・最新優先）。不要になった画像は、その画像を参照しない履歴の保存が成功した後に消す
    let historyPersister: HistoryPersister
    /// `--demo`（見本データ）で起動した。保存先の表示に撮影環境の一時パスを出さない
    let isDemo: Bool

    /// 読み込めなかった保存ファイル（ファイル名）。この起動中は上書きしない（設定画面で退避して再開できる）。
    @Published private(set) var unreadableFiles: [String] = []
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
    func preserveUnreadableAndResume() {
        var remaining: [String] = []
        for name in unreadableFiles {
            guard store.preserveUnreadable(name) != nil else { remaining.append(name); continue }
            switch name {
            case DataPaths.settingsName: settingsWritable = true; saveSettings()
            case DataPaths.snippetsName: snippetsWritable = true; saveSnippets()
            case DataPaths.historyName:
                historyWritable = true
                historyPersister.schedule(history)
            default: break
            }
        }
        unreadableFiles = remaining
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

    private func saveSettings() { if settingsWritable { record(DataPaths.settingsName, store.saveSettings(settings)) } }
    private func saveSnippets() { if snippetsWritable { record(DataPaths.snippetsName, store.saveSnippets(snippets)) } }

    func resetShortcutsToPreset() {
        settings.bindings = ShortcutBinding.defaultPreset()
    }
}
