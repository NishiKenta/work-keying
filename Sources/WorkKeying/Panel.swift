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
    /// パネルを開くたびに増やし、検索欄へフォーカスを戻す合図にする。
    @Published var openToken = 0
    /// スニペットのプレビューに使う今のクリップボード。監視・コピーと同じ手掛かりと共有の機密判定で、表示のたびに読む。
    var clipboardState: () -> ClipboardTextState = { .unstable }

    let model: AppModel
    init(model: AppModel) { self.model = model }

    var entries: [PanelEntry] {
        PanelSearch.entries(query: query, scope: scope, snippets: model.snippets, history: model.visibleHistory)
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

    static let size = NSSize(width: 680, height: 460)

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

        // すりガラス背景（ウィンドウの後ろをぼかす。ライト/ダークに自動追従）
        let blur = NSVisualEffectView(frame: NSRect(origin: .zero, size: Self.size))
        blur.material = .popover
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 18
        blur.layer?.cornerCurve = .continuous
        blur.layer?.masksToBounds = true

        let host = NSHostingView(rootView: PanelView(state: state, actions: PanelActions(
            commit: { [weak self] entry in self?.commit(entry) },
            close: { [weak self] in self?.hide() },
            togglePin: { [weak model] id in model?.togglePin(id) },
            delete: { [weak model] id in model?.removeItem(id) },
            openSettings: { [weak self] in self?.hide(); self?.onOpenSettings?() }
        )))
        host.frame = blur.bounds
        host.autoresizingMask = [.width, .height]
        blur.addSubview(host)
        panel.contentView = blur

        // 履歴・スニペットが変わったら一覧を描き直す
        model.objectWillChange.sink { [weak self] _ in self?.state.objectWillChange.send() }.store(in: &cancellables)
    }

    var isVisible: Bool { panel.isVisible }

    func toggle() { isVisible ? hide() : show() }

    func show() {
        state.query = ""
        state.selection = 0
        state.appeared = false
        state.openToken += 1

        // マウスのある画面の中央やや上（Spotlight と同じ位置感）
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        if let vf = screen?.visibleFrame {
            let origin = NSPoint(x: vf.midX - Self.size.width / 2, y: vf.minY + vf.height * 0.62 - Self.size.height / 2)
            panel.setFrame(NSRect(origin: origin, size: Self.size), display: false)
        }
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.12
            panel.animator().alphaValue = 1
        }
        withAnimation(.spring(response: 0.28, dampingFraction: 0.82)) { state.appeared = true }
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
    private func commit(_ entry: PanelEntry) {
        hide(animated: false)
        copier.copy(entry)
    }

    private func commitIndex(_ i: Int) {
        let list = state.entries
        guard list.indices.contains(i) else { NSSound.beep(); return }
        commit(list[i])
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

    /// true を返したキーはパネルで消費する。
    private func handle(_ e: NSEvent) -> Bool {
        let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
        switch Int(e.keyCode) {
        case 0x7E: state.move(-1); return true          // ↑
        case 0x7D: state.move(1); return true           // ↓
        case 0x24, 0x4C: commitIndex(state.selection); return true  // Enter
        case 0x35: hide(); return true                  // Esc
        case 0x30:                                      // Tab: スコープ切替
            state.scope = mods.contains(.shift)
                ? PanelScope.allCases[(PanelScope.allCases.firstIndex(of: state.scope)! + 2) % 3]
                : state.scope.next
            return true
        default: break
        }
        if mods == .command, let ch = e.charactersIgnoringModifiers {
            if let d = Int(ch), (1...9).contains(d) { commitIndex(d - 1); return true }
            switch ch {
            case "p": if case .clip(let c)? = selectedEntry { model.togglePin(c.id) }; return true
            case ",": hide(); onOpenSettings?(); return true
            default: break
            }
        }
        if mods == .command, e.keyCode == 0x33, case .clip(let c)? = selectedEntry { // ⌘⌫ 削除
            model.removeItem(c.id)
            state.move(0)
            return true
        }
        return false
    }

    private var selectedEntry: PanelEntry? {
        let list = state.entries
        return list.indices.contains(state.selection) ? list[state.selection] : nil
    }
}

