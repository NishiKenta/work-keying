import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkKeyingCore

// MARK: - アプリの巡回（ループ前面切替）

/// 「アプリをループ切替」の実行。順番の決め方は Core の AppCycler / CycleSession。
@MainActor
enum AppCycleService {
    private static var session = CycleSession()
    /// 最新の巡回の要求（遅れて起動したアプリが、後で選んだアプリからフォーカスを奪わないように。v0.4 レビュー 中7）
    private static var request = OperationToken()

    static func cycle(bindingID: UUID, config: CycleAppsConfig) {
        let apps = config.apps
        guard apps.count >= 1 else { NSSound.beep(); return }
        let frontApp = NSWorkspace.shared.frontmostApplication
        let front = frontApp.map { FrontmostApp(bundleID: $0.bundleIdentifier, path: $0.bundleURL?.path, name: $0.localizedName) }
        let now = ProcessInfo.processInfo.systemUptime
        // 連続して押している間は、前面化の完了を待たずに直前の位置から進める
        // 前面の位置は、実際に前面にするアプリ（起動中ならそのアプリ、そうでなければ解決した場所）と同じ基準で照合する
        // （選んだ場所から移動していても、毎回 1 番目に戻らない。v0.4 第2回レビュー 中6）
        let resolved = apps.map { a in
            AppLocator.running(bundleID: a.bundleID, name: a.name, path: a.path)?.bundleURL
                ?? AppLocator.url(bundleID: a.bundleID, name: a.name, path: a.path)
        }
        let current = session.current(bindingID: bindingID, frontIndex: AppCycler.index(of: front, in: apps, resolved: resolved), now: now)
        let available = availability(apps, launchIfNeeded: config.launchIfNeeded)
        guard let next = AppCycler.next(count: apps.count, current: current, available: { available[$0] }) else {
            NSSound.beep()
            Toast.show(config.launchIfNeeded ? "巡回できるアプリが見つかりません（アプリを選び直してください）"
                                             : "巡回するアプリが起動していません（「未起動のアプリも起動する」にすると起動します）",
                       symbol: "exclamationmark.triangle.fill")
            return
        }
        session.record(bindingID: bindingID, index: next, now: now)
        activate(apps[next], launchIfNeeded: config.launchIfNeeded)
        if config.showHUD {
            let upcoming = AppCycler.next(count: apps.count, current: next) { available[$0] }
            CycleHUD.show(apps: apps, current: next, upcoming: upcoming, available: available)
        }
    }

    /// 前面にする。起動中ならすぐ前面に。起動していなければ、自動で起動するときだけ前面にせず起動し、
    /// 起動が終わった時点でこれが最新の要求のときだけ前面にする（その間に次のアプリへ進んでいたら、裏で起動したままにする）。
    /// 失敗の通知も、最新の要求のものだけ出す（v0.4 第2回レビュー 軽微1）。
    private static func activate(_ app: CycleApp, launchIfNeeded: Bool) {
        let op = request.begin()
        let running = AppLocator.running(bundleID: app.bundleID, name: app.name, path: app.path)
        switch CycleActivation.decide(isRunning: running != nil, launchIfNeeded: launchIfNeeded) {
        case .activateRunning:
            running?.unhide()
            if running?.activate(options: [.activateAllWindows]) != true {
                NSSound.beep()
                Toast.show("\(app.displayName) を前面にできませんでした", symbol: "exclamationmark.triangle.fill")
            }
        case .skipNotRunning:
            // 候補を選んだ後に終了した（起動中のアプリだけ巡回する設定なので起動しない）
            NSSound.beep()
            Toast.show("\(app.displayName) は終了しているため巡回しません", symbol: "exclamationmark.triangle.fill")
        case .launch:
            AppLocator.launch(bundleID: app.bundleID, name: app.name, path: app.path) { launched, error in
                guard request.isCurrent(op) else { return } // 古い要求の結果は出さない（裏で起動したまま）
                guard let launched else {
                    NSSound.beep()
                    Toast.show(error ?? "\(app.displayName) を起動できませんでした", symbol: "exclamationmark.triangle.fill")
                    return
                }
                if !launched.activate(options: [.activateAllWindows]) {
                    NSSound.beep()
                    Toast.show("\(app.displayName) を前面にできませんでした", symbol: "exclamationmark.triangle.fill")
                }
            }
        }
    }

