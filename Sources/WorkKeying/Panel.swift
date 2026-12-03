import AppKit
import Combine
import SwiftUI
import WorkKeyingCore

/// キー入力を受けられる、アプリを前面化しないフローティングパネル（Spotlight と同じ挙動）。
final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PanelState: ObservableObject {
    @Published var query = "" { didSet { selection = 0 } }
    /// 今のタブ（v0.5: すべて / 履歴 / ピン留め / 各スニペットフォルダ）
    @Published var tab: PanelTab = .all { didSet { selection = 0 } }
    @Published var selection = 0
    @Published var appeared = false
    /// マウスが乗っている行（ホバーで軽い操作のボタンを出す）
    @Published var hoveredID: String?
    /// パネルを開くたびに増やし、検索欄へフォーカスを戻す合図にする。
    @Published var openToken = 0
    /// スニペットフォルダへ保存する履歴（⌘S。nil でなければ保存先を選ぶ画面を出す）
    @Published var saving: ClipboardItem?
    /// 保存先の候補の選択（0〜フォルダの数。フォルダの数のときは「新しいフォルダ」）
    @Published var saveSelection = 0
    /// 新しいフォルダの名前を入力中（nil でなければ入力欄を出す）
    @Published var newFolderName: String?
    /// スニペットのプレビューに使う今のクリップボード。監視・コピーと同じ手掛かりと共有の機密判定で、表示のたびに読む。
    var clipboardState: () -> ClipboardTextState = { .unstable }

    let model: AppModel
    init(model: AppModel) { self.model = model }

    var folders: [SnippetFolder] { model.settings.snippetFolders }

    /// 今並ぶタブ（フォルダが消えたら、そのタブは無くなる）
    var tabs: [PanelTab] { PanelTab.tabs(folders: folders, snippets: model.snippets) }

    var entries: [PanelEntry] {
        PanelSearch.entries(query: query, tab: tabs.contains(tab) ? tab : .all, snippets: model.snippets, folders: folders,
                            history: model.visibleHistory)
    }

    /// タブごとの件数（ピルに出す）。
    func count(_ t: PanelTab) -> Int {
        PanelSearch.count(tab: t, snippets: model.snippets, folders: folders, history: model.visibleHistory)
    }

    func move(_ delta: Int) {
        let n = entries.count
        guard n > 0 else { return }
        selection = min(max(0, selection + delta), n - 1)
    }

    func shiftTab(_ d: Int) { tab = tab.shifted(by: d, in: tabs) }

    /// 保存先の候補の数（フォルダ＋「新しいフォルダ」）
    var saveOptionCount: Int { folders.count + 1 }
}

@MainActor
final class PanelController {
    private let model: AppModel
    private let copier: CopyService
    let state: PanelState
    private let panel: KeyPanel
    private var keyMonitor: Any?
    private var clickMonitor: Any?
    private var localClickMonitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var shownAt: TimeInterval = 0
    /// 表示の世代（閉じかけの再表示・遅れて届く判定を、表示ごとに区別する）
    private var generation = PanelDismissPolicy.Generation()
    /// 右クリックメニュー・プルダウンを開いている
    private var menuTracking = false
    /// パネルを開く直前の前面のアプリ（選んだら即ペーストの貼り付け先。v0.5 Instant Paste）
    private var pasteTarget = PanelPasteTarget(origin: nil, focusedWindow: nil)
    private var cancellables: Set<AnyCancellable> = []
    var onOpenSettings: (() -> Void)?
    /// 表示する直前に呼ぶ（ToDo のパネルを閉じる。v0.6.0）
    var willShow: (() -> Void)?

    static let size = NSSize(width: 760, height: 520)
    static let cornerRadius: CGFloat = 26