// MARK: - SwiftUI

struct PanelActions {
    var commit: (PanelEntry) -> Void
    var close: () -> Void
    var togglePin: (UUID) -> Void
    var delete: (UUID) -> Void
    var openSettings: () -> Void
}

struct PanelView: View {
    @ObservedObject var state: PanelState
    let actions: PanelActions
    @FocusState private var searchFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let entries = state.entries
        VStack(spacing: 0) {
            searchField
            Divider().opacity(0.6)
            HStack(spacing: 0) {
                list(entries)
                    .frame(width: 330)
                Divider().opacity(0.5)
                PreviewPane(entry: entries.indices.contains(state.selection) ? entries[state.selection] : nil, model: state.model,
                            clipboardState: state.clipboardState)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider().opacity(0.5)
            footer
        }
        .overlay(
            // 細いハイライト枠線（Apple 純正のパネルと同じ質感）
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: colorScheme == .dark
                            ? [.white.opacity(0.28), .white.opacity(0.08)]
                            : [.white.opacity(0.9), .black.opacity(0.08)],
                        startPoint: .top, endPoint: .bottom
                    ),
                    lineWidth: 1
                )
        )
        .scaleEffect(state.appeared ? 1 : 0.965)
        .opacity(state.appeared ? 1 : 0)
        .onChange(of: state.openToken) { searchFocused = true }
        .onAppear { searchFocused = true }
    }

    private var searchField: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(.secondary)
            TextField("クリップボード・スニペットを検索", text: $state.query)
                .textFieldStyle(.plain)
                .font(.system(size: 22, weight: .regular))
                .focused($searchFocused)
            ScopePicker(scope: $state.scope)
        }
        .padding(.horizontal, 18)
        .frame(height: 58)
    }

    private func list(_ entries: [PanelEntry]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    if entries.isEmpty {
                        EmptyStateView(query: state.query)
                            .padding(.top, 60)
                    }
                    ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                        EntryRow(entry: entry, index: idx, selected: idx == state.selection, model: state.model)
                            .id(entry.id)
                            .contentShape(Rectangle())
                            .onTapGesture(count: 2) { actions.commit(entry) }
                            .onTapGesture { state.selection = idx }
                            .contextMenu {
                                if case .clip(let c) = entry {
                                    Button(c.pinned ? "ピン留めを外す" : "ピン留め") { actions.togglePin(c.id) }
                                    Button("削除", role: .destructive) { actions.delete(c.id) }
                                }
                            }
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
            Image(systemName: "keyboard")
                .foregroundStyle(.tertiary)
            Text("Work Keying").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            Spacer()
            KeyHint(keys: "↩", label: "コピー")
            KeyHint(keys: "⌘1–9", label: "すぐコピー")
            KeyHint(keys: "⌘P", label: "ピン")
            KeyHint(keys: "⇥", label: "切替")
            Button(action: actions.openSettings) {
                Image(systemName: "gearshape").font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("設定（⌘,）")
        }
        .padding(.horizontal, 16)
        .frame(height: 32)
    }
}

struct ScopePicker: View {
    @Binding var scope: PanelScope
    @Namespace private var ns

    var body: some View {
        HStack(spacing: 2) {
            ForEach(PanelScope.allCases, id: \.self) { s in
                Text(s.label)
                    .font(.system(size: 11, weight: .medium))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .foregroundStyle(scope == s ? .primary : .secondary)
                    .background {
                        if scope == s {
                            Capsule().fill(.primary.opacity(0.1)).matchedGeometryEffect(id: "scope", in: ns)
                        }
                    }
                    .contentShape(Capsule())
                    .onTapGesture { withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) { scope = s } }
            }
        }
        .padding(2)
        .background(Capsule().fill(.primary.opacity(0.04)))
        .animation(.spring(response: 0.25, dampingFraction: 0.85), value: scope)
    }
}