    /// 巡回に使えるか（起動中のみ巡回なら起動中のもの、そうでなければ起動中か、起動できる（見つかる）もの）。
    static func availability(_ apps: [CycleApp], launchIfNeeded: Bool) -> [Bool] {
        apps.map { a in
            if AppLocator.isRunning(bundleID: a.bundleID, name: a.name, path: a.path) { return true }
            return launchIfNeeded && AppLocator.url(bundleID: a.bundleID, name: a.name, path: a.path) != nil
        }
    }

    static func reset() {
        session.reset()
        request.cancel()
    }
}

/// アプリのアイコン（巡回の HUD・設定画面）。見つからなければ汎用のアプリのアイコン。
/// 見つかったアプリのアイコンだけを覚える（見つからないときの汎用アイコンは覚えない。後からインストールしたら出る）。
/// 覚えるのは最大 maxEntries 件で、超えたら全部捨てて覚え直す（v0.4 レビュー 軽微1）。
@MainActor
enum CycleIcons {
    static let maxEntries = 64
    private static var cache: [CycleApp: NSImage] = [:]

    static func icon(for app: CycleApp) -> NSImage {
        if let img = cache[app] { return img }
        guard let url = AppLocator.url(bundleID: app.bundleID, name: app.name, path: app.path) else {
            let generic = NSWorkspace.shared.icon(for: .application)
            generic.size = NSSize(width: 128, height: 128)
            return generic
        }
        let img = NSWorkspace.shared.icon(forFile: url.path)
        img.size = NSSize(width: 128, height: 128)
        if cache.count >= maxEntries { cache.removeAll() }
        cache[app] = img
        return img
    }
}

// MARK: - 画面上側中央のアイコン HUD

@MainActor
final class CycleHUDModel: ObservableObject {
    struct Item: Identifiable, Equatable {
        let id: Int
        let name: String
        let icon: NSImage
        let available: Bool
    }

    @Published var items: [Item] = []
    @Published var current = 0
    @Published var upcoming: Int?
    @Published var visible = false
}

/// 巡回を発動したときに、画面上側中央（メニューバー・ノッチの下）に出す Liquid Glass の横長カプセル。
///
/// - 登録したアプリのアイコンを順番に並べ、今切り替えたアプリを拡大＋ハイライト＋名前、次のアプリに「次」の印を付ける
/// - 続けて押している間は閉じず、ハイライトだけがスプリングで移動する。最後の操作から約 1.0 秒で消える
/// - フォーカスを奪わない（非アクティブ化パネル・キーにもメインにもならない・マウスを受けない）
@MainActor
enum CycleHUD {
    static let hideDelay: TimeInterval = 1.0
    private static var panel: HUDPanel?
    private static let model = CycleHUDModel()
    private static var hideWork: DispatchWorkItem?
    private static let size = NSSize(width: 720, height: 150)

    static func show(apps: [CycleApp], current: Int, upcoming: Int?, available: [Bool]) {
        let p = panel ?? makePanel()
        panel = p
        let items = apps.enumerated().map { i, a in
            CycleHUDModel.Item(id: i, name: a.displayName, icon: CycleIcons.icon(for: a), available: available.indices.contains(i) ? available[i] : true)
        }
        let wasVisible = model.visible && p.isVisible
        if !wasVisible || model.items != items {
            position(p)
            model.items = items
            model.current = current
            model.upcoming = upcoming
        }
        hideWork?.cancel()
        p.orderFrontRegardless() // キーにもメインにもしない（前面にしたアプリのフォーカスを変えない）
        if wasVisible {
            withAnimation(.spring(response: 0.34, dampingFraction: 0.78)) {
                model.current = current
                model.upcoming = upcoming
            }
        } else {
            withAnimation(.spring(response: 0.36, dampingFraction: 0.74)) { model.visible = true }
        }
        let work = DispatchWorkItem {
            MainActor.assumeIsolated {
                withAnimation(.easeOut(duration: 0.22)) { CycleHUD.model.visible = false }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    MainActor.assumeIsolated { if !CycleHUD.model.visible { CycleHUD.panel?.orderOut(nil) } }
                }
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + hideDelay, execute: work)
    }