    init(model: AppModel, copier: CopyService) {
        self.model = model
        self.copier = copier
        state = PanelState(model: model)

        panel = KeyPanel(
            contentRect: NSRect(origin: .zero, size: Self.size),
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.animationBehavior = .none

        let host = NSHostingView(rootView: PanelView(state: state, actions: PanelActions(
            commit: { [weak self] entry, transform, copyOnly in self?.commit(entry, transform: transform, copyOnly: copyOnly) },
            close: { [weak self] in self?.hide() },
            togglePin: { [weak model] id in model?.togglePin(id) },
            delete: { [weak model] id in model?.removeItem(id) },
            save: { [weak self] item, folder in self?.save(item, to: folder) },
            beginSave: { [weak self] item in self?.beginSave(item) },
            openSettings: { [weak self] in self?.hide(); self?.onOpenSettings?() }
        )))
        host.frame = NSRect(origin: .zero, size: Self.size)
        // 大きな角丸のガラス（macOS 26 以降は Liquid Glass、それより前はすりガラス）。ライト / ダークに自動で追従する
        panel.contentView = GlassBackdrop.make(content: host, cornerRadius: Self.cornerRadius)

        // 履歴・スニペットが変わったら一覧を描き直す
        model.objectWillChange.sink { [weak self] _ in self?.state.objectWillChange.send() }.store(in: &cancellables)
    }

    /// 表示している（閉じる操作の前）か。フェードアウト中は false（v0.5 第1回レビュー 中2: panel.isVisible はフェード中も true）
    var isVisible: Bool { generation.isShown }

    func toggle() { isVisible ? hide() : show() }

    /// tab を渡すと、そのタブで開く（スニペットフォルダを直接開くショートカット。表示中ならタブだけ切り替える）。
    /// 閉じかけ（フェードアウト中）なら、新しい表示として開き直す（古い完了処理は世代が違うので隠さない）。
    func show(tab: PanelTab? = nil) {
        if generation.isShown {
            if let tab { withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { state.tab = tab } }
            return
        }
        // ToDo のパネルを閉じる（同時に表示しない。v0.6.0 第1回レビュー 中2）。貼り付け先を記録する前に閉じる
        willShow?()
        // 貼り付け先は、パネルを前に出す前に記録する（パネルは前面のアプリを奪わない）
        pasteTarget = PanelPasteTarget.capture()
        _ = generation.show()
        state.query = ""
        state.tab = tab ?? state.tab
        state.selection = 0
        state.hoveredID = nil
        state.saving = nil
        state.newFolderName = nil
        state.appeared = false
        state.openToken += 1

        // 設定の位置に置く（既定はマウスのある画面の中央やや上。マウスの位置なら、その画面の中に収める。v0.6.2）
        let screens = NSScreen.screens.map { ScreenGeometry(frame: $0.frame, visibleFrame: $0.visibleFrame) }
        if let frame = PanelPlacementCalculator.frame(for: model.settings.panelPlacement, panelSize: Self.size,
                                                      mouse: NSEvent.mouseLocation, screens: screens) {
            panel.setFrame(frame, display: false)
        }
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            panel.animator().alphaValue = 1
        }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) { state.appeared = true }
        shownAt = ProcessInfo.processInfo.systemUptime
        installMonitors()
    }

    func hide(animated: Bool = true) {
        removeMonitors()
        guard let g = generation.hide() else {
            // 閉じかけのものをすぐ閉じる指定（コピー直後など）
            if !animated, panel.isVisible { panel.orderOut(nil) }
            return
        }
        withAnimation(.spring(response: 0.2, dampingFraction: 0.9)) { state.appeared = false }
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.1
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    // 閉じ終わる前に開き直していたら隠さない
                    guard let self, self.generation.isCurrent(g), !self.generation.isShown else { return }
                    self.panel.orderOut(nil)
                }
            })
        } else {
            panel.orderOut(nil)
        }
    }

    /// 選んだ項目をクリップボードへコピーしてパネルを閉じ、自動ペーストが ON なら元のアプリへ貼り付ける（v0.5 Instant Paste）。
    /// copyOnly（⌥↩・⌥ダブルクリック・右クリックの「コピーのみ」）のときは貼り付けない。貼り付けは、閉じた後に元のアプリへ
    /// キー入力が戻ったことを確かめてから送る（確かめられなければコピーだけにして知らせる。CopyService・KeyOutput）。
    private func commit(_ entry: PanelEntry, transform: TextTransform = .none, copyOnly: Bool = false) {
        // 画像は書式なし・空白の除去の対象外
        if transform != .none, case .clip(let c) = entry, c.kind == .image { NSSound.beep(); return }
        let mode = InstantPaste.mode(autoPasteEnabled: model.settings.autoPaste && !model.isDemo, copyOnlyRequested: copyOnly)
        let target = mode == .paste ? pasteTarget : nil
        hide(animated: false)
        copier.copy(entry, transform: transform, paste: target)
    }

    private func commitIndex(_ i: Int, transform: TextTransform = .none, copyOnly: Bool = false) {
        let list = state.entries
        guard list.indices.contains(i) else { NSSound.beep(); return }
        commit(list[i], transform: transform, copyOnly: copyOnly)
    }

    // MARK: キーボード

    /// キー操作と、パネルの外側のクリックで閉じる仕組みを入れる（v0.5: 実機で閉じないことがあった）。
    ///
    /// - ほかのアプリ・デスクトップ・メニューバーのクリック（左・右・その他のボタン）: グローバルモニター
    /// - Work Keying のほかのウィンドウ（設定画面など）のクリック: ローカルモニター。パネルの中・パネルから開いた
    ///   右クリックメニュー・プルダウン・ポップオーバーのクリックでは閉じない
    /// - パネルがキーでなくなった（⌘Tab・Mission Control などでほかのアプリへ移った）・ほかのアプリが前面になった
    /// 判定は Core の PanelDismissPolicy（表示した直後の余韻では閉じない）
    private func installMonitors() {
        removeMonitors()
        let g = generation.value
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            return self.handle(event) ? nil : event
        }
        let buttons: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        // クリックは発生時刻で判定する（表示より前のクリック＝開いた操作そのものだけを除き、直後の本物のクリックは捨てない）
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: buttons) { [weak self] event in
            let time = event.timestamp
            MainActor.assumeIsolated { self?.dismissIfNeeded(click: .elsewhere, eventTime: time, generation: g) }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: buttons) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.dismissIfNeeded(click: self.classify(event.window), eventTime: event.timestamp, generation: g)
            }
            return event
        }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: NSWindow.didResignKeyNotification, object: panel, queue: .main) { [weak self] _ in
            // 次にキーになるウィンドウが決まってから判定する
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.checkFocus(generation: g) } }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                                           object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            MainActor.assumeIsolated { self?.checkFocus(generation: g, otherAppActivated: true) }
        })
        // 右クリックメニュー・プルダウンを開いている間は、一時的にキーが外れても閉じない（閉じたときに確かめ直す）
        observers.append(nc.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.menuTracking = true }
        })
        observers.append(nc.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.menuTracking = false
                DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.checkFocus(generation: g) } }
            }
        })
    }

    private func removeMonitors() {
        for m in [keyMonitor, clickMonitor, localClickMonitor].compactMap({ $0 }) { NSEvent.removeMonitor(m) }
        keyMonitor = nil
        clickMonitor = nil
        localClickMonitor = nil
        for o in observers {
            NotificationCenter.default.removeObserver(o)
            NSWorkspace.shared.notificationCenter.removeObserver(o)
        }
        observers.removeAll()
        menuTracking = false
    }

    private var sinceShown: TimeInterval { ProcessInfo.processInfo.systemUptime - shownAt }

    private func dismissIfNeeded(click target: PanelDismissPolicy.Target, eventTime: TimeInterval, generation g: UInt64) {
        guard generation.isShown, generation.isCurrent(g),
              PanelDismissPolicy.shouldDismiss(click: target, eventTime: eventTime, shownAt: shownAt) else { return }
        hide()
    }

    /// キー入力がパネルから外れたかを確かめる。表示した直後なら、残りの時間が過ぎてから確かめ直す（取りこぼさない）。
    private func checkFocus(generation g: UInt64, otherAppActivated: Bool = false) {
        guard generation.isShown, generation.isCurrent(g), !menuTracking else { return }
        let target: PanelDismissPolicy.Target
        if otherAppActivated {
            target = .elsewhere
        } else {
            guard !panel.isKeyWindow else { return }
            target = NSApp.keyWindow.map { classify($0) } ?? .elsewhere
        }
        switch PanelDismissPolicy.onResign(to: target, sinceShown: sinceShown) {
        case .keep: break
        case .dismiss: hide()
        case .recheck(let after):
            DispatchQueue.main.asyncAfter(deadline: .now() + after) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.generation.isShown, self.generation.isCurrent(g) else { return }
                    // 確かめ直す時点でも、パネルにキーが戻っていない・ほかのアプリが前面のままなら閉じる
                    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                    let ownPID = ProcessInfo.processInfo.processIdentifier
                    if otherAppActivated ? front != ownPID && !self.panel.isKeyWindow : !self.panel.isKeyWindow {
                        self.checkFocus(generation: g, otherAppActivated: otherAppActivated)
                    }
                }
            }
        }
    }

    /// クリックしたウィンドウが、パネルから見て何か。
    private func classify(_ window: NSWindow?) -> PanelDismissPolicy.Target {
        guard let window else { return .elsewhere }
        if window === panel { return .panel }
        if window.parent === panel || panel.childWindows?.contains(window) == true { return .attachment }
        // 右クリックメニュー・プルダウン・ヘルプのタグ（メニューの段階以上のウィンドウ）
        let name = String(describing: type(of: window))
        if window.level >= .popUpMenu, ["Menu", "ToolTip", "Tooltip"].contains(where: name.contains) { return .attachment }
        return .ownWindow
    }

    /// true を返したキーはパネルで消費する。キーの意味は Core の PanelKeyCommand で決める。
    private func handle(_ e: NSEvent) -> Bool {
        let f = e.modifierFlags
        var mods: PanelKeyCommand.Modifiers = []
        if f.contains(.shift) { mods.insert(.shift) }
        if f.contains(.control) { mods.insert(.control) }
        if f.contains(.option) { mods.insert(.option) }
        if f.contains(.command) { mods.insert(.command) }
        if state.saving != nil { return handleSave(keyCode: e.keyCode, modifiers: mods) }
        guard let cmd = PanelKeyCommand.from(keyCode: e.keyCode, modifiers: mods, queryEmpty: state.query.isEmpty) else {
            return false
        }
        return perform(cmd)
    }

    // MARK: スニペットフォルダへ保存（⌘S）

    /// 選択中（または指定した）履歴の保存先を選ぶ画面を出す。画像・スニペットは保存できない。
    func beginSave(_ item: ClipboardItem? = nil) {
        let target: ClipboardItem? = item ?? {
            if case .clip(let c)? = selectedEntry { return c }
            return nil
        }()
        guard let target, target.kind != .image else { NSSound.beep(); return }
        state.newFolderName = state.folders.isEmpty ? "" : nil
        // 今のタブがフォルダなら、そのフォルダを最初に選ぶ
        state.saveSelection = state.tab.folderID.flatMap { id in state.folders.firstIndex { $0.id == id } } ?? 0
        // 表示した直後（パネルのフェードイン中）でも確実に出すため、出すときは遷移のアニメーションを使わない
        state.saving = target
    }

    func cancelSave() {
        withAnimation(.spring(response: 0.24, dampingFraction: 0.9)) {
            state.saving = nil
            state.newFolderName = nil
        }
    }

    /// 保存先を選ぶ画面のキー操作（↑↓・1〜9・↩・Esc。新しいフォルダの名前の入力中は ↩ と Esc だけ）。
    private func handleSave(keyCode: UInt16, modifiers: PanelKeyCommand.Modifiers) -> Bool {
        guard let item = state.saving else { return false }
        if let name = state.newFolderName {
            switch keyCode {
            case 0x24, 0x4C: createFolderAndSave(item, name: name); return true
            case 0x35:
                if state.folders.isEmpty { cancelSave() } else { state.newFolderName = nil }
                return true
            default: return false // 入力欄へ
            }
        }
        switch keyCode {
        case 0x7E: state.saveSelection = max(0, state.saveSelection - 1)
        case 0x7D: state.saveSelection = min(state.saveOptionCount - 1, state.saveSelection + 1)
        case 0x24, 0x4C: chooseSaveOption(state.saveSelection, item: item)
        case 0x35: cancelSave()
        default:
            guard modifiers.isEmpty || modifiers == .command, let d = PanelKeyCommand.digit(keyCode: UInt32(keyCode)), (1...9).contains(d),
                  d <= state.folders.count else { return true }
            chooseSaveOption(d - 1, item: item)
        }
        return true
    }

    func chooseSaveOption(_ index: Int, item: ClipboardItem) {
        if state.folders.indices.contains(index) {
            save(item, to: state.folders[index].id)
        } else {
            state.newFolderName = ""
        }
    }

    func createFolderAndSave(_ item: ClipboardItem, name: String) {
        guard !SnippetLibrary.normalizedTitle(name).isEmpty else { NSSound.beep(); return }
        guard let folder = model.addSnippetFolder(name) else {
            Toast.show("スニペットフォルダは \(SnippetLibrary.maxFolders) 個までです", symbol: "exclamationmark.triangle.fill")
            return
        }
        save(item, to: folder.id)
    }

    /// 履歴をフォルダのスニペットとして保存する（パネルは開いたまま。保存先を選ぶ画面だけ閉じる）。
    func save(_ item: ClipboardItem, to folder: UUID) {
        let title = state.folders.first { $0.id == folder }?.title ?? "フォルダ"
        switch model.promoteToSnippet(item, folder: folder) {
        case .added: HUD.success("「\(title)」に保存しました", symbol: "folder.fill.badge.plus")
        case .existing: HUD.success("「\(title)」に同じ内容があります", symbol: "folder.fill")
        case .unsupported: NSSound.beep()
        case .tooLarge: Toast.show("大きすぎるため、スニペットに保存できません", symbol: "exclamationmark.triangle.fill")
        }
        cancelSave()
    }

    /// パネルの操作を実行する。パネルで消費したら true。
    /// グローバルショートカットに同じキーが割り当てられていても、パネルの表示中はこちらが優先する
    /// （AppDelegate がホットキーのイベントをここへ回す。v0.3 レビュー 中6）。
    @discardableResult
    func perform(_ cmd: PanelKeyCommand) -> Bool {
        switch cmd {
        case .move(let d): state.move(d)
        case .commit(let t): commitIndex(state.selection, transform: t)
        case .copyOnly(let t): commitIndex(state.selection, transform: t, copyOnly: true)
        case .quickCopy(let n), .quickCopyOnly(let n):
            // ⌘1〜⌘9: 上位 n 件目を即確定して閉じる（自動ペーストが ON なら貼り付けまで）。⌥⌘1〜⌘9 はコピーだけ
            guard let i = PanelSearch.index(forQuickNumber: n, count: state.entries.count) else { NSSound.beep(); return true }
            if case .quickCopyOnly = cmd { commitIndex(i, copyOnly: true) } else { commitIndex(i) }
        case .nextScope: withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { state.shiftTab(1) }
        case .previousScope: withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { state.shiftTab(-1) }
        case .selectTab(let n):
            let tabs = state.tabs
            guard tabs.indices.contains(n - 1) else { NSSound.beep(); return true }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { state.tab = tabs[n - 1] }
        case .saveToSnippets: beginSave()
        case .close: hide()
        case .togglePin: if case .clip(let c)? = selectedEntry { model.togglePin(c.id) }
        case .delete:
            guard case .clip(let c)? = selectedEntry else { return false }
            model.removeItem(c.id)
            state.move(0)
        case .openSettings: hide(); onOpenSettings?()
        }
        return true
    }

    private var selectedEntry: PanelEntry? {
        let list = state.entries
        return list.indices.contains(state.selection) ? list[state.selection] : nil
    }
}