struct EntryRow: View {
    let entry: PanelEntry
    let index: Int
    let selected: Bool
    let model: AppModel

    var body: some View {
        HStack(spacing: 10) {
            icon
                .frame(width: 30, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 13, weight: .regular))
                    .lineLimit(1)
                    .foregroundStyle(selected ? Color.white : Color.primary)
                Text(subtitle)
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .foregroundStyle(selected ? Color.white.opacity(0.8) : Color.secondary)
            }
            Spacer(minLength: 4)
            if case .clip(let c) = entry, c.pinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(selected ? Color.white.opacity(0.9) : Color.orange)
            }
            if index < 9 {
                Text("⌘\(index + 1)")
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(selected ? Color.white.opacity(0.85) : Color.secondary.opacity(0.8))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(selected ? Color.accentColor : Color.clear)
        )
    }

    @ViewBuilder private var icon: some View {
        switch entry {
        case .snippet:
            symbol("text.bubble.fill", tint: .purple)
        case .clip(let c):
            switch c.kind {
            case .text: symbol("doc.plaintext", tint: .gray)
            case .url: symbol("link", tint: .blue)
            case .image:
                AsyncDownsampledImage(url: model.imageURL(for: c), maxPixel: ImagePolicy.thumbnailMaxPixel, fill: true) {
                    symbol("photo", tint: .green)
                }
                .frame(width: 30, height: 30)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
            }
        }
    }

    private func symbol(_ name: String, tint: Color) -> some View {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
            .fill(selected ? Color.white.opacity(0.22) : tint.opacity(0.14))
            .overlay(
                Image(systemName: name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(selected ? Color.white : tint)
            )
    }

    private var title: String {
        switch entry {
        case .snippet(let s): return s.title
        case .clip(let c): return c.displayTitle
        }
    }

    private var subtitle: String {
        switch entry {
        case .snippet(let s):
            let kw = s.keyword.isEmpty ? "" : "\(s.keyword) · "
            return kw + (s.usesClipboard ? "クリップボードを包んでコピー" : "スニペット")
        case .clip(let c):
            let kind: String = switch c.kind { case .text: "テキスト"; case .url: "URL"; case .image: "画像" }
            return "\(kind) · \(RelativeTime.string(c.createdAt))"
        }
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
                    Label(s.title, systemImage: "text.bubble")
                        .font(.system(size: 13, weight: .semibold))
                    ScrollView {
                        Text(ClipboardPreview.snippet(s, state: clipboardState()))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                }
                .padding(16)
            case .clip(let c):
                switch c.kind {
                case .image:
                    AsyncDownsampledImage(url: model.imageURL(for: c), maxPixel: ImagePolicy.previewMaxPixel, fill: false) {
                        ProgressView().controlSize(.small)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .shadow(color: .black.opacity(0.15), radius: 6, y: 2)
                    .padding(18)
                    .id(c.id)
                case .text, .url:
                    ScrollView {
                        Text(c.text ?? "")
                            .font(.system(size: 12, design: c.kind == .url ? .default : .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(16)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct EmptyStateView: View {
    let query: String
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: query.isEmpty ? "doc.on.clipboard" : "magnifyingglass")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.tertiary)
            Text(query.isEmpty ? "コピーした内容がここに並びます" : "「\(query)」に一致する項目はありません")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

struct KeyHint: View {
    let keys: String
    let label: String
    var body: some View {
        HStack(spacing: 4) {
            Text(keys)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
                .padding(.horizontal, 5)
                .padding(.vertical, 1.5)
                .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(.primary.opacity(0.08)))
            Text(label).font(.system(size: 11))
        }
        .foregroundStyle(.secondary)
    }
}

@MainActor
enum RelativeTime {
    static let formatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = Locale(identifier: "ja_JP")
        f.unitsStyle = .short
        return f
    }()

    static func string(_ date: Date) -> String {
        if Date().timeIntervalSince(date) < 30 { return "たった今" }
        return formatter.localizedString(for: date, relativeTo: Date())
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
