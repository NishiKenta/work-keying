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
    @Published var scope: PanelScope = .all { didSet { selection = 0 } }
    @Published var selection = 0
    @Published var appeared = false
    /// マウスが乗っている行（ホバーで軽い操作のボタンを出す）
    @Published var hoveredID: String?
    /// パネルを開くたびに増やし、検索欄へフォーカスを戻す合図にする。
    @Published var openToken = 0
    /// スニペットのプレビューに使う今のクリップボード。監視・コピーと同じ手掛かりと共有の機密判定で、表示のたびに読む。
    var clipboardState: () -> ClipboardTextState = { .unstable }

    let model: AppModel
    init(model: AppModel) { self.model = model }

    var entries: [PanelEntry] {
        PanelSearch.entries(query: query, scope: scope, snippets: model.snippets, history: model.visibleHistory)
    }

    /// スコープごとの件数（ピルに出す）。
    func count(_ s: PanelScope) -> Int {
        switch s {
        case .all: return model.visibleHistory.count + model.snippets.count
        case .snippets: return model.snippets.count
        default: return model.visibleHistory.filter(s.includes).count
        }
    }

    func move(_ delta: Int) {
        let n = entries.count
        guard n > 0 else { return }
        selection = min(max(0, selection + delta), n - 1)
    }
}