// MARK: - SwiftUI

struct PanelActions {
    /// 項目を確定する（変換・コピーのみか）。コピーのみでなければ、自動ペーストの設定に従って貼り付けまで行う
    var commit: (PanelEntry, TextTransform, Bool) -> Void
    var close: () -> Void
    var togglePin: (UUID) -> Void
    var delete: (UUID) -> Void
    /// 履歴をフォルダへ保存する（右クリックメニューのフォルダから）
    var save: (ClipboardItem, UUID) -> Void
    /// 保存先を選ぶ画面を出す（⌘S・ホバーのボタン・「新しいフォルダ…」）
    var beginSave: (ClipboardItem) -> Void
    var openSettings: () -> Void
}

struct PanelView: View {
    @ObservedObject var state: PanelState
    let actions: PanelActions
    @FocusState private var searchFocused: Bool

    var body: some View {
        let entries = state.entries
        VStack(spacing: 0) {
            searchField
            TabPills(state: state)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
            Divider().opacity(0.35)
            HStack(spacing: 0) {
                list(entries)
                    .frame(width: 372)
                Divider().opacity(0.35)
                PreviewPane(entry: entries.indices.contains(state.selection) ? entries[state.selection] : nil, model: state.model,
                            clipboardState: state.clipboardState)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider().opacity(0.35)
            footer
        }
        .overlay {
            if let item = state.saving {
                SaveToFolderOverlay(state: state, item: item, actions: actions)
            }
        }
        .scaleEffect(state.appeared ? 1 : 0.965)
        .opacity(state.appeared ? 1 : 0)
        .onChange(of: state.openToken) { searchFocused = true }
        .onAppear { searchFocused = true }
    }

    private var searchField: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 19, weight: .medium))
                .foregroundStyle(.secondary)
            TextField("履歴・スニペットを検索", text: $state.query)
                .textFieldStyle(.plain)
                .font(.system(size: 21, weight: .regular))
                .focused($searchFocused)
            if !state.query.isEmpty {
                Button { state.query = "" } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 14)).foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("検索をクリア")
            }
        }
        .padding(.horizontal, 20)
        .frame(height: 58)
    }

    private func list(_ entries: [PanelEntry]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    if entries.isEmpty {
                        EmptyStateView(query: state.query, tab: state.tab)
                            .padding(.top, 70)
                    }
                    ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                        EntryRow(entry: entry, index: idx, selected: idx == state.selection,
                                 hovered: state.hoveredID == entry.id, model: state.model, actions: actions)
                            .id(entry.id)
                            .contentShape(Rectangle())
                            // ダブルクリックで確定（⌥ を押しながらならコピーだけ）。1 回目のクリックは選択（プレビュー）
                            .onTapGesture(count: 2) { actions.commit(entry, .none, NSEvent.modifierFlags.contains(.option)) }
                            .onTapGesture { state.selection = idx }
                            .onHover { inside in
                                if inside { state.hoveredID = entry.id } else if state.hoveredID == entry.id { state.hoveredID = nil }
                            }
                            .contextMenu { EntryMenu(entry: entry, folders: state.folders, autoPaste: autoPaste, actions: actions) }
                    }
                }
                .padding(8)
            }
            .scrollIndicators(.never)
            .onChange(of: state.selection) { _, new in
                guard entries.indices.contains(new) else { return }
                withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(entries[new].id, anchor: nil) }
            }
        }
    }

    /// 選んだら即ペースト（設定 › 一般）。表示だけに使う（見本データでは、実際の貼り付けは commit で止める）
    private var autoPaste: Bool { state.model.settings.autoPaste }

    /// 操作のヒント。自動ペーストが ON なら「↩ 貼り付け / ⌥↩ コピー / ⌘1〜9 即貼り付け」を先頭に出す
    private var footer: some View {
        HStack(spacing: 12) {
            Image(systemName: "command.square").foregroundStyle(.tertiary)
            Spacer()
            if autoPaste {
                KeyHint(caps: ["↩"], label: "貼り付け", emphasized: true)
                KeyHint(caps: ["⌥", "↩"], label: "コピー", emphasized: true)
                KeyHint(caps: ["⌘", "1–9"], label: "即貼り付け", emphasized: true)
            } else {
                KeyHint(caps: ["↩"], label: "コピー")
                KeyHint(caps: ["⌘", "1–9"], label: "即コピー")
            }
            KeyHint(caps: ["⇧", "↩"], label: "書式なし")
            KeyHint(caps: ["⌘", "S"], label: "保存")
            KeyHint(caps: ["⇥"], label: "切替")
            Button(action: actions.openSettings) {
                Image(systemName: "gearshape").font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("設定（⌘,）")
        }
        .padding(.horizontal, 16)
        .frame(height: 34)
    }
}

