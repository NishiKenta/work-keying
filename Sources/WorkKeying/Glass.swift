import AppKit
import SwiftUI
import WorkKeyingCore

// MARK: - Liquid Glass（macOS 26 以降）と多層マテリアル（それより前）の共通部品
//
// Liquid Glass の API は macOS 26 SDK（Swift 6.2 / Xcode 26 以降）にしか無い。古い SDK でもビルドできるよう
// `#if compiler(>=6.2)` で囲み、古い SDK でビルドしたときは、どの macOS でも互換表示（マテリアル）になる。

/// 面をガラスにする。macOS 26 以降は Apple 純正の Liquid Glass（`glassEffect`）、それより前は
/// `.ultraThinMaterial` ＋ 1px の光沢のある縁 ＋ 控えめな影に自動で切り替える（ライト / ダークの両方で読める濃さ）。
struct GlassSurface<S: InsettableShape>: ViewModifier {
    let shape: S
    var interactive = false
    var tint: Color?
    var shadow = true
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            content.glassEffect(glass, in: shape)
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    /// macOS 15 以前（または古い SDK でのビルド）の多層マテリアル。
    private func fallback(_ content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: shape)
            .background(shape.fill((tint ?? .clear).opacity(0.18)))
            .overlay(shape.strokeBorder(GlassEdge.gradient(colorScheme), lineWidth: 1))
            .shadow(color: .black.opacity(shadow ? (colorScheme == .dark ? 0.35 : 0.10) : 0), radius: 8, y: 3)
    }

    #if compiler(>=6.2)
    @available(macOS 26, *)
    private var glass: Glass {
        var g = Glass.regular
        if let tint { g = g.tint(tint.opacity(0.35)) }
        if interactive { g = g.interactive() }
        return g
    }
    #endif
}

/// フォールバック時の 1px の縁（上が明るく下が暗い光沢）。
enum GlassEdge {
    static func gradient(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(colors: scheme == .dark ? [.white.opacity(0.30), .white.opacity(0.06)]
                                               : [.white.opacity(0.95), .black.opacity(0.10)],
                       startPoint: .top, endPoint: .bottom)
    }
}

extension View {
    /// 面をガラスにする（macOS 26 以降は Liquid Glass、それより前はマテリアル＋光沢の縁）。
    func glassSurface<S: InsettableShape>(_ shape: S, interactive: Bool = false, tint: Color? = nil, shadow: Bool = true) -> some View {
        modifier(GlassSurface(shape: shape, interactive: interactive, tint: tint, shadow: shadow))
    }

    /// 同じ GlassContainer の中でガラスどうしを滑らかにつなぐ ID（macOS 26 以降の `glassEffectID`）。
    /// それより前は `matchedGeometryEffect` で同じように移動させる。
    @ViewBuilder
    func glassMorphID<ID: Hashable & Sendable>(_ id: ID, in ns: Namespace.ID) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            glassEffectID(id, in: ns)
        } else {
            matchedGeometryEffect(id: id, in: ns)
        }
        #else
        matchedGeometryEffect(id: id, in: ns)
        #endif
    }
}

/// 選択中の要素だけをガラスにし、選択が移るとガラスが滑らかに次の要素へ移る（ピル・サイドバー・カードの選択）。
/// ガラスは要素そのものに掛ける（背景に置くと、GlassContainer の中で文字がガラスの下になるため）。
struct SelectionGlass<S: InsettableShape>: ViewModifier {
    let selected: Bool
    let shape: S
    let id: String
    let ns: Namespace.ID
    var tint: Color? = nil
    var idle: Color = Color.primary.opacity(0.045)

    func body(content: Content) -> some View {
        if selected {
            content
                .glassSurface(shape, interactive: true, tint: tint, shadow: false)
                .glassMorphID(id, in: ns)
        } else {
            content.background(shape.fill(idle))
        }
    }
}

extension View {
    func selectionGlass<S: InsettableShape>(_ selected: Bool, in shape: S, id: String, ns: Namespace.ID, tint: Color? = nil,
                                            idle: Color = Color.primary.opacity(0.045)) -> some View {
        modifier(SelectionGlass(selected: selected, shape: shape, id: id, ns: ns, tint: tint, idle: idle))
    }
}

/// 中のガラスをまとめて描き、近いものどうしをモーフィングさせる入れ物（macOS 26 以降の `GlassEffectContainer`）。
struct GlassContainer<Content: View>: View {
    var spacing: CGFloat = 8
    @ViewBuilder let content: () -> Content

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: spacing) { content() }
        } else {
            content()
        }
        #else
        content()
        #endif
    }
}

/// ウィンドウ全体の背景になるガラス（AppKit）。macOS 26 以降は `NSGlassEffectView`、それより前は `NSVisualEffectView`。
/// content を中に入れて返す。
@MainActor
enum GlassBackdrop {
    static func make(content: NSView, cornerRadius: CGFloat, fallbackMaterial: NSVisualEffectView.Material = .popover) -> NSView {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView(frame: content.frame)
            glass.cornerRadius = cornerRadius
            glass.style = .regular
            glass.contentView = content
            glass.autoresizingMask = [.width, .height]
            return glass
        }
        #endif
        let blur = NSVisualEffectView(frame: content.frame)
        blur.material = fallbackMaterial
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = cornerRadius
        blur.layer?.cornerCurve = .continuous
        blur.layer?.masksToBounds = true
        content.frame = blur.bounds
        content.autoresizingMask = [.width, .height]
        blur.addSubview(content)
        return blur
    }

    /// Liquid Glass が使えるか（設定画面の表示用）。
    static var isLiquidGlass: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26, *) { return true }
        #endif
        return false
    }
}

