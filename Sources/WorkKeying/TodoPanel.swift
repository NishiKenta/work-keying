import AppKit
import Combine
import SwiftUI
import WorkKeyingCore

// MARK: - ToDo パネル（v0.6.0）
//
// ショートカット（toggleTodo）・メニューバーのボタンから開閉する、コンパクトな Liquid Glass の ToDo リスト。
// 閉じ方・表示の世代の扱いはクリップボードのパネルと同じ（PanelDismissPolicy）: パネルの外のクリック・Esc・
// ほかのアプリへの切り替えで閉じる。メニューバーの ToDo ボタンのクリックは「パネルから開いたもの」として扱い、
// ボタンの開閉（もう一度押すと閉じる）に任せる。

@MainActor
final class TodoPanelState: ObservableObject {
    /// 上部の入力欄
    @Published var input = ""
    /// ↑↓ で選んでいる項目（nil = 入力欄）
    @Published var selection: UUID?
    @Published var hoveredID: UUID?
    /// 本文を編集中の項目
    @Published var editingID: UUID?
    @Published var editText = ""
    /// 完了済みの折りたたみを開いている
    @Published var showCompleted = false
    @Published var appeared = false
    /// 入力欄へフォーカスを戻す合図（開いたとき・編集を終えたとき）
    @Published var focusInputToken = 0
    /// 編集欄へフォーカスを移す合図
    @Published var focusEditToken = 0

    let model: TodoModel
    init(model: TodoModel) { self.model = model }

    /// ↑↓ で選べる並び（未完了 → 開いていれば完了済み）
    var visibleIDs: [UUID] {
        model.openItems.map(\.id) + (showCompleted ? model.completedItems.map(\.id) : [])
    }
}

@MainActor
final class TodoPanelController {
    let state: TodoPanelState
    private let model: TodoModel
    private let panel: KeyPanel
    private var keyMonitor: Any?
    private var clickMonitor: Any?
    private var localClickMonitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var shownAt: TimeInterval = 0
    private var generation = PanelDismissPolicy.Generation()
    private var menuTracking = false
    private var cancellables: Set<AnyCancellable> = []
    var onOpenSettings: (() -> Void)?
    /// メニューバーの ToDo ボタンの位置（開く位置の目安。ボタンを出していなければ nil）
    var anchorRect: (() -> NSRect?)?
    /// メニューバーの ToDo ボタンのウィンドウか（そこのクリックでは閉じない。ボタンが開閉する）
    var isToggleButtonWindow: ((NSWindow) -> Bool)?

    static let size = NSSize(width: 372, height: 500)
    static let cornerRadius: CGFloat = 24