/// 右クリックメニュー（貼り付け・コピーのみ・書式なし・空白を除く・ピン・削除）。
struct EntryMenu: View {
    let entry: PanelEntry
    let folders: [SnippetFolder]
    /// 選んだら即ペーストが ON（「貼り付け」と「コピーのみ」を分けて出す）
    let autoPaste: Bool
    let actions: PanelActions

    var body: some View {
        if autoPaste {
            Button { actions.commit(entry, .none, false) } label: { Label("貼り付け（↩）", systemImage: "doc.on.clipboard") }
            Button { actions.commit(entry, .none, true) } label: { Label("コピーのみ（⌥↩）", systemImage: "doc.on.doc") }
        } else {
            Button { actions.commit(entry, .none, true) } label: { Label("コピー（↩）", systemImage: "doc.on.doc") }
        }
        if isText {
            let verb = autoPaste ? "貼り付け" : "コピー"
            Button { actions.commit(entry, .plain, false) } label: { Label("書式なしで\(verb)（⇧↩）", systemImage: "textformat") }
            Button { actions.commit(entry, .trimmed, false) } label: { Label("前後の空白を除いて\(verb)（⌃↩）", systemImage: "scissors") }
        }
        if case .clip(let c) = entry {
            Divider()
            if c.kind != .image {
                Menu {
                    ForEach(folders) { f in
                        Button { actions.save(c, f.id) } label: { Label(f.title, systemImage: "folder") }
                    }
                    if !folders.isEmpty { Divider() }
                    Button { actions.beginSave(c) } label: { Label("新しいフォルダ…", systemImage: "folder.badge.plus") }
                } label: { Label("スニペットに保存（⌘S）", systemImage: "folder.badge.plus") }
            }
            Button { actions.togglePin(c.id) } label: { Label(c.pinned ? "ピン留めを外す" : "ピン留め", systemImage: c.pinned ? "pin.slash" : "pin") }
            Button(role: .destructive) { actions.delete(c.id) } label: { Label("削除", systemImage: "trash") }
        }
    }

