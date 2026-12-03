import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import WorkKeyingCore

@MainActor
final class SettingsWindowController {
    private var window: NSWindow?
    private let model: AppModel
    let router = SettingsRouter()

    init(model: AppModel) { self.model = model }

    func show(section: SettingsSection? = nil, editIndex: Int? = nil) {
        if window == nil {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 900, height: 680),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered, defer: false
            )
            w.title = "Work Keying 設定"
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isReleasedWhenClosed = false
            w.minSize = NSSize(width: 760, height: 520)
            w.isMovableByWindowBackground = true
            w.center()
            // 背景はウィンドウの後ろを透かす（その上にガラスのサイドバーとカードを置く）
            let host = NSHostingView(rootView: SettingsView(model: model, router: router))
            let backdrop = NSVisualEffectView(frame: host.frame)
            backdrop.material = .underWindowBackground
            backdrop.blendingMode = .behindWindow
            backdrop.state = .followsWindowActiveState
            host.frame = backdrop.bounds
            host.autoresizingMask = [.width, .height]
            backdrop.addSubview(host)
            w.contentView = backdrop
            window = w
        }
        if let section { router.section = section }
        if let editIndex, model.settings.bindings.indices.contains(editIndex) {
            router.section = .shortcuts
            router.pendingEdit = model.settings.bindings[editIndex]
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    var windowNumber: Int? { window?.windowNumber }
}

/// 設定画面の表示状態（選んでいるセクション・開く編集シート・ショートカットの表示方法・取り込みの確認）。
@MainActor
final class SettingsRouter: ObservableObject {
    @Published var section: SettingsSection = .general
    /// ショートカットのセクションで開く編集シート（スニペットの「ショートカットを割り当て」・--edit-binding）
    @Published var pendingEdit: ShortcutBinding?
    /// ショートカットの表示方法（リスト / テンキー配列）
    @Published var shortcutsView: ShortcutsViewMode = .list
    /// 取り込みの確認待ちの内容
    @Published var pendingImport: PendingImport?
    /// スニペットの取り込みの確認（v0.5: JSON・Clipy の snippets.xml）
    @Published var pendingSnippetImport: PendingSnippetImport?
}

enum ShortcutsViewMode: String, CaseIterable, Identifiable {
    case list, keymap
    var id: String { rawValue }
    var label: String { self == .list ? "リスト" : "テンキー配列" }
    var symbol: String { self == .list ? "list.bullet" : "square.grid.3x3" }
}

/// Arc のサイドバーと同じ並び（一般 / クリップボード / スニペット / ショートカット / 権限）。
enum SettingsSection: String, CaseIterable, Identifiable {
    case general, clipboard, snippets, todo, shortcuts, pointer, permissions
    var id: String { rawValue }

    /// サイドバーの短いラベル
    var label: String {
        switch self {
        case .general: return "一般"
        case .clipboard: return "クリップボード"
        case .snippets: return "スニペット"
        case .todo: return "ToDo"
        case .shortcuts: return "ショートカット"
        case .pointer: return "カーソル速度"
        case .permissions: return "権限"
        }
    }

    var title: String {
        switch self {
        case .general: return "一般"
        case .shortcuts: return "キーボードショートカット"
        case .snippets: return "スニペット"
        case .todo: return "ToDo リスト"
        case .clipboard: return "クリップボード履歴"
        case .pointer: return "押している間のカーソル速度"
        case .permissions: return "プライバシーと権限"
        }
    }

    var subtitle: String {
        switch self {
        case .general: return "入力・HUD・設定の共有・保存先"
        case .shortcuts: return "キー・押し方・操作・有効にするアプリを自由に組み合わせるグローバルショートカット"
        case .snippets: return "変数つきの定型文。パネルやショートカットからすぐコピー"
        case .todo: return "メニューバー・ショートカットから開くコンパクトな ToDo。ローカル保存か Markdown のチェックリストと同期"
        case .clipboard: return "保存する件数・画像・保存しないアプリ"
        case .pointer: return "キーを押している間だけ加速・減速（macOS のトラッキング速度は変えません）"
        case .permissions: return "キーの送出に使うアクセシビリティ"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape.fill"
        case .shortcuts: return "keyboard.fill"
        case .snippets: return "text.bubble.fill"
        case .todo: return "checklist"
        case .clipboard: return "doc.on.clipboard.fill"
        case .pointer: return "cursorarrow.motionlines"
        case .permissions: return "hand.raised.fill"
        }
    }