// MARK: - キーキャップ

/// ショートカットを Apple 風の等幅キーキャップで表示する（例: ⇧ と Num 1 を別々のキャップに）。
struct KeyCaps: View {
    let combo: KeyCombo
    var size: CGFloat = 11
    var prominent = false

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(combo.keyCaps.enumerated()), id: \.offset) { _, cap in
                KeyCap(text: cap, size: size, prominent: prominent)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(combo.displayString)
    }
}

struct KeyCap: View {
    let text: String
    var size: CGFloat = 11
    var prominent = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Text(text)
            .font(.system(size: size, weight: .medium, design: .monospaced))
            .foregroundStyle(prominent ? Color.white : Color.primary.opacity(0.85))
            .padding(.horizontal, text.count > 1 ? size * 0.5 : size * 0.42)
            .frame(minWidth: size * 1.9, minHeight: size * 1.75)
            .background(
                RoundedRectangle(cornerRadius: size * 0.42, style: .continuous)
                    .fill(prominent ? Color.white.opacity(0.22) : Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.07))
            )
            .overlay(
                RoundedRectangle(cornerRadius: size * 0.42, style: .continuous)
                    .strokeBorder(Color.primary.opacity(prominent ? 0 : 0.14), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(prominent ? 0 : 0.10), radius: 0, y: 0.75)
    }
}

// MARK: - アプリのアイコン

/// コピー元アプリのアイコン（Bundle ID から引く。結果は覚えておく）。
@MainActor
enum AppIconCache {
    private static var icons: [String: NSImage] = [:]
    private static var missing: Set<String> = []
    private static var names: [String: String] = [:]

    static func icon(for bundleID: String?) -> NSImage? {
        guard let id = bundleID, !id.isEmpty, !missing.contains(id) else { return nil }
        if let img = icons[id] { return img }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else {
            missing.insert(id)
            return nil
        }
        let img = NSWorkspace.shared.icon(forFile: url.path)
        img.size = NSSize(width: 32, height: 32)
        icons[id] = img
        names[id] = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        return img
    }

    static func name(for bundleID: String?) -> String? {
        guard let id = bundleID, icon(for: id) != nil else { return nil }
        return names[id]
    }
}

// MARK: - HUD（発動時の小さなガラスのカプセル）

/// 画面下部に小さなガラスのカプセルを出す、フォーカスを奪わない通知。
///
/// - パネルは非アクティブ化（`.nonactivatingPanel`）・キーウィンドウにならない・マウスを受けない。`orderFrontRegardless`
///   で前に出すだけなので、前面のアプリ（音声入力の入力先など）のフォーカスは変わらない
/// - 成功の通知（コピーした・ショートカットを送った・Aqua Voice を呼び出した）は 0.8 秒ほどで消える。設定で OFF にできる
/// - エラー・注意は設定に関係なく、少し長く出す（Toast）
@MainActor
final class HUDModel: ObservableObject {
    @Published var message = ""
    @Published var symbol = "checkmark.circle.fill"
    @Published var visible = false
    @Published var isNotice = false
}

@MainActor
enum HUD {
    /// 成功の通知を出すか（設定 › 一般 の「発動時に HUD を表示」）。AppDelegate が設定に合わせて変える
    static var enabled = true
    private static var panel: HUDPanel?
    private static let model = HUDModel()
    private static var hideWork: DispatchWorkItem?
    private static let size = NSSize(width: 520, height: 64)

    /// 成功の通知（設定で OFF なら出さない）。
    static func success(_ message: String, symbol: String = "checkmark.circle.fill") {
        guard enabled else { return }
        present(message, symbol: symbol, notice: false, duration: 0.8)
    }

    /// エラー・注意（設定に関係なく出す）。
    static func notice(_ message: String, symbol: String) {
        present(message, symbol: symbol, notice: true, duration: 2.4)
    }

    private static func present(_ message: String, symbol: String, notice: Bool, duration: TimeInterval) {
        let p = panel ?? makePanel()
        panel = p
        if let vf = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame {
            p.setFrame(NSRect(x: vf.midX - size.width / 2, y: vf.minY + 72, width: size.width, height: size.height), display: false)
        }
        hideWork?.cancel()
        model.message = message
        model.symbol = symbol
        // 警告の印（⚠︎・×・鍵・手）のときだけ橙色にする
        model.isNotice = notice && ["exclamationmark", "xmark", "lock", "hand"].contains { symbol.contains($0) }
        p.orderFrontRegardless() // キーにもメインにもしない（前面のアプリのフォーカスを変えない）
        withAnimation(.spring(response: 0.32, dampingFraction: 0.72)) { model.visible = true }
        let work = DispatchWorkItem {
            MainActor.assumeIsolated {
                withAnimation(.easeIn(duration: 0.22)) { HUD.model.visible = false }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    MainActor.assumeIsolated { if !HUD.model.visible { HUD.panel?.orderOut(nil) } }
                }
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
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
        let host = NSHostingView(rootView: HUDView(model: model))
        host.frame = NSRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]
        p.contentView = host
        return p
    }
}

/// キーウィンドウにもメインウィンドウにもならないパネル（HUD 用）。
final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

struct HUDView: View {
    @ObservedObject var model: HUDModel

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: model.symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(model.isNotice ? Color.orange : Color.accentColor)
                .symbolRenderingMode(.hierarchical)
            Text(model.message)
                .font(.system(size: 13, weight: .medium))
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .glassSurface(Capsule(), shadow: true)
        .scaleEffect(model.visible ? 1 : 0.86, anchor: .bottom)
        .offset(y: model.visible ? 0 : 10)
        .opacity(model.visible ? 1 : 0)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 6)
    }
}