    private var isText: Bool {
        if case .clip(let c) = entry { return c.kind != .image }
        return true
    }
}

/// ピル型のタブ（すべて / 履歴 / ピン留め / 各スニペットフォルダ）。選んだピルのガラスが、次に選んだピルへ滑らかに移る
/// （macOS 26 以降は glassEffectID のモーフィング）。フォルダが多いときは横にスクロールする。⇥・←→・⌃1〜9 で切り替え。
struct TabPills: View {
    @ObservedObject var state: PanelState
    @Namespace private var ns

    var body: some View {
        let tabs = state.tabs
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                GlassContainer(spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(Array(tabs.enumerated()), id: \.element) { i, t in
                            if i == 3 && tabs.count > 3 { Divider().frame(height: 16).opacity(0.5) }
                            pill(t, number: i + 1).id(t)
                        }
                    }
                    .padding(.vertical, 1)
                }
            }
            .onChange(of: state.tab) { _, t in withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(t, anchor: .center) } }
        }
    }

    private func pill(_ t: PanelTab, number: Int) -> some View {
        let selected = state.tab == t
        return Button {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) { state.tab = t }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: selected && t.folderID != nil ? "folder.fill" : t.symbol).font(.system(size: 10.5, weight: .semibold))
                Text(t.label(folders: state.folders)).font(.system(size: 12, weight: selected ? .semibold : .medium)).lineLimit(1)
                Text("\(state.count(t))")
                    .font(.system(size: 10, weight: .medium, design: .rounded))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            .foregroundStyle(selected ? Color.primary : Color.secondary)
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .selectionGlass(selected, in: Capsule(), id: "scope-selection", ns: ns, tint: .accentColor)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(number <= 9 ? "\(t.label(folders: state.folders))（⇥・←→ で切り替え、⌃\(number) で直接）" : t.label(folders: state.folders))
    }
}