    var tint: Color {
        switch self {
        case .general: return .gray
        case .shortcuts: return .blue
        case .snippets: return .purple
        case .todo: return .green
        case .clipboard: return .orange
        case .pointer: return .teal
        case .permissions: return .indigo
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var router: SettingsRouter

    var body: some View {
        HStack(spacing: 0) {
            SettingsSidebar(model: model, router: router)
                .frame(width: 184)
                .padding(.leading, 10)
                .padding(.vertical, 10)
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(router.section.title).font(.system(size: 22, weight: .bold))
                    Text(router.section.subtitle).font(.system(size: 12)).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 28)
                .padding(.top, 34)
                .padding(.bottom, 4)
                Group {
                    switch router.section {
                    case .general: GeneralPane(model: model, router: router)
                    case .shortcuts: ShortcutsPane(model: model, router: router)
                    case .snippets: SnippetsPane(model: model, router: router)
                    case .todo: TodoPane(model: model, todo: model.todo, router: router)
                    case .clipboard: ClipboardPane(model: model)
                    case .pointer: CursorSpeedPane(model: model)
                    case .permissions: PermissionsPane(model: model)
                    }
                }
                .scrollContentBackground(.hidden)
                .id(router.section)
                .transition(.opacity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .sheet(item: $router.pendingImport) { pending in
            ImportReviewSheet(model: model, pending: pending) { router.pendingImport = nil }
        }
        .sheet(item: $router.pendingSnippetImport) { pending in
            SnippetImportSheet(model: model, pending: pending) { router.pendingSnippetImport = nil }
        }
    }
}

/// 左のコンパクトなガラスのサイドバー（アイコン＋短いラベル）。下部に設定の書き出し・読み込み。
struct SettingsSidebar: View {
    @ObservedObject var model: AppModel
    @ObservedObject var router: SettingsRouter
    @Namespace private var ns

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "command.square.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.accentColor.gradient)
                Text("Work Keying").font(.system(size: 13, weight: .semibold))
            }
            .padding(.horizontal, 12)
            .padding(.top, 34) // 信号ボタンの下
            .padding(.bottom, 14)
            GlassContainer(spacing: 4) {
                VStack(spacing: 3) {
                    ForEach(SettingsSection.allCases) { s in item(s) }
                }
            }
            .padding(.horizontal, 6)
            Spacer(minLength: 12)
            VStack(alignment: .leading, spacing: 2) {
                Text("設定の共有").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                    .padding(.horizontal, 10).padding(.bottom, 2)
                SidebarButton(symbol: "square.and.arrow.up", label: "書き出す…") { SettingsTransferUI.export(model: model) }
                SidebarButton(symbol: "square.and.arrow.down", label: "読み込む…") { SettingsTransferUI.chooseImport(router: router) }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 12)
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .glassSurface(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    private func item(_ s: SettingsSection) -> some View {
        let selected = router.section == s
        return Button {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { router.section = s }
        } label: {
            HStack(spacing: 9) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(s.tint.gradient)
                    .frame(width: 22, height: 22)
                    .overlay(Image(systemName: s.symbol).font(.system(size: 10.5, weight: .semibold)).foregroundStyle(.white))
                Text(s.label).font(.system(size: 12.5, weight: selected ? .semibold : .regular))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .selectionGlass(selected, in: RoundedRectangle(cornerRadius: 10, style: .continuous), id: "sidebar-selection", ns: ns,
                            idle: .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.78))
    }
}

struct SidebarButton: View {
    let symbol: String
    let label: String
    let action: () -> Void
    @StateObject private var _hover = Box<Bool>(false)

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 11, weight: .medium)).frame(width: 18)
                Text(label).font(.system(size: 12))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(_hover.value ? 0.07 : 0)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .onHover { _hover.value = $0 }
    }
}

// MARK: 設定の書き出し・読み込み

struct PendingImport: Identifiable {
    let id = UUID()
    let fileName: String
    let export: SettingsExport
}

@MainActor
enum SettingsTransferUI {
    /// 最後に選んだファイルの読み込みだけを確認画面に出す（先に選んだファイルの遅い読み込み結果で入れ替えない。
    /// v0.3 第2回レビュー 軽微1）
    private static var importToken = OperationToken()

    static func export(model: AppModel) {
        let data: Data
        do { data = try model.exportSettingsData() } catch let e as SettingsTransfer.ImportError {
            // 読み込みと同じ検証に通らない（長すぎる項目など）。どの項目かを示す
            Toast.show("書き出せません: \(e.message)", symbol: "exclamationmark.triangle.fill")
            return
        } catch {
            Toast.show("設定を書き出せませんでした", symbol: "exclamationmark.triangle.fill")
            return
        }
        let p = NSSavePanel()
        p.allowedContentTypes = [.json]
        p.nameFieldStringValue = SettingsTransfer.suggestedFileName()
        p.message = "ショートカットのルールとスニペットの本文を、暗号化していない JSON で書き出します（自分だけが読める権限で保存。アプリの場所・URL スキームの許可は含みません）"
        guard p.runModal() == .OK, let url = p.url else { return }
        do {
            try SettingsTransfer.writeExport(data, to: url) // 0600（スニペット本文を含む平文のため）
            HUD.success("設定を書き出しました", symbol: "square.and.arrow.up.fill")
        } catch {
            Toast.show("ファイルに書けませんでした（\(error.localizedDescription)）", symbol: "exclamationmark.triangle.fill")
        }
    }

    static func chooseImport(router: SettingsRouter) {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.json]
        p.allowsMultipleSelection = false
        p.canChooseDirectories = false
        p.message = "Work Keying から書き出した設定ファイル（JSON）を選んでください"
        guard p.runModal() == .OK, let url = p.url else { return }
        // リンクをたどらずに開き、同じファイル記述子で種類と大きさを確かめて、上限まで読む（バックグラウンドで）
        let path = url.path
        let name = url.lastPathComponent
        let op = importToken.begin()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = SettingsTransfer.readImportFile(path: path).flatMap(SettingsTransfer.parse)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard importToken.isCurrent(op) else { return } // 後から別のファイルを選んだ
                    switch result {
                    case .failure(let e): Toast.show(e.message, symbol: "exclamationmark.triangle.fill")
                    case .success(let e): router.pendingImport = PendingImport(fileName: name, export: e)
                    }
                }
            }
        }
    }
}

/// 取り込みの確認（取り込み方・件数・変えるもの）。「取り込む」までは何も変えない。
struct ImportReviewSheet: View {
    @ObservedObject var model: AppModel
    let pending: PendingImport
    let onClose: () -> Void
    @StateObject private var mode = Box<SettingsTransfer.ImportMode>(.merge)