@MainActor
final class PanelController {
    private let model: AppModel
    private let copier: CopyService
    let state: PanelState
    private let panel: KeyPanel
    private var keyMonitor: Any?
    private var clickMonitor: Any?
    private var cancellables: Set<AnyCancellable> = []
    var onOpenSettings: (() -> Void)?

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
            commit: { [weak self] entry, transform in self?.commit(entry, transform: transform) },
            close: { [weak self] in self?.hide() },
            togglePin: { [weak model] id in model?.togglePin(id) },
            delete: { [weak model] id in model?.removeItem(id) },
            openSettings: { [weak self] in self?.hide(); self?.onOpenSettings?() }
        )))
        host.frame = NSRect(origin: .zero, size: Self.size)
        // 大きな角丸のガラス（macOS 26 以降は Liquid Glass、それより前はすりガラス）。ライト / ダークに自動で追従する
        panel.contentView = GlassBackdrop.make(content: host, cornerRadius: Self.cornerRadius)

        // 履歴・スニペットが変わったら一覧を描き直す
        model.objectWillChange.sink { [weak self] _ in self?.state.objectWillChange.send() }.store(in: &cancellables)
    }

    var isVisible: Bool { panel.isVisible }

    func toggle() { isVisible ? hide() : show() }

    func show() {
        state.query = ""
        state.selection = 0
        state.hoveredID = nil
        state.appeared = false
        state.openToken += 1

        // マウスのある画面の中央やや上（Spotlight と同じ位置感）
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        if let vf = screen?.visibleFrame {
            let origin = NSPoint(x: vf.midX - Self.size.width / 2, y: vf.minY + vf.height * 0.6 - Self.size.height / 2)
            panel.setFrame(NSRect(origin: origin, size: Self.size), display: false)
        }
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            panel.animator().alphaValue = 1
        }
        withAnimation(.spring(response: 0.32, dampingFraction: 0.8)) { state.appeared = true }
        installMonitors()
    }

    func hide(animated: Bool = true) {
        removeMonitors()
        guard panel.isVisible else { return }
        withAnimation(.spring(response: 0.2, dampingFraction: 0.9)) { state.appeared = false }
        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.1
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                MainActor.assumeIsolated { self?.panel.orderOut(nil) }
            })
        } else {
            panel.orderOut(nil)
        }
    }

    /// 選んだ項目をクリップボードへコピーしてパネルを閉じる（⌘V は送らない。貼り付けはユーザーが行う）。
    private func commit(_ entry: PanelEntry, transform: TextTransform = .none) {
        // 画像は書式なし・空白の除去の対象外
        if transform != .none, case .clip(let c) = entry, c.kind == .image { NSSound.beep(); return }
        hide(animated: false)
        copier.copy(entry, transform: transform)
    }

    private func commitIndex(_ i: Int, transform: TextTransform = .none) {
        let list = state.entries
        guard list.indices.contains(i) else { NSSound.beep(); return }
        commit(list[i], transform: transform)
    }

    // MARK: キーボード

    private func installMonitors() {
        removeMonitors()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.panel else { return event }
            return self.handle(event) ? nil : event
        }
        // パネル外をクリックしたら閉じる
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.hide() }
        }
    }

    private func removeMonitors() {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        if let m = clickMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = nil
        clickMonitor = nil
    }

    /// true を返したキーはパネルで消費する。キーの意味は Core の PanelKeyCommand で決める。
    private func handle(_ e: NSEvent) -> Bool {
        let f = e.modifierFlags
        var mods: PanelKeyCommand.Modifiers = []
        if f.contains(.shift) { mods.insert(.shift) }
        if f.contains(.control) { mods.insert(.control) }
        if f.contains(.option) { mods.insert(.option) }
        if f.contains(.command) { mods.insert(.command) }
        guard let cmd = PanelKeyCommand.from(keyCode: e.keyCode, modifiers: mods) else {
            return false
        }
        return perform(cmd)
    }

    /// パネルの操作を実行する。パネルで消費したら true。
    /// グローバルショートカットに同じキーが割り当てられていても、パネルの表示中はこちらが優先する
    /// （AppDelegate がホットキーのイベントをここへ回す。v0.3 レビュー 中6）。
    @discardableResult
    func perform(_ cmd: PanelKeyCommand) -> Bool {
        switch cmd {
        case .move(let d): state.move(d)
        case .commit(let t): commitIndex(state.selection, transform: t)
        case .quickCopy(let n):
            // ⌘1〜⌘9: 上位 n 件目を即コピーして閉じる
            guard let i = PanelSearch.index(forQuickNumber: n, count: state.entries.count) else { NSSound.beep(); return true }
            commitIndex(i)
        case .nextScope: withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { state.scope = state.scope.next }
        case .previousScope: withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { state.scope = state.scope.previous }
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
    var commit: (PanelEntry, TextTransform) -> Void
    var close: () -> Void
    var togglePin: (UUID) -> Void
    var delete: (UUID) -> Void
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
            ScopePills(state: state)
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
                        EmptyStateView(query: state.query, scope: state.scope)
                            .padding(.top, 70)
                    }
                    ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                        EntryRow(entry: entry, index: idx, selected: idx == state.selection,
                                 hovered: state.hoveredID == entry.id, model: state.model, actions: actions)
                            .id(entry.id)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { actions.commit(entry, .none) }
                            .onTapGesture { state.selection = idx }
                            .onHover { inside in
                                if inside { state.hoveredID = entry.id } else if state.hoveredID == entry.id { state.hoveredID = nil }
                            }
                            .contextMenu { EntryMenu(entry: entry, actions: actions) }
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

    private var footer: some View {
        HStack(spacing: 14) {
            Image(systemName: "command.square").foregroundStyle(.tertiary)
            Text("Work Keying").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            Spacer()
            KeyHint(caps: ["↩"], label: "コピー")
            KeyHint(caps: ["⇧", "↩"], label: "書式なし")
            KeyHint(caps: ["⌘", "1–9"], label: "即コピー")
            KeyHint(caps: ["⌘", "P"], label: "ピン")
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

/// 右クリックメニュー（コピー・書式なし・空白を除く・ピン・削除）。
struct EntryMenu: View {
    let entry: PanelEntry
    let actions: PanelActions

    var body: some View {
        Button { actions.commit(entry, .none) } label: { Label("コピー", systemImage: "doc.on.doc") }
        if isText {
            Button { actions.commit(entry, .plain) } label: { Label("書式なしでコピー（⇧↩）", systemImage: "textformat") }
            Button { actions.commit(entry, .trimmed) } label: { Label("前後の空白を除いてコピー（⌥↩）", systemImage: "scissors") }
        }
        if case .clip(let c) = entry {
            Divider()
            Button { actions.togglePin(c.id) } label: { Label(c.pinned ? "ピン留めを外す" : "ピン留め", systemImage: c.pinned ? "pin.slash" : "pin") }
            Button(role: .destructive) { actions.delete(c.id) } label: { Label("削除", systemImage: "trash") }
        }
    }

    private var isText: Bool {
        if case .clip(let c) = entry { return c.kind != .image }
        return true
    }
}

/// ピル型の種別切り替え。選んだピルのガラスが、次に選んだピルへ滑らかに移る（macOS 26 以降は glassEffectID のモーフィング）。
struct ScopePills: View {
    @ObservedObject var state: PanelState
    @Namespace private var ns

    var body: some View {
        GlassContainer(spacing: 6) {
            HStack(spacing: 6) {
                ForEach(PanelScope.allCases, id: \.self) { s in
                    pill(s)
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func pill(_ s: PanelScope) -> some View {
        let selected = state.scope == s
        return Button {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) { state.scope = s }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: s.symbol).font(.system(size: 10.5, weight: .semibold))
                Text(s.label).font(.system(size: 12, weight: selected ? .semibold : .medium))
                Text("\(state.count(s))")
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
        .help("\(s.label)（⇥ で切り替え）")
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

    /// ホバーで出る軽い操作（コピー・ピン留め・削除）。
    private var hoverActions: some View {
        HStack(spacing: 2) {
            RowActionButton(symbol: "doc.on.doc", help: "コピー", selected: selected) { actions.commit(entry, .none) }
            if case .clip(let c) = entry {
                if c.kind != .image {
                    RowActionButton(symbol: "textformat", help: "書式なしでコピー（⇧↩）", selected: selected) { actions.commit(entry, .plain) }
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
    let scope: PanelScope
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: query.isEmpty ? scope.symbol : "magnifyingglass")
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
        switch scope {
        case .all, .text: return "コピーした内容がここに並びます"
        case .image: return "コピーした画像・スクリーンショットがここに並びます"
        case .pinned: return "⌘P でピン留めした項目がここに並びます"
        case .snippets: return "設定 › スニペット で定型文を登録できます"
        }
    }
}

struct KeyHint: View {
    let caps: [String]
    let label: String
    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 2) {
                ForEach(Array(caps.enumerated()), id: \.offset) { _, c in KeyCap(text: c, size: 9) }
            }
            Text(label).font(.system(size: 11))
        }
        .foregroundStyle(.secondary)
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