/// 履歴をスニペットフォルダへ保存する先を選ぶ画面（⌘S）。↑↓・1〜9・↩ で選び、Esc で戻る。
struct SaveToFolderOverlay: View {
    /// 一覧の高さの上限（パネル 520pt の中に見出しと余白ごと収まる）
    static let listMaxHeight: CGFloat = 300
    /// これ以下の数なら、スクロールせず内容の高さで表示する
    static let rowsWithoutScroll = 8
    @ObservedObject var state: PanelState
    let item: ClipboardItem
    let actions: PanelActions
    @FocusState private var nameFocused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.12)
                .contentShape(Rectangle())
                .onTapGesture { cancel() }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "folder.badge.plus").font(.system(size: 15, weight: .semibold)).foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("スニペットに保存").font(.system(size: 13, weight: .semibold))
                        Text(SnippetLibrary.promotedTitle(for: item.text ?? "")).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer()
                    KeyHint(caps: ["esc"], label: "戻る")
                }
                if let name = state.newFolderName {
                    HStack(spacing: 8) {
                        Image(systemName: "folder.badge.plus").foregroundStyle(.secondary)
                        TextField("新しいフォルダの名前", text: Binding(get: { name }, set: { state.newFolderName = $0 }))
                            .textFieldStyle(.plain)
                            .font(.system(size: 13))
                            .focused($nameFocused)
                            .onAppear { nameFocused = true }
                        KeyHint(caps: ["↩"], label: "作って保存")
                    }
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.06)))
                } else {
                    // フォルダが多くても（最大 50 個）パネルに収まるよう高さを制限してスクロールし、↑↓ で選んだ行を表示範囲に入れる
                    // （v0.5 第1回レビュー 軽微4）
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(spacing: 2) {
                                ForEach(Array(state.folders.enumerated()), id: \.element.id) { i, f in
                                    row(symbol: "folder", title: f.title, number: i < 9 ? i + 1 : nil, selected: state.saveSelection == i) {
                                        actions.save(item, f.id)
                                    }
                                    .id(i)
                                }
                                row(symbol: "plus", title: "新しいフォルダ…", number: nil, selected: state.saveSelection == state.folders.count) {
                                    state.newFolderName = ""
                                }
                                .id(state.folders.count)
                            }
                        }
                        .frame(maxHeight: SaveToFolderOverlay.listMaxHeight)
                        .fixedSize(horizontal: false, vertical: state.saveOptionCount <= SaveToFolderOverlay.rowsWithoutScroll)
                        .onChange(of: state.saveSelection) { _, i in proxy.scrollTo(i) }
                        .onAppear { proxy.scrollTo(state.saveSelection) }
                    }
                }
            }
            .padding(16)
            .frame(width: 340)
            .glassSurface(RoundedRectangle(cornerRadius: 18, style: .continuous), interactive: false, shadow: true)
        }
    }

    private func row(symbol: String, title: String, number: Int?, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 18)
                Text(title).lineLimit(1)
                Spacer()
                if let number { KeyCap(text: "\(number)", size: 9, prominent: selected) }
            }
            .font(.system(size: 12.5))
            .foregroundStyle(selected ? Color.white : Color.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(selected ? Color.accentColor : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func cancel() {
        withAnimation(.spring(response: 0.24, dampingFraction: 0.9)) {
            state.saving = nil
            state.newFolderName = nil
        }
    }
}

struct EntryRow: View {
    let entry: PanelEntry
    let index: Int
    let selected: Bool
    let hovered: Bool
    let model: AppModel
    let actions: PanelActions

    var body: some View {
        HStack(spacing: 10) {
            icon
                .frame(width: 32, height: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .regular))
                    .lineLimit(1)
                    .foregroundStyle(selected ? Color.white : Color.primary)
                Text(subtitle)
                    .font(.system(size: 10.5))
                    .lineLimit(1)
                    .foregroundStyle(selected ? Color.white.opacity(0.78) : Color.secondary)
            }
            Spacer(minLength: 4)
            if hovered {
                hoverActions
                    .transition(.opacity.combined(with: .scale(scale: 0.9, anchor: .trailing)))
            } else {
                if case .clip(let c) = entry, c.pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(selected ? Color.white.opacity(0.9) : Color.orange)
                }
                if let n = PanelSearch.quickNumber(at: index) {
                    HStack(spacing: 2) {
                        KeyCap(text: "⌘", size: 9, prominent: selected)
                        KeyCap(text: "\(n)", size: 9, prominent: selected)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(selected ? Color.accentColor : (hovered ? Color.primary.opacity(0.06) : Color.clear))
        )
        .animation(.easeOut(duration: 0.12), value: hovered)
    }

    /// ホバーで出る軽い操作（貼り付け・ピン留め・削除）。クリックで確定（⌥クリックはコピーだけ）。
    private var hoverActions: some View {
        let paste = model.settings.autoPaste
        return HStack(spacing: 2) {
            RowActionButton(symbol: paste ? "doc.on.clipboard" : "doc.on.doc",
                            help: paste ? "貼り付け（↩。⌥クリックでコピーのみ）" : "コピー（↩）", selected: selected) {
                actions.commit(entry, .none, NSEvent.modifierFlags.contains(.option))
            }
            if case .clip(let c) = entry {
                if c.kind != .image {
                    RowActionButton(symbol: "textformat", help: paste ? "書式なしで貼り付け（⇧↩）" : "書式なしでコピー（⇧↩）", selected: selected) {
                        actions.commit(entry, .plain, NSEvent.modifierFlags.contains(.option))
                    }
                    RowActionButton(symbol: "folder.badge.plus", help: "スニペットに保存（⌘S）", selected: selected) { actions.beginSave(c) }
                }
                RowActionButton(symbol: c.pinned ? "pin.slash" : "pin", help: c.pinned ? "ピン留めを外す" : "ピン留め（⌘P）",
                                selected: selected) { actions.togglePin(c.id) }
                RowActionButton(symbol: "trash", help: "削除（⌘⌫）", selected: selected) { actions.delete(c.id) }
            }
        }
        .padding(2)
        .glassSurface(Capsule(), interactive: true, shadow: false)
    }

    @ViewBuilder private var icon: some View {
        switch entry {
        case .snippet:
            symbol("text.bubble.fill", tint: .purple)
        case .clip(let c):
            switch c.kind {
            case .image:
                AsyncDownsampledImage(url: model.imageURL(for: c), maxPixel: ImagePolicy.thumbnailMaxPixel, fill: true) {
                    symbol("photo", tint: .green)
                }
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
                .overlay(alignment: .bottomTrailing) { sourceBadge(c, size: 14) }
            case .text, .url:
                if let img = AppIconCache.icon(for: c.sourceBundleID) {
                    // コピー元アプリのアイコン（種別は右下の小さな印）
                    Image(nsImage: img).resizable().interpolation(.high).frame(width: 30, height: 30)
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: c.kind == .url ? "link.circle.fill" : "text.alignleft")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(2)
                                .background(Circle().fill(c.kind == .url ? Color.blue : Color.gray))
                                .offset(x: 3, y: 3)
                        }
                } else {
                    symbol(c.kind == .url ? "link" : "doc.plaintext", tint: c.kind == .url ? .blue : .gray)
                }
            }
        }
    }

    @ViewBuilder private func sourceBadge(_ c: ClipboardItem, size: CGFloat) -> some View {
        if let img = AppIconCache.icon(for: c.sourceBundleID) {
            Image(nsImage: img).resizable().frame(width: size, height: size).offset(x: 3, y: 3)
        }
    }

    private func symbol(_ name: String, tint: Color) -> some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(selected ? Color.white.opacity(0.22) : tint.opacity(0.14))
            .overlay(
                Image(systemName: name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? Color.white : tint)
            )
    }

    private var title: String {
        switch entry {
        case .snippet(let s): return s.title.isEmpty ? "無題のスニペット" : s.title
        case .clip(let c): return c.displayTitle
        }
    }

    private var subtitle: String {
        switch entry {
        case .snippet(let s): return s.metaDescription
        case .clip(let c):
            var parts = [RelativeTimeText.string(c.createdAt), c.metaDescription]
            if let app = AppIconCache.name(for: c.sourceBundleID) { parts.append(app) }
            return parts.joined(separator: " · ")
        }
    }
}