    var body: some View {
        let plan = SettingsTransfer.plan(pending.export, current: model.settings, currentSnippets: model.snippets, mode: mode.value)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "square.and.arrow.down.fill").font(.system(size: 20)).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("設定を読み込む").font(.headline)
                    Text("\(pending.fileName) — Work Keying \(pending.export.appVersion) で書き出し")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            Picker("取り込み方", selection: $mode.value) {
                ForEach(SettingsTransfer.ImportMode.allCases) { m in Text(m.label).tag(m) }
            }
            .pickerStyle(.segmented)
            VStack(alignment: .leading, spacing: 6) {
                Label("ルール \(plan.report.importedBindings) 件・スニペット \(plan.report.importedSnippets) 件を\(mode.value == .replace ? "今の設定と置き換えます" : "今の設定に追加します")",
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                ForEach(plan.report.notes, id: \.self) { n in
                    Label(n, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                Label("取り込む前に、今の settings.json と snippets.json を別名（.backup-before-import-<日時>）で保存し、両方を保存して確定できたときだけ切り替えます。URL スキームの許可・履歴・ほかの設定は変えません。",
                      systemImage: "externaldrive.badge.checkmark")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            if let reason = model.importBlockedReason {
                Label(reason, systemImage: "xmark.octagon.fill").foregroundStyle(.red).font(.callout)
            }
            HStack {
                Spacer()
                Button("キャンセル", action: onClose).keyboardShortcut(.cancelAction)
                Button("取り込む") {
                    switch model.applyImport(plan) {
                    case .success:
                        HUD.success("設定を読み込みました（ルール \(plan.report.importedBindings)・スニペット \(plan.report.importedSnippets)）",
                                    symbol: "square.and.arrow.down.fill")
                        onClose()
                    case .failure(let f):
                        Toast.show(f.message, symbol: "exclamationmark.triangle.fill")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.importBlockedReason != nil)
            }
        }
        .padding(22)
        .frame(width: 520)
    }
}

// MARK: 一般

struct GeneralPane: View {
    @ObservedObject var model: AppModel
    @ObservedObject var router: SettingsRouter

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $model.settings.autoPaste) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("選んだらすぐ貼り付ける（自動ペースト）")
                        Text("パネルで履歴・スニペットを選ぶ（↩・⌘1〜9・ダブルクリック）と、コピーしてパネルを閉じ、元のアプリへそのまま貼り付けます。⌥↩・⌥ダブルクリック・右クリックの「コピーのみ」はコピーだけ。元のアプリへ戻れなかったとき（別のアプリへ切り替えた・アプリが終了した・一時停止中など）は貼り付けずにコピーだけにして知らせます。アクセシビリティ権限が必要です。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                PanelPlacementPicker(model: model, showsCaption: true)
            } header: { Text("パネル") }

            Section {
                Toggle(isOn: $model.settings.commandKanaSwitch) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("左右の ⌘ 空打ちで「英数 / かな」を切り替え")
                        Text("左 ⌘ だけを押して離すと英数、右 ⌘ だけでかな。US 配列キーボード向け。アクセシビリティ権限が必要です。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $model.settings.showsHUD) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("発動時に HUD を表示")
                        Text("コピー・ショートカット・音声入力の呼び出し時に、画面下部へ小さなガラスのカプセルを 0.8 秒ほど出します。フォーカスは奪いません（エラーの通知はこの設定に関係なく出ます）。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: { Text("入力と表示") }

            Section {
                HStack(spacing: 10) {
                    Button { SettingsTransferUI.export(model: model) } label: { Label("書き出す…", systemImage: "square.and.arrow.up") }
                    Button { SettingsTransferUI.chooseImport(router: router) } label: { Label("読み込む…", systemImage: "square.and.arrow.down") }
                    Spacer()
                }
            } header: { Text("設定の共有（JSON）") } footer: {
                Text("ショートカットのルールとスニペットを JSON で書き出し・読み込みできます（社内での共有向け）。書き出すファイルはスニペット本文を含む平文なので、自分だけが読める権限で保存します。読み込むときは形式・大きさを確かめ、⌘V を使うルールは取り込まず、独自の URL スキームのルールは無効にして取り込みます。今の設定は先に別名で保存します。")
                    .footnote()
            }

            Section {
                LabeledContent {
                    Button("もう一度表示…") { OnboardingController.shared.show(model: model) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("はじめのガイド（3ステップ）")
                        Text("アクセシビリティの確認・始め方の選択・ショートカットの確認").font(.caption).foregroundStyle(.secondary)
                    }
                }
                LabeledContent("外観") {
                    Text(GlassBackdrop.isLiquidGlass ? "Liquid Glass（macOS 26 以降）" : "すりガラス（macOS 15 以前の互換表示）")
                        .foregroundStyle(.secondary)
                }
            } header: { Text("はじめに") }

            if model.settings.bindings.contains(where: { $0.action == .toggleDictation }) {
            Section {
                Picker("音声入力の切り替え方法", selection: dictationKind) {
                    Text("Control キーを2回押す").tag(0)
                    Text("任意のショートカット").tag(1)
                }
                if case .combo(let c) = model.settings.dictationTrigger {
                    LabeledContent("送るショートカット") {
                        ShortcutRecorder(combo: Binding(
                            get: { c },
                            set: { new in
                                // ⌘V は手動の貼り付け用に予約（送ると前面のアプリに貼り付けてしまう）
                                guard !ShortcutValidator.isReserved(new) else { NSSound.beep(); return }
                                model.settings.dictationTrigger = .combo(new)
                            }
                        ))
                    }
                }
                Text("v0.1 の「音声入力 ON/OFF」の割り当てで使う送り方です。システム設定 › キーボード › 音声入力 の「ショートカット」を同じものに設定してください。Typeless・Aqua Voice などは キーボードショートカット の「音声入力 / キー送出」で設定できます。")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("音声入力（v0.1 の割り当て）") }
            }

            Section {
                LabeledContent("パネルを開く") {
                    if let c = model.settings.bindings.first(where: { $0.action == .showPanel })?.combo {
                        KeyCaps(combo: c, size: 12)
                    } else {
                        Text("未設定").foregroundStyle(.secondary)
                    }
                }
                LabeledContent {
                    if model.store.isAvailable {
                        Button("Finder で表示") { NSWorkspace.shared.activateFileViewerSelecting([model.paths.root]) }
                    } else {
                        Label("使用できません", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("データの保存先（固定）")
                        Text(model.displayDataPath)
                            .font(.caption).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                }
                LabeledContent("バージョン") {
                    Text(model.appVersion).foregroundStyle(.secondary)
                }
            } header: { Text("Work Keying") } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("保存先は変更できません（Work Keying 専用のフォルダだけを使います）。")
                    if !model.store.isAvailable {
                        Label("このフォルダを Work Keying 専用として使えないため（リンクや別の所有者のフォルダなど）、履歴・設定・スニペットは保存されず、終了すると消えます。", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    } else if !model.store.imagesAvailable {
                        Label("images フォルダを Work Keying 専用として使えないため、画像は保存しません。", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    if model.importUnresolved {
                        // 取り込み中の記録が残っている間は、設定・スニペットを保存しない（次の起動の復旧で消えてしまうため）
                        Label("前回の設定の取り込みが完了していません（取り込み中の記録 \(DataStore.importJournalName) が残っています）。次の起動で取り込み前の設定に戻すため、それまで設定・スニペットの変更は保存しません。Work Keying を再起動すると、復旧をもう一度試みます。下のボタンで記録を退避すると、取り込み前には戻さず、いまの内容のまま保存を再開します（取り込み前の複製 .backup-before-import- は残ります）。", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    let unreadable = model.unreadableFiles.filter { $0 != DataStore.importJournalName }
                    if !unreadable.isEmpty {
                        Label("読み込めなかったファイル（新しい版で保存された設定・移行前に複製できなかったファイルを含む）があります（\(unreadable.joined(separator: "、"))）。上書きせずに残しており、この起動中の変更は保存されません。画像は消さず、新しい画像のコピーも取り込みません。", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    if !model.unreadableFiles.isEmpty {
                        Button(unreadable.isEmpty ? "取り込み中の記録を別名で退避して、保存を再開…" : "読めないファイルを別名で退避して、保存を再開…") {
                            model.preserveUnreadableAndResume()
                        }
                        .controlSize(.small)
                    }
                    if !model.saveFailedFiles.isEmpty {
                        Label("保存できませんでした（\(model.saveFailedFiles.sorted().joined(separator: "、"))）。ディスクの空きなどを確認してください。保存できるまで、履歴から外した画像も消しません。", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Button("もう一度保存") { model.retryFailedSaves() }
                            .controlSize(.small)
                    }
                    if model.imageDeletesBlocked {
                        // 参照を確かめられない間は、画像を1枚も消さない（履歴の複製・退避が参照する画像を守るため）
                        Label("保存先にある履歴ファイル（名前に history を含むファイル。複製・退避を含む）のどれかを読めない・JSON として解釈できないため、どの画像が使われているか確かめられず、画像の削除を止めています。壊れた複製・退避を保存先から別の場所へ移動すると再開します。", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Button("画像の削除を再試行") { model.retryFailedSaves() }
                            .controlSize(.small)
                    } else if model.pendingImageDeletes > 0 {
                        Label("履歴から外した画像のうち \(model.pendingImageDeletes) 件をまだ削除できていません（ファイルのロックなど）。次の保存でも再試行します。", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Button("画像の削除を再試行") { model.retryFailedSaves() }
                            .controlSize(.small)
                    }
                    if !model.startupBackups.isEmpty {
                        Label("起動時に保存ファイルを複製しました（設定の移行・件数の上限の適用の前）: \(model.startupBackups.joined(separator: "、"))。元に戻す必要が無ければ消してかまいません。", systemImage: "info.circle.fill")
                    }
                    if !model.legacyDataLocations.isEmpty {
                        Label("以前の保存先（WORK_KEYING_DATA_DIR）にデータが残っています。この版では読み込みません: \(model.legacyDataLocations.map { Self.displayPath($0) }.joined(separator: "、"))。移す手順（今の保存先の退避、images フォルダを含めたコピー）は README の「旧版の保存先から移す」を参照してください。", systemImage: "info.circle.fill")
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
    }

    static func displayPath(_ url: URL) -> String {
        (url.path as NSString).abbreviatingWithTildeInPath
    }

    private var dictationKind: Binding<Int> {
        Binding(
            get: { if case .combo = model.settings.dictationTrigger { return 1 } else { return 0 } },
            set: { v in
                model.settings.dictationTrigger = v == 0
                    ? .doubleControl
                    : .combo(KeyCombo(keyCode: 0x02, modifiers: KeyCombo.option | KeyCombo.cmd))
            }
        )
    }
}

// MARK: スニペット

/// スニペットの一覧の絞り込み（フォルダ）
enum SnippetFolderFilter: Hashable {
    case all
    case folder(UUID)
    case unfiled
}

/// パネル（クリップボード・スニペット）を開く位置の切り替え（v0.6.2）。設定 › 一般 と 設定 › スニペット の両方に出し、1 クリックで切り替える。
struct PanelPlacementPicker: View {
    @ObservedObject var model: AppModel
    /// 説明の文を出す（一般の画面）。スニペットの画面ではフォルダのバーに収まるよう、切り替えだけにする
    var showsCaption: Bool

    var body: some View {
        if showsCaption {
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent("パネルを開く位置") { picker }
                Text("「画面の中央」はマウスのある画面の中央やや上（これまでどおり）。「マウスの位置」はパネルの左上をマウスの位置に合わせ、画面の端ではパネル全体が見えるよう内側へ寄せます（複数の画面ではマウスのある画面に出します）。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else {
            picker.help("パネルを開く位置（設定 › 一般 と同じ設定）")
        }
    }

    private var picker: some View {
        Picker("パネルを開く位置", selection: $model.settings.panelPlacement) {
            ForEach(PanelPlacement.allCases) { p in
                Label(p.title, systemImage: p.symbol).tag(p)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
    }
}

struct SnippetsPane: View {
    @ObservedObject var model: AppModel
    @ObservedObject var router: SettingsRouter
    @StateObject private var _selected = Box<UUID?>(nil)
    private var selected: UUID? { get { _selected.value } nonmutating set { _selected.value = newValue } }
    @StateObject private var _filter = Box<String>("")
    @StateObject private var _folder = Box<SnippetFolderFilter>(.all)
    private var folder: SnippetFolderFilter { get { _folder.value } nonmutating set { _folder.value = newValue } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            folderBar
            HStack(alignment: .top, spacing: 14) {
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.secondary)
                        TextField("タイトル・タグで絞り込み", text: $_filter.value).textFieldStyle(.plain).font(.system(size: 12))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    Divider()
                    List(selection: $_selected.value) {
                        ForEach(visible) { s in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(s.title.isEmpty ? "無題" : s.title).lineLimit(1)
                                HStack(spacing: 4) {
                                    if folder == .all, let f = model.settings.snippetFolders.first(where: { $0.id == s.folderID }) {
                                        Label(f.title, systemImage: "folder").font(.caption).foregroundStyle(.secondary).labelStyle(.titleAndIcon)
                                    }
                                    if !s.keyword.isEmpty { Text(s.keyword).font(.caption).foregroundStyle(.secondary) }
                                    ForEach(s.tags.prefix(3), id: \.self) { t in TagChip(text: t, small: true) }
                                }
                            }
                            .padding(.vertical, 2)
                            .tag(s.id)
                        }
                        .onMove { from, to in
                            // 絞り込み中は並び替えない（見えていない項目との位置関係が分からないため。上下のボタンは使える）
                            guard _filter.value.isEmpty, folder == .all else { return }
                            model.snippets.move(fromOffsets: from, toOffset: to)
                        }
                    }
                    .scrollContentBackground(.hidden)
                    Divider()
                    HStack(spacing: 0) {
                        Button { addSnippet() } label: { Image(systemName: "plus").frame(width: 26, height: 22) }.help("追加")
                        Button { removeSelected() } label: { Image(systemName: "minus").frame(width: 26, height: 22) }
                            .disabled(selected == nil).help("削除")
                        Divider().frame(height: 14).padding(.horizontal, 4)
                        Button { moveSelected(-1) } label: { Image(systemName: "chevron.up").frame(width: 24, height: 22) }
                            .disabled(!canMove(-1)).help("上へ")
                        Button { moveSelected(1) } label: { Image(systemName: "chevron.down").frame(width: 24, height: 22) }
                            .disabled(!canMove(1)).help("下へ")
                        Spacer()
                        Text("\(visible.count) 件").font(.caption).foregroundStyle(.secondary).padding(.trailing, 6)
                    }
                    .buttonStyle(.borderless)
                    .padding(4)
                }
                .frame(width: 232)
                .glassSurface(RoundedRectangle(cornerRadius: 14, style: .continuous), shadow: false)
                if let idx = model.snippets.firstIndex(where: { $0.id == selected }) {
                    SnippetEditor(snippet: $model.snippets[idx], model: model, router: router)
                } else {
                    Text("スニペットを選択してください").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .onAppear { if selected == nil { selected = visible.first?.id } }
        .onChange(of: model.settings.snippetFolders) {
            // 消したフォルダを選んでいたら「すべて」へ
            if case .folder(let id) = folder, !model.settings.snippetFolders.contains(where: { $0.id == id }) { folder = .all }
        }
    }

    // MARK: フォルダのバー（すべて / 各フォルダ / 未分類 ＋ フォルダの操作・書き出し・読み込み）

    private var folderBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    chip(.all, title: "すべて", symbol: "square.stack", count: model.snippets.count)
                    ForEach(model.settings.snippetFolders) { f in
                        chip(.folder(f.id), title: f.title, symbol: "folder",
                             count: SnippetLibrary.snippets(in: f.id, from: model.snippets, folders: model.settings.snippetFolders).count)
                    }
                    let unfiled = SnippetLibrary.snippets(in: nil, from: model.snippets, folders: model.settings.snippetFolders).count
                    if unfiled > 0 { chip(.unfiled, title: SnippetLibrary.unfiledTitle, symbol: "tray", count: unfiled) }
                }
                .padding(.vertical, 2)
            }
            Menu {
                Button { newFolder() } label: { Label("新しいフォルダ…", systemImage: "folder.badge.plus") }
                    .disabled(model.settings.snippetFolders.count >= SnippetLibrary.maxFolders)
                if case .folder(let id) = folder {
                    Button { renameFolder(id) } label: { Label("名前を変更…", systemImage: "pencil") }
                    Button { model.moveSnippetFolder(id, by: -1) } label: { Label("前へ移動", systemImage: "arrow.left") }
                        .disabled(model.settings.snippetFolders.first?.id == id)
                    Button { model.moveSnippetFolder(id, by: 1) } label: { Label("後ろへ移動", systemImage: "arrow.right") }
                        .disabled(model.settings.snippetFolders.last?.id == id)
                    Divider()
                    Button(role: .destructive) { deleteFolder(id) } label: { Label("フォルダを削除…", systemImage: "trash") }
                }
                Divider()
                Button { SnippetTransferUI.export(model: model) } label: { Label("フォルダとスニペットを JSON に書き出す…", systemImage: "square.and.arrow.up") }
                Button { SnippetTransferUI.chooseImport(router: router) } label: {
                    Label("読み込む（JSON・Clipy の snippets.xml）…", systemImage: "square.and.arrow.down")
                }
            } label: { Label("フォルダ", systemImage: "folder.badge.gearshape") }
                .fixedSize()
            PanelPlacementPicker(model: model, showsCaption: false)
        }
    }

    private func chip(_ f: SnippetFolderFilter, title: String, symbol: String, count: Int) -> some View {
        let on = folder == f
        return Button {
            withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) { folder = f }
            selected = visible.first?.id
        } label: {
            HStack(spacing: 5) {
                Image(systemName: on && symbol == "folder" ? "folder.fill" : symbol).font(.system(size: 10.5, weight: .semibold))
                Text(title).font(.system(size: 12, weight: on ? .semibold : .medium)).lineLimit(1)
                Text("\(count)").font(.system(size: 10, weight: .medium, design: .rounded)).foregroundStyle(.secondary).monospacedDigit()
            }
            .foregroundStyle(on ? Color.primary : Color.secondary)
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(Capsule().fill(on ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05)))
            .overlay(Capsule().strokeBorder(on ? Color.accentColor.opacity(0.5) : Color.clear, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var visible: [Snippet] {
        let inFolder: [Snippet]
        switch folder {
        case .all: inFolder = model.snippets
        case .folder(let id): inFolder = SnippetLibrary.snippets(in: id, from: model.snippets, folders: model.settings.snippetFolders)
        case .unfiled: inFolder = SnippetLibrary.snippets(in: nil, from: model.snippets, folders: model.settings.snippetFolders)
        }
        let q = PanelSearch.normalize(_filter.value)
        guard !q.isEmpty else { return inFolder }
        return inFolder.filter { s in
            ([s.title, s.keyword] + s.tags).contains { PanelSearch.normalize($0).contains(q) }
        }
    }

    private func addSnippet() {
        var folderID: UUID?
        if case .folder(let id) = folder { folderID = id }
        let s = Snippet(title: "新しいスニペット", body: "{{clipboard}}", keyword: "", folderID: folderID)
        model.snippets.append(s)
        selected = s.id
        _filter.value = ""
    }

    private func removeSelected() {
        guard let id = selected, let i = model.snippets.firstIndex(where: { $0.id == id }) else { return }
        let list = visible
        let pos = list.firstIndex { $0.id == id } ?? 0
        model.snippets.remove(at: i)
        let after = visible
        selected = after.indices.contains(pos) ? after[pos].id : after.last?.id
    }

    /// 見えている一覧の中で、となりの項目と入れ替えられるか
    private func neighbor(_ d: Int) -> (Int, Int)? {
        guard let id = selected else { return nil }
        let list = visible
        guard let pos = list.firstIndex(where: { $0.id == id }), list.indices.contains(pos + d),
              let a = model.snippets.firstIndex(where: { $0.id == id }),
              let b = model.snippets.firstIndex(where: { $0.id == list[pos + d].id }) else { return nil }
        return (a, b)
    }

    private func canMove(_ d: Int) -> Bool { neighbor(d) != nil }

    private func moveSelected(_ d: Int) {
        guard let (a, b) = neighbor(d) else { return }
        model.snippets.swapAt(a, b)
    }

    // MARK: フォルダの操作

    private func newFolder() {
        guard let name = TextPrompt.ask(title: "新しいフォルダ", message: "フォルダの名前を入力してください", defaultValue: "",
                                        ok: "作成") else { return }
        if let f = model.addSnippetFolder(name) { folder = .folder(f.id) }
    }

    private func renameFolder(_ id: UUID) {
        let current = model.settings.snippetFolders.first { $0.id == id }?.title ?? ""
        guard let name = TextPrompt.ask(title: "フォルダの名前を変更", message: "新しい名前を入力してください", defaultValue: current,
                                        ok: "変更") else { return }
        model.renameSnippetFolder(id, to: name)
    }

    private func deleteFolder(_ id: UUID) {
        let title = model.settings.snippetFolders.first { $0.id == id }?.title ?? ""
        let count = SnippetLibrary.snippets(in: id, from: model.snippets, folders: model.settings.snippetFolders).count
        let a = NSAlert()
        a.messageText = "フォルダ「\(title)」を削除しますか？"
        a.informativeText = count == 0 ? "フォルダは空です。" : "中のスニペット \(count) 件は「未分類」に移すか、一緒に削除できます。"
        a.addButton(withTitle: count == 0 ? "削除" : "未分類に移して削除")
        if count > 0 { a.addButton(withTitle: "スニペットも削除") }
        a.addButton(withTitle: "キャンセル")
        let r = a.runModal()
        switch r {
        case .alertFirstButtonReturn: model.deleteSnippetFolder(id, deletingSnippets: false)
        case .alertSecondButtonReturn where count > 0: model.deleteSnippetFolder(id, deletingSnippets: true)
        default: return
        }
        folder = .all
    }
}

/// 1 行の文字を入力してもらう（フォルダの名前）。キャンセルなら nil。
@MainActor
enum TextPrompt {
    static func ask(title: String, message: String, defaultValue: String, ok: String) -> String? {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = message
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.stringValue = defaultValue
        field.placeholderString = "例: 定型文"
        a.accessoryView = field
        a.addButton(withTitle: ok)
        a.addButton(withTitle: "キャンセル")
        a.window.initialFirstResponder = field
        guard a.runModal() == .alertFirstButtonReturn else { return nil }
        let v = SnippetLibrary.normalizedTitle(field.stringValue)
        return v.isEmpty ? nil : v
    }
}

// MARK: スニペットの書き出し・読み込み（v0.5）

struct PendingSnippetImport: Identifiable {
    let id = UUID()
    let fileName: String
    let parsed: SnippetTransfer.Parsed
}

@MainActor
enum SnippetTransferUI {
    private static var importToken = OperationToken()

    struct ReadFailure: Error { let message: String }

    static func export(model: AppModel) {
        let data: Data
        do { data = try model.exportSnippetsData() } catch let e as SnippetTransfer.ParseError {
            Toast.show("書き出せません: \(e.message)", symbol: "exclamationmark.triangle.fill")
            return
        } catch {
            Toast.show("スニペットを書き出せませんでした", symbol: "exclamationmark.triangle.fill")
            return
        }
        let p = NSSavePanel()
        p.allowedContentTypes = [.json]
        p.nameFieldStringValue = SnippetTransfer.suggestedFileName()
        p.message = "フォルダとスニペットの本文を、暗号化していない JSON で書き出します（自分だけが読める権限で保存）。社内で配るときは中身を確認してください"
        guard p.runModal() == .OK, let url = p.url else { return }
        do {
            try SettingsTransfer.writeExport(data, to: url)
            HUD.success("スニペットを書き出しました", symbol: "square.and.arrow.up.fill")
        } catch {
            Toast.show("ファイルに書けませんでした（\(error.localizedDescription)）", symbol: "exclamationmark.triangle.fill")
        }
    }

    static func chooseImport(router: SettingsRouter) {
        let p = NSOpenPanel()
        p.allowedContentTypes = [.json, .xml]
        p.allowsMultipleSelection = false
        p.canChooseDirectories = false
        p.message = "Work Keying のスニペット（JSON）か、Clipy から書き出した snippets.xml を選んでください"
        guard p.runModal() == .OK, let url = p.url else { return }
        let path = url.path
        let name = url.lastPathComponent
        let op = importToken.begin()
        DispatchQueue.global(qos: .userInitiated).async {
            // リンクをたどらず、通常のファイルだけを上限まで読む（設定の読み込みと同じ）
            let result: Result<SnippetTransfer.Parsed, ReadFailure> = {
                switch SettingsTransfer.readImportFile(path: path) {
                case .failure(let e): return .failure(ReadFailure(message: e.message))
                case .success(let d):
                    switch SnippetTransfer.parse(d) {
                    case .failure(let e): return .failure(ReadFailure(message: e.message))
                    case .success(let p): return .success(p)
                    }
                }
            }()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard importToken.isCurrent(op) else { return }
                    switch result {
                    case .failure(let f): Toast.show(f.message, symbol: "exclamationmark.triangle.fill")
                    case .success(let parsed): router.pendingSnippetImport = PendingSnippetImport(fileName: name, parsed: parsed)
                    }
                }
            }
        }
    }
}

/// スニペットの取り込みの確認（今のスニペットに追加する。今のスニペット・フォルダは変えない）。
struct SnippetImportSheet: View {
    @ObservedObject var model: AppModel
    let pending: PendingSnippetImport
    let onClose: () -> Void

    var body: some View {
        let plan = SnippetTransfer.plan(pending.parsed, currentFolders: model.settings.snippetFolders, currentSnippets: model.snippets)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "square.and.arrow.down.fill").font(.system(size: 20)).foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("スニペットを読み込む").font(.headline)
                    Text("\(pending.fileName) — \(pending.parsed.source.label)")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Label("フォルダ \(pending.parsed.folders.count) 個・スニペット \(pending.parsed.snippets.count) 件のうち、新しいフォルダ \(plan.report.addedFolders) 個・スニペット \(plan.report.addedSnippets) 件を追加します",
                      systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                ForEach(plan.report.notes, id: \.self) { n in
                    Label(n, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                Label("同じ名前のフォルダがあれば、そのフォルダに入れます。今のスニペット・フォルダ・ショートカットは変えません。取り込む前に settings.json と snippets.json を別名で保存します。",
                      systemImage: "externaldrive.badge.checkmark")
                    .foregroundStyle(.secondary)
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            if let reason = model.importBlockedReason {
                Label(reason, systemImage: "xmark.octagon.fill").foregroundStyle(.red).font(.callout)
            }
            HStack {
                Spacer()
                Button("キャンセル", action: onClose).keyboardShortcut(.cancelAction)
                Button("追加する") {
                    switch model.applySnippetImport(plan) {
                    case .success:
                        HUD.success("スニペット \(plan.report.addedSnippets) 件を読み込みました", symbol: "square.and.arrow.down.fill")
                        onClose()
                    case .failure(let f):
                        Toast.show(f.message, symbol: "exclamationmark.triangle.fill")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(model.importBlockedReason != nil || plan.report.addedSnippets + plan.report.addedFolders == 0)
            }
        }
        .padding(22)
        .frame(width: 520)
    }
}

struct TagChip: View {
    let text: String
    var small = false
    var body: some View {
        Text("#" + text)
            .font(.system(size: small ? 9.5 : 11, weight: .medium))
            .padding(.horizontal, small ? 5 : 7)
            .padding(.vertical, small ? 1 : 2)
            .background(Capsule().fill(Color.purple.opacity(0.14)))
            .foregroundStyle(Color.purple)
    }
}

struct SnippetEditor: View {
    @Binding var snippet: Snippet
    @ObservedObject var model: AppModel
    @ObservedObject var router: SettingsRouter
    @StateObject private var tagText = Box<String>("")
    @StateObject private var editingID = Box<UUID?>(nil)

    var body: some View {
        Form {
            Section {
                TextField("タイトル", text: $snippet.title)
                Picker("フォルダ", selection: $snippet.folderID) {
                    Text(SnippetLibrary.unfiledTitle).tag(UUID?.none)
                    ForEach(model.settings.snippetFolders) { f in Text(f.title).tag(UUID?.some(f.id)) }
                    if let id = snippet.folderID, !model.settings.snippetFolders.contains(where: { $0.id == id }) {
                        Text("（削除済み → 未分類）").tag(UUID?.some(id))
                    }
                }
                TextField("キーワード", text: $snippet.keyword, prompt: Text("検索用（例: yaku）"))
                TextField("タグ", text: $tagText.value, prompt: Text("カンマ・空白区切り（例: 翻訳, AI）"))
                    .onSubmit { commitTags() }
                    .onChange(of: tagText.value) { commitTags() }
                if !snippet.tags.isEmpty {
                    HStack(spacing: 4) { ForEach(snippet.tags, id: \.self) { TagChip(text: $0) } }
                }
            }
            let problems = SnippetTransfer.problems(of: snippet)
            if !problems.isEmpty {
                Section {
                    Label("書き出し・読み込みの上限を超えています: \(problems.joined(separator: "、"))。このままでも使えますが、JSON に書き出すには短くしてください",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            Section {
                TextEditor(text: $snippet.body)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(minHeight: 170)
                    .scrollContentBackground(.hidden)
            } header: {
                Text("本文")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text("変数を挿入:")
                        ForEach(SnippetExpander.variables, id: \.name) { v in
                            Button(v.name) { snippet.body += v.name }
                                .font(.system(size: 11, design: .monospaced))
                                .controlSize(.small)
                                .help(v.detail)
                        }
                    }
                    Text(SnippetExpander.variables.map { "\($0.name) = \($0.detail)" }.joined(separator: "、") + "。クリップボードが機密扱いのときはコピーを中止します。")
                }
                .footnote()
            }
            Section {
                let assigned = model.settings.bindings.filter { $0.action == .expandSnippet(id: snippet.id) }
                if assigned.isEmpty {
                    Text("割り当てはありません").foregroundStyle(.secondary)
                } else {
                    ForEach(assigned) { b in
                        HStack {
                            KeyCaps(combo: b.combo, size: 11)
                            if !b.enabled { Text("無効").font(.caption).foregroundStyle(.secondary) }
                            Spacer()
                        }
                    }
                }
                Button { assignShortcut() } label: { Label("ショートカットを割り当て…", systemImage: "keyboard") }
            } header: { Text("ショートカット") } footer: {
                Text("テンキーなどのキー1つで、このスニペットを展開してクリップボードへコピーできます（貼り付けは ⌘V）。").footnote()
            }
        }
        .formStyle(.grouped)
        .onAppear { syncTagText() }
        .onChange(of: snippet.id) { syncTagText() }
    }

    private func syncTagText() {
        editingID.value = snippet.id
        tagText.value = snippet.tags.joined(separator: ", ")
    }

    private func commitTags() {
        guard editingID.value == snippet.id else { return }
        let parsed = Snippet.parseTags(tagText.value)
        if parsed != snippet.tags { snippet.tags = parsed }
    }

    /// 空いている F13〜F20 を仮のトリガーにして、ショートカットの編集シートを開く（保存するまで一覧には入らない）。
    private func assignShortcut() {
        router.pendingEdit = ShortcutBinding(combo: ShortcutsPane.spareCombo(model.settings.bindings), action: .expandSnippet(id: snippet.id))
        withAnimation { router.section = .shortcuts }
    }
}

// MARK: クリップボード

struct ClipboardPane: View {
    @ObservedObject var model: AppModel
    @StateObject private var _newExcluded = Box<String>("")
    private var newExcluded: String { get { _newExcluded.value } nonmutating set { _newExcluded.value = newValue } }
    @StateObject private var _confirmClear = Box<Bool>(false)
    private var confirmClear: Bool { get { _confirmClear.value } nonmutating set { _confirmClear.value = newValue } }

    var body: some View {
        Form {
            Section {
                Stepper(value: $model.settings.historyLimit, in: AppSettings.historyLimitRange, step: 50) {
                    LabeledContent("保存する件数", value: "\(model.settings.historyLimit) 件")
                }
                Toggle("画像（スクリーンショット）も保存する", isOn: $model.settings.saveImages)
                    .disabled(!model.store.imagesAvailable)
                LabeledContent("現在の履歴") {
                    HStack {
                        Text("\(model.visibleHistory.count) 件（ピン \(model.visibleHistory.filter(\.pinned).count)）").foregroundStyle(.secondary)
                        Button("ピン以外を消去…") { confirmClear = true }
                    }
                }
            } header: { Text("履歴") } footer: {
                Text("パネルで項目やスニペットを選ぶと、クリップボードへコピーします（自動では貼り付けません）。貼り付け先で ⌘V を押してください。")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Section {
                ForEach(model.settings.excludedBundleIDs, id: \.self) { id in
                    HStack {
                        Image(systemName: "lock.fill").foregroundStyle(.secondary)
                        Text(id).font(.system(size: 12, design: .monospaced))
                        Spacer()
                        Button { model.settings.excludedBundleIDs.removeAll { $0 == id } } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                        }.buttonStyle(.plain)
                    }
                }
                HStack {
                    TextField("Bundle ID を追加", text: $_newExcluded.value, prompt: Text("com.example.app"))
                    Button("追加") {
                        let v = newExcluded.trimmingCharacters(in: .whitespaces)
                        guard !v.isEmpty, !model.settings.excludedBundleIDs.contains(v) else { return }
                        model.settings.excludedBundleIDs.append(v)
                        newExcluded = ""
                    }
                }
            } header: {
                Text("保存しないアプリ")
            } footer: {
                Text("機密の印（Concealed / Transient / AutoGenerated 型や 1Password の型）が付いたコピーは、この一覧に関係なく保存しません。印の無いコピーは、出所の印・コピー時の前面アプリ・直前の前面アプリがこの一覧（と 1Password）に当たるときに除外します。どれも分からないコピーは判定できません。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .confirmationDialog("ピン留め以外の履歴を消去しますか？", isPresented: $_confirmClear.value) {
            Button("消去", role: .destructive) { model.clearUnpinned() }
        }
    }
}

// MARK: 権限

struct PermissionsPane: View {
    @ObservedObject var model: AppModel
    @ObservedObject private var inputHealth = InputHealthMonitor.shared
    @StateObject private var _trusted = Box<Bool>(Permissions.accessibilityTrusted)
    private var trusted: Bool { get { _trusted.value } nonmutating set { _trusted.value = newValue } }
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: trusted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(trusted ? .green : .orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("アクセシビリティ")
                        Text(trusted ? "許可されています（音声入力・キーの送出・カーソル速度・⌘ 空打ちに使います）" : "音声入力・キーの送出・カーソル速度・⌘ 空打ちに必要です。使わない場合は許可しなくてかまいません")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if !trusted {
                        Button("許可する…") {
                            Permissions.requestAccessibility()
                            Permissions.openAccessibilitySettings()
                        }
                    }
                }
                HStack(spacing: 12) {
                    Image(systemName: "camera.viewfinder").font(.system(size: 20)).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("画面収録")
                        Text("範囲スクショは macOS 標準の screencapture を使います。初回に許可を求められたら許可してください。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: { Text("必要な権限") } footer: {
                Text("履歴・スニペットはクリップボードへコピーするだけなので、権限は要りません。Work Keying がほかのアプリへキー（⌘V など）を送って貼り付けることはありません。")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Section {
                HStack(alignment: .top, spacing: 12) {
                    let status = inputHealth.status
                    Image(systemName: status == .ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(status == .ok ? .green : (status.isBlocking ? .orange : .secondary))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(inputHealth.menuTitle?.replacingOccurrences(of: "⚠︎ ", with: "") ?? "キー入力を止めているアプリはありません")
                        Text(inputHealth.detail).font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } header: { Text("キー入力の状態") } footer: {
                Text("パスワード欄の「安全な入力」や、仮想マシン・リモートデスクトップのキーボードの取り込みで、Work Keying のショートカットが効かなくなることがあります。2 秒ごとに確かめ、原因のアプリと直し方をここ・メニューバーに出します。止まったキーの監視は自動で動かし直します\(inputHealth.tapRecoveries > 0 ? "（これまでに \(inputHealth.tapRecoveries) 回）" : "")\(inputHealth.tapRecoveryFailures > 0 ? "。動かし直せなかったことが \(inputHealth.tapRecoveryFailures) 回あり、2 秒ごとにもう一度試しています（続くときはアクセシビリティの許可を確かめてください）" : "")。画面のロック中は確かめません。")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .onReceive(timer) { _ in trusted = Permissions.accessibilityTrusted }
    }
}

/// CommandLineTools だけの環境では SwiftUI の @State マクロが使えないため、@StateObject で状態を持つ入れ物。
final class Box<T>: ObservableObject {
    @Published var value: T
    init(_ value: T) { self.value = value }
}