    init(model: TodoModel) {
        self.model = model
        state = TodoPanelState(model: model)
        panel = KeyPanel(contentRect: NSRect(origin: .zero, size: Self.size),
                         styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = false
        panel.animationBehavior = .none

        let host = NSHostingView(rootView: TodoPanelView(state: state, model: model, actions: TodoPanelActions(
            add: { [weak self] in self?.addFromInput() },
            toggle: { [weak self] id in self?.toggle(id) },
            beginEdit: { [weak self] id in self?.beginEdit(id) },
            commitEdit: { [weak self] in self?.commitEdit() },
            remove: { [weak self] id in self?.remove(id) },
            move: { [weak self] id, d in self?.move(id, by: d) },
            reorder: { [weak self] from, to in self?.reorder(from: from, to: to) },
            clearCompleted: { [weak self] in self?.clearCompleted() },
            openSettings: { [weak self] in self?.hide(); self?.onOpenSettings?() }
        )))
        host.frame = NSRect(origin: .zero, size: Self.size)
        panel.contentView = GlassBackdrop.make(content: host, cornerRadius: Self.cornerRadius)
        model.objectWillChange.sink { [weak self] _ in self?.state.objectWillChange.send() }.store(in: &cancellables)
    }

    var isVisible: Bool { generation.isShown }

    func toggle() { isVisible ? hide() : show() }

    /// 表示する直前に呼ぶ（クリップボードのパネルを閉じる。v0.6.0 第1回レビュー 中2: 同時に表示しない）
    var willShow: (() -> Void)?

    func show() {
        guard !generation.isShown else { return }
        willShow?()
        _ = generation.show()
        // 外部（Obsidian・AI など）が書き換えていても最新を出す
        model.reload()
        state.input = ""
        state.selection = nil
        state.hoveredID = nil
        state.editingID = nil
        state.appeared = false
        state.focusInputToken += 1

        panel.setFrame(NSRect(origin: origin(), size: Self.size), display: false)
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            panel.animator().alphaValue = 1
        }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) { state.appeared = true }
        shownAt = ProcessInfo.processInfo.systemUptime
        installMonitors()
    }

    /// メニューバーの ToDo ボタンの下（ボタンがマウスのある画面に無ければ、その画面の右上）。
    private func origin() -> NSPoint {
        let mouseScreen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        let anchor = anchorRect?()
        let screen = anchor.flatMap { a in NSScreen.screens.first { $0.frame.intersects(a) } }
            .flatMap { $0 == mouseScreen ? $0 : nil } ?? mouseScreen
        guard let vf = screen?.visibleFrame else { return .zero }
        let w = Self.size.width, h = Self.size.height, margin: CGFloat = 10
        let x: CGFloat
        if let a = anchor, screen?.frame.intersects(a) == true {
            x = a.midX - w / 2
        } else {
            x = vf.maxX - w - margin
        }
        return NSPoint(x: min(max(x, vf.minX + margin), vf.maxX - w - margin), y: vf.maxY - h - 6)
    }

    func hide(animated: Bool = true) {
        removeMonitors()
        guard let g = generation.hide() else {
            if !animated, panel.isVisible { panel.orderOut(nil) }
            return
        }
        // 編集中の内容は確定する（閉じる操作で消えない）
        if state.editingID != nil { commitEdit(refocus: false) }
        withAnimation(.spring(response: 0.2, dampingFraction: 0.9)) { state.appeared = false }
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.1
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.generation.isCurrent(g), !self.generation.isShown else { return }
                    self.panel.orderOut(nil)
                }
            })
        } else {
            panel.orderOut(nil)
        }
    }

    // MARK: 操作

    /// 追加の保存を待っている入力（同じ入力の ↩ の連打で二重に足さない）
    private var pendingAdd: String?

    /// 入力欄の内容を足す。入力欄は、保存できてから空にする（失敗したら入力を残す。v0.6.0 第1回レビュー 中3）。
    private func addFromInput() {
        let text = state.input
        guard TodoText.normalize(text) != nil, pendingAdd != text else { return }
        pendingAdd = text
        model.perform(.add(text)) { [weak self] outcome in
            guard let self else { return }
            if self.pendingAdd == text { self.pendingAdd = nil }
            if TodoOutcome.shouldClearInput(after: outcome, submitted: text, current: self.state.input) {
                self.state.input = ""
                self.state.selection = nil
            } else if case .applied = outcome, let m = outcome.failureMessage {
                // 保存の失敗（failed）はモデルが知らせる
                Toast.show("タスクを追加できませんでした: \(m)", symbol: "exclamationmark.triangle.fill")
            }
        }
    }

    private func toggle(_ id: UUID) {
        guard let item = model.items.first(where: { $0.id == id }) else { return }
        let before = state.visibleIDs
        let index = before.firstIndex(of: id)
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            model.perform(.setDone(id, !item.done))
        }
        // キーボードで切り替えたときは、同じ位置の次の項目を選ぶ（完了にした項目は完了済みへ移る）
        if state.selection == id, let index {
            let after = state.visibleIDs
            if !after.contains(id) || after.firstIndex(of: id) != index {
                state.selection = TodoSelection.after(removalAt: index, in: after)
            }
        }
    }

    private func beginEdit(_ id: UUID) {
        guard let item = model.items.first(where: { $0.id == id }) else { return }
        state.selection = id
        state.editText = item.title
        state.editingID = id
        state.focusEditToken += 1
    }

    private func commitEdit(refocus: Bool = true) {
        guard let id = state.editingID else { return }
        let text = state.editText
        state.editingID = nil
        if let title = model.items.first(where: { $0.id == id })?.title, TodoText.normalize(text) != title {
            if TodoText.normalize(text) == nil {
                NSSound.beep() // 空にはしない（消すときは削除）
            } else {
                model.perform(.rename(id, text))
                // Markdown の項目は本文から ID が決まるので、名前を変えると選択が外れる。同じ位置を選び直す
                if state.selection == id { state.selection = nil }
            }
        }
        if refocus { state.focusInputToken += 1 }
    }

    private func cancelEdit() {
        state.editingID = nil
        state.focusInputToken += 1
    }

    private func remove(_ id: UUID) {
        let before = state.visibleIDs
        let index = before.firstIndex(of: id)
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { model.perform(.remove(id)) }
        if state.selection == id {
            state.selection = index.flatMap { TodoSelection.after(removalAt: $0, in: state.visibleIDs.filter { $0 != id }) }
        }
    }

    private func move(_ id: UUID, by d: Int) {
        guard let order = TodoReorder.moved(model.openItems.map(\.id), id: id, by: d) else { NSSound.beep(); return }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) { model.perform(.reorderOpen(order)) }
    }

    private func reorder(from: IndexSet, to: Int) {
        let order = TodoReorder.moved(model.openItems.map(\.id), fromOffsets: from, toOffset: to)
        model.perform(.reorderOpen(order))
    }

    private func clearCompleted() {
        let n = model.completedItems.count
        guard n > 0 else { return }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            // 整理できたときだけ成功を出す（保存の失敗はモデルが知らせる。v0.6.0 第1回レビュー 中3）
            model.perform(.clearCompleted) { outcome in
                if outcome.succeeded { HUD.success("完了済み \(n) 件を整理しました", symbol: "checkmark.circle.fill") }
            }
        }
        if let sel = state.selection, !state.visibleIDs.contains(sel) { state.selection = nil }
    }

    // MARK: キーボード・閉じる

    private func installMonitors() {
        removeMonitors()
        let g = generation.value
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            return self.handle(event) ? nil : event
        }
        let buttons: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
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
            DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.checkFocus(generation: g) } }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                                           object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            guard app?.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
            MainActor.assumeIsolated { self?.checkFocus(generation: g, otherAppActivated: true) }
        })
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

    private func dismissIfNeeded(click target: PanelDismissPolicy.Target, eventTime: TimeInterval, generation g: UInt64) {
        guard generation.isShown, generation.isCurrent(g),
              PanelDismissPolicy.shouldDismiss(click: target, eventTime: eventTime, shownAt: shownAt) else { return }
        hide()
    }

    private func checkFocus(generation g: UInt64, otherAppActivated: Bool = false) {
        guard generation.isShown, generation.isCurrent(g), !menuTracking else { return }
        let target: PanelDismissPolicy.Target
        if otherAppActivated {
            target = .elsewhere
        } else {
            guard !panel.isKeyWindow else { return }
            target = NSApp.keyWindow.map { classify($0) } ?? .elsewhere
        }
        let sinceShown = ProcessInfo.processInfo.systemUptime - shownAt
        switch PanelDismissPolicy.onResign(to: target, sinceShown: sinceShown) {
        case .keep: break
        case .dismiss: hide()
        case .recheck(let after):
            DispatchQueue.main.asyncAfter(deadline: .now() + after) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.generation.isShown, self.generation.isCurrent(g) else { return }
                    let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
                    let ownPID = ProcessInfo.processInfo.processIdentifier
                    if otherAppActivated ? front != ownPID && !self.panel.isKeyWindow : !self.panel.isKeyWindow {
                        self.checkFocus(generation: g, otherAppActivated: otherAppActivated)
                    }
                }
            }
        }
    }

    private func classify(_ window: NSWindow?) -> PanelDismissPolicy.Target {
        guard let window else { return .elsewhere }
        if window === panel { return .panel }
        if window.parent === panel || panel.childWindows?.contains(window) == true { return .attachment }
        if isToggleButtonWindow?(window) == true { return .attachment }
        let name = String(describing: type(of: window))
        if window.level >= .popUpMenu, ["Menu", "ToolTip", "Tooltip"].contains(where: name.contains) { return .attachment }
        return .ownWindow
    }

    private func handle(_ e: NSEvent) -> Bool {
        let f = e.modifierFlags
        var mods: PanelKeyCommand.Modifiers = []
        if f.contains(.shift) { mods.insert(.shift) }
        if f.contains(.control) { mods.insert(.control) }
        if f.contains(.option) { mods.insert(.option) }
        if f.contains(.command) { mods.insert(.command) }
        // 日本語入力の変換中は、キーを入力欄に任せる（↩ の確定・↑↓ の候補選び）
        let composing = (panel.firstResponder as? NSTextView)?.hasMarkedText() ?? false
        let visible = state.visibleIDs
        let hasSelection = state.selection.map(visible.contains) ?? false
        let ctx = TodoKeyCommand.Context(inputEmpty: state.input.isEmpty, hasSelection: hasSelection,
                                         editing: state.editingID != nil, composing: composing)
        guard let cmd = TodoKeyCommand.from(keyCode: e.keyCode, modifiers: mods, context: ctx) else { return false }
        perform(cmd)
        return true
    }

    func perform(_ cmd: TodoKeyCommand) {
        switch cmd {
        case .close: hide()
        case .cancelEdit: cancelEdit()
        case .moveSelection(let d):
            state.selection = TodoSelection.moved(state.visibleIDs, from: state.selection, by: d)
        case .toggleSelected:
            if let id = state.selection { toggle(id) }
        case .moveItem(let d):
            guard let id = state.selection, model.openItems.contains(where: { $0.id == id }) else { NSSound.beep(); return }
            move(id, by: d)
        case .editSelected:
            if let id = state.selection { beginEdit(id) }
        case .deleteSelected:
            if let id = state.selection { remove(id) }
        case .clearCompleted:
            clearCompleted()
        case .toggleCompletedSection:
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { state.showCompleted.toggle() }
            if let sel = state.selection, !state.visibleIDs.contains(sel) { state.selection = nil }
        }
    }
}