struct RowActionButton: View {
    let symbol: String
    let help: String
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 24, height: 22)
                .foregroundStyle(selected ? Color.white : Color.primary.opacity(0.75))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

struct PreviewPane: View {
    let entry: PanelEntry?
    let model: AppModel
    let clipboardState: () -> ClipboardTextState

    var body: some View {
        Group {
            switch entry {
            case .none:
                Color.clear
            case .snippet(let s):
                VStack(alignment: .leading, spacing: 10) {
                    header(symbol: "text.bubble.fill", tint: .purple, title: s.title.isEmpty ? "無題のスニペット" : s.title,
                           detail: s.metaDescription)
                    ScrollView {
                        Text(ClipboardPreview.snippet(s, state: clipboardState()))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                .padding(18)
            case .clip(let c):
                VStack(alignment: .leading, spacing: 10) {
                    clipHeader(c)
                    switch c.kind {
                    case .image:
                        AsyncDownsampledImage(url: model.imageURL(for: c), maxPixel: ImagePolicy.previewMaxPixel, fill: false) {
                            ProgressView().controlSize(.small)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .id(c.id)
                    case .text, .url:
                        ScrollView {
                            Text(c.text ?? "")
                                .font(.system(size: 12, design: c.kind == .url ? .default : .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                    }
                }
                .padding(18)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func clipHeader(_ c: ClipboardItem) -> some View {
        HStack(spacing: 8) {
            if let img = AppIconCache.icon(for: c.sourceBundleID) {
                Image(nsImage: img).resizable().frame(width: 18, height: 18)
            }
            Text(([AppIconCache.name(for: c.sourceBundleID)].compactMap { $0 } + [RelativeTimeText.string(c.createdAt), c.metaDescription])
                    .joined(separator: " · "))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            if c.pinned { Label("ピン", systemImage: "pin.fill").font(.system(size: 10, weight: .semibold)).foregroundStyle(.orange) }
        }
    }

    private func header(symbol: String, tint: Color, title: String, detail: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol).foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(detail).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

struct EmptyStateView: View {
    let query: String
    let tab: PanelTab
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: query.isEmpty ? tab.symbol : "magnifyingglass")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.tertiary)
            Text(message)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
    }

    private var message: String {
        if !query.isEmpty { return "「\(query)」に一致する項目はありません" }
        switch tab {
        case .all, .history: return "コピーした内容がここに並びます"
        case .pinned: return "⌘P でピン留めした項目がここに並びます"
        case .folder: return "履歴を選んで ⌘S を押すと、このフォルダに保存できます"
        case .unfiled: return "フォルダに入っていないスニペットはありません"
        }
    }
}

struct KeyHint: View {
    let caps: [String]
    let label: String
    /// 主な操作（選んだら即ペーストの ↩・⌥↩・⌘1〜9）は少し濃く出す
    var emphasized = false
    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 2) {
                ForEach(Array(caps.enumerated()), id: \.offset) { _, c in KeyCap(text: c, size: 9) }
            }
            Text(label).font(.system(size: 11, weight: emphasized ? .semibold : .regular))
        }
        .foregroundStyle(emphasized ? .primary : .secondary)
        .fixedSize()
    }
}

/// ダウンサンプリング済み画像のキャッシュ（件数・コスト上限あり、履歴から消したら破棄）。
@MainActor
final class ThumbnailCache {
    static let shared = ThumbnailCache()
    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 400
        c.totalCostLimit = 64 * 1024 * 1024
        return c
    }()
    private let queue = DispatchQueue(label: "work-keying.thumbnails", qos: .userInitiated, attributes: .concurrent)
    /// 進行中の読み込みだけを覚える。履歴から消した画像の読み込みは取り消し、結果を登録しない（終わった分は忘れるので増え続けない）。
    private var inflight = InflightLoads()
    /// 画像ファイルの読み込み口（DataStore.readImage。確認済みの images から、リンクをたどらずに読む）
    var reader: (@Sendable (String) -> Data?)?

    private func key(_ url: URL, _ maxPixel: Int) -> NSString { "\(url.lastPathComponent)@\(maxPixel)" as NSString }

    func cached(_ url: URL, maxPixel: Int) -> NSImage? { cache.object(forKey: key(url, maxPixel)) }

    func load(_ url: URL, maxPixel: Int, completion: @escaping @MainActor @Sendable (NSImage?) -> Void) {
        if let img = cached(url, maxPixel: maxPixel) { completion(img); return }
        let k = key(url, maxPixel) as String
        let id = inflight.begin(k)
        let name = url.lastPathComponent
        let read = reader
        queue.async {
            let cg = read?(name).flatMap { ImageStore.downsampled($0, maxPixel: maxPixel) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let valid = ThumbnailCache.shared.inflight.finish(k, id: id)
                    guard valid, let cg else { completion(nil); return }
                    let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                    ThumbnailCache.shared.cache.setObject(img, forKey: k as NSString, cost: cg.bytesPerRow * cg.height)
                    completion(img)
                }
            }
        }
    }

    func evict(_ fileName: String) {
        inflight.cancel { $0.hasPrefix(fileName + "@") }
        for px in [ImagePolicy.thumbnailMaxPixel, ImagePolicy.previewMaxPixel] {
            cache.removeObject(forKey: "\(fileName)@\(px)" as NSString)
        }
    }
}

final class ImageLoader: ObservableObject {
    @Published var image: NSImage?
    private var loadedURL: URL?

    @MainActor
    func load(_ url: URL?, maxPixel: Int) {
        guard let url, url != loadedURL else { return }
        loadedURL = url
        if let img = ThumbnailCache.shared.cached(url, maxPixel: maxPixel) { image = img; return }
        image = nil
        ThumbnailCache.shared.load(url, maxPixel: maxPixel) { [weak self] img in
            guard self?.loadedURL == url else { return }
            self?.image = img
        }
    }
}

/// メインスレッドで画像をデコードしない画像ビュー。
struct AsyncDownsampledImage<Placeholder: View>: View {
    let url: URL?
    let maxPixel: Int
    let fill: Bool
    @ViewBuilder let placeholder: () -> Placeholder
    @StateObject private var loader = ImageLoader()

    var body: some View {
        Group {
            if let img = loader.image {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: fill ? .fill : .fit)
            } else {
                placeholder()
            }
        }
        .onAppear { loader.load(url, maxPixel: maxPixel) }
        .onChange(of: url) { _, new in loader.load(new, maxPixel: maxPixel) }
    }
}