    /// マウスのある画面の、上側中央（メニューバーとノッチの下）に置く。
    private static func position(_ p: NSPanel) {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? NSScreen.main ?? NSScreen.screens.first
        else { return }
        let top = min(screen.visibleFrame.maxY, screen.frame.maxY - screen.safeAreaInsets.top)
        p.setFrame(NSRect(x: screen.frame.midX - size.width / 2, y: top - size.height - 4, width: size.width, height: size.height), display: false)
    }

    private static func makePanel() -> HUDPanel {
        let p = HUDPanel(contentRect: NSRect(origin: .zero, size: size),
                         styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        p.level = .statusBar
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.hidesOnDeactivate = false
        p.animationBehavior = .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        let host = NSHostingView(rootView: CycleHUDView(model: model))
        host.frame = NSRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]
        p.contentView = host
        return p
    }
}

struct CycleHUDView: View {
    @ObservedObject var model: CycleHUDModel
    @Namespace private var ns
    private let iconSize: CGFloat = 46
    private let slot: CGFloat = 62

    var body: some View {
        VStack(spacing: 0) {
            content
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 8)
                .glassSurface(RoundedRectangle(cornerRadius: 30, style: .continuous), shadow: true)
                .scaleEffect(model.visible ? 1 : 0.9, anchor: .top)
                .offset(y: model.visible ? 0 : -14)
                .opacity(model.visible ? 1 : 0)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, 6)
    }

    private var content: some View {
        VStack(spacing: 5) {
            HStack(spacing: 2) {
                ForEach(model.items) { item in cell(item) }
            }
            // 今のアプリの名前（ハイライトの下）。切り替わるたびに数字のように入れ替える
            HStack(spacing: 6) {
                Text(model.items.indices.contains(model.current) ? model.items[model.current].name : "")
                    .font(.system(size: 12.5, weight: .semibold))
                    .contentTransition(.opacity)
                if let u = model.upcoming, model.items.indices.contains(u), u != model.current {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.right").font(.system(size: 9, weight: .bold))
                        Text("次: \(model.items[u].name)").font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            .frame(height: 16)
        }
    }

    private func cell(_ item: CycleHUDModel.Item) -> some View {
        let isCurrent = item.id == model.current
        let isNext = item.id == model.upcoming && !isCurrent
        return ZStack {
            if isCurrent {
                // 今のアプリの背景（スプリングで次の位置へ滑る）
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.accentColor.opacity(0.22))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1))
                    .frame(width: slot - 2, height: slot - 2)
                    .matchedGeometryEffect(id: "cycle-highlight", in: ns)
            }
            Image(nsImage: item.icon)
                .resizable()
                .interpolation(.high)
                .frame(width: iconSize, height: iconSize)
                .scaleEffect(isCurrent ? 1.16 : (isNext ? 0.96 : 0.86))
                .opacity(item.available ? (isCurrent ? 1 : (isNext ? 0.92 : 0.6)) : 0.28)
                .saturation(item.available ? 1 : 0)
                .shadow(color: .black.opacity(isCurrent ? 0.25 : 0), radius: 6, y: 3)
            if isNext {
                // 次に切り替わるアプリの印（右上の小さな矢印のバッジ）
                Image(systemName: "arrow.forward.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.accentColor)
                    .offset(x: iconSize / 2 - 2, y: -iconSize / 2 + 2)
                    .transition(.scale.combined(with: .opacity))
            }
        }
        .frame(width: slot, height: slot)
        .accessibilityLabel(item.name + (isCurrent ? "（今）" : isNext ? "（次）" : ""))
    }
}