struct TodoPanelActions {
    var add: () -> Void
    var toggle: (UUID) -> Void
    var beginEdit: (UUID) -> Void
    var commitEdit: () -> Void
    var remove: (UUID) -> Void
    var move: (UUID, Int) -> Void
    var reorder: (IndexSet, Int) -> Void
    var clearCompleted: () -> Void
    var openSettings: () -> Void
}

// MARK: - 表示

struct TodoPanelView: View {
    @ObservedObject var state: TodoPanelState
    @ObservedObject var model: TodoModel
    let actions: TodoPanelActions
    enum Field: Hashable { case input, edit }
    @FocusState private var focus: Field?

    var body: some View {
        VStack(spacing: 0) {
            header
            inputField
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            if let problem = model.problem { banner(problem) }
            Divider().opacity(0.35)
            list
            Divider().opacity(0.35)
            footer
        }
        .scaleEffect(state.appeared ? 1 : 0.97, anchor: .top)
        .offset(y: state.appeared ? 0 : -6)
        .opacity(state.appeared ? 1 : 0)
        .onChange(of: state.focusInputToken) { focus = .input }
        .onChange(of: state.focusEditToken) { focus = .edit }
        .onAppear { focus = .input }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "checklist")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.green.gradient)
            Text("ToDo").font(.system(size: 15, weight: .semibold))
            if model.openCount > 0 {
                Text("\(model.openCount)")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Capsule().fill(Color.green.opacity(0.18)))
                    .foregroundStyle(.green)
                    .contentTransition(.numericText())
            }
            Spacer(minLength: 8)
            sourcePill
            Button(action: actions.openSettings) {
                Image(systemName: "gearshape").font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("ToDo の設定")
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    /// 保存先（ローカル / 同期している .md のファイル名）
    private var sourcePill: some View {
        let (symbol, label, help): (String, String, String) = {
            switch model.source {
            case .local: return ("internaldrive", "ローカル", "この Mac に保存（Application Support/WorkKeying/todos.json）")
            case .markdown(let p):
                return ("doc.text", (p as NSString).lastPathComponent, "Markdown と同期: \((p as NSString).abbreviatingWithTildeInPath)")
            }
        }()
        return HStack(spacing: 4) {
            Image(systemName: symbol).font(.system(size: 9.5, weight: .semibold))
            Text(label).font(.system(size: 10.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
        }
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(Capsule().fill(Color.primary.opacity(0.06)))
        .frame(maxWidth: 150)
        .help(help)
    }

    private var inputField: some View {
        HStack(spacing: 9) {
            Image(systemName: "plus.circle.fill")
                .font(.system(size: 17))
                .foregroundStyle(Color.accentColor.gradient)
            TextField("新しいタスクを入力して ↩", text: $state.input)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($focus, equals: .input)
                .onSubmit { actions.add() }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .glassSurface(RoundedRectangle(cornerRadius: 12, style: .continuous), shadow: false)
    }

    private func banner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(text).font(.system(size: 11.5)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("設定", action: actions.openSettings).controlSize(.small)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.orange.opacity(0.12)))
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
    }

    private var list: some View {
        let open = model.openItems
        let done = model.completedItems
        return ScrollViewReader { proxy in
            List {
                if open.isEmpty {
                    emptyRow(done.isEmpty ? "やることはありません" : "未完了のタスクはありません",
                             detail: done.isEmpty ? "上の欄に入力して ↩ で追加" : nil)
                        .listRowInsets(EdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .moveDisabled(true)
                }
                ForEach(open) { item in row(item) }
                    .onMove { from, to in actions.reorder(from, to) }
                if !done.isEmpty {
                    completedHeader(count: done.count)
                        .listRowInsets(EdgeInsets(top: 6, leading: 8, bottom: 2, trailing: 8))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                        .moveDisabled(true)
                    if state.showCompleted {
                        ForEach(done) { item in row(item).moveDisabled(true) }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 0)
            .onChange(of: state.selection) { _, new in
                guard let new else { return }
                withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(new, anchor: nil) }
            }
        }
    }

    private func row(_ item: TodoItem) -> some View {
        TodoRow(item: item, selected: state.selection == item.id, hovered: state.hoveredID == item.id,
                editing: state.editingID == item.id, editText: $state.editText, focus: $focus, actions: actions)
            .id(item.id)
            .listRowInsets(EdgeInsets(top: 1, leading: 8, bottom: 1, trailing: 8))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .onHover { inside in
                if inside { state.hoveredID = item.id } else if state.hoveredID == item.id { state.hoveredID = nil }
            }
            .contextMenu {
                Button(item.done ? "未完了に戻す" : "完了にする") { actions.toggle(item.id) }
                Button("編集") { actions.beginEdit(item.id) }
                if !item.done {
                    Divider()
                    Button("上へ移動") { actions.move(item.id, -1) }
                    Button("下へ移動") { actions.move(item.id, 1) }
                }
                Divider()
                Button("削除", role: .destructive) { actions.remove(item.id) }
            }
    }

    private func emptyRow(_ title: String, detail: String?) -> some View {
        VStack(spacing: 6) {
            Image(systemName: "checkmark.seal")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title).font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary)
            if let detail { Text(detail).font(.system(size: 11)).foregroundStyle(.tertiary) }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, model.loading ? 30 : 26)
    }

    private func completedHeader(count: Int) -> some View {
        HStack(spacing: 6) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { state.showCompleted.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .rotationEffect(.degrees(state.showCompleted ? 90 : 0))
                    Text("完了済み \(count) 件").font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("完了済みを開く / 閉じる（⌘D）")
            Spacer()
            Button {
                actions.clearCompleted()
            } label: {
                Label("完了済みを整理", systemImage: "sparkles").font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(Color.accentColor)
            .help("完了済みのタスクをまとめて削除します（⌘⇧⌫）")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            KeyHint(caps: ["↩"], label: "追加", emphasized: true)
            KeyHint(caps: ["↑", "↓"], label: "選択")
            KeyHint(caps: ["Space"], label: "完了")
            KeyHint(caps: ["⌘", "E"], label: "編集")
            Spacer(minLength: 0)
            Image(systemName: "questionmark.circle")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .help("↑↓ 選択・Space / ↩ 完了の切り替え・⌘↑ / ⌘↓ 並べ替え（ドラッグでも可）・⌘E 編集（ダブルクリックでも可）・⌘⌫ 削除・⌘D 完了済みを開閉・⌘⇧⌫ 完了済みを整理・Esc 閉じる")
        }
        .padding(.horizontal, 14)
        .frame(height: 32)
    }
}

struct TodoRow: View {
    let item: TodoItem
    let selected: Bool
    let hovered: Bool
    let editing: Bool
    @Binding var editText: String
    var focus: FocusState<TodoPanelView.Field?>.Binding
    let actions: TodoPanelActions

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Button { actions.toggle(item.id) } label: {
                Image(systemName: item.done ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16, weight: item.done ? .semibold : .regular))
                    .foregroundStyle(item.done ? AnyShapeStyle(Color.green.gradient) : AnyShapeStyle(Color.secondary))
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 18)
            }
            .buttonStyle(.plain)
            .help(item.done ? "未完了に戻す" : "完了にする")
            if editing {
                TextField("", text: $editText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13.5))
                    .focused(focus, equals: .edit)
                    .onSubmit { actions.commitEdit() }
            } else {
                Text(item.title)
                    .font(.system(size: 13.5))
                    .strikethrough(item.done, color: .secondary)
                    .foregroundStyle(item.done ? Color.secondary : Color.primary)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { actions.beginEdit(item.id) }
            }
            if (hovered || selected) && !editing {
                HStack(spacing: 2) {
                    if !item.done {
                        mini("pencil", help: "編集（⌘E）") { actions.beginEdit(item.id) }
                    }
                    mini("trash", help: "削除（⌘⌫）") { actions.remove(item.id) }
                }
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(hovered ? 0.05 : 0))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(selected ? 0.35 : 0), lineWidth: 1)
        )
        .contentShape(Rectangle())
        .animation(.easeOut(duration: 0.12), value: hovered)
    }

    private func mini(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10.5, weight: .medium))
                .frame(width: 22, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(help)
    }
}
