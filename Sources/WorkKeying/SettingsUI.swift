import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers
import WorkKeyingCore

@MainActor
final class SettingsWindowController {
    private var window: NSWindow?
    private let model: AppModel

    init(model: AppModel) { self.model = model }

    func show(section: SettingsSection = .shortcuts, editIndex: Int? = nil) {
        if window == nil {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 820, height: 680),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered, defer: false
            )
            w.title = "Work Keying 設定"
            w.titlebarAppearsTransparent = true
            w.toolbarStyle = .unified
            w.isReleasedWhenClosed = false
            w.minSize = NSSize(width: 680, height: 460)
            w.center()
            window = w
        }
        window?.contentView = NSHostingView(rootView: SettingsView(model: model, initial: section, editIndex: editIndex))
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    var windowNumber: Int? { window?.windowNumber }
}

enum SettingsSection: String, CaseIterable, Identifiable {
    case general, shortcuts, snippets, clipboard, permissions
    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "一般"
        case .shortcuts: return "キーボードショートカット"
        case .snippets: return "スニペット"
        case .clipboard: return "クリップボード履歴"
        case .permissions: return "プライバシーと権限"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape.fill"
        case .shortcuts: return "keyboard.fill"
        case .snippets: return "text.bubble.fill"
        case .clipboard: return "doc.on.clipboard.fill"
        case .permissions: return "hand.raised.fill"
        }
    }

    var tint: Color {
        switch self {
        case .general: return .gray
        case .shortcuts: return .blue
        case .snippets: return .purple
        case .clipboard: return .orange
        case .permissions: return .indigo
        }
    }
}

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @StateObject private var sel: Box<SettingsSection?>
    private var selection: SettingsSection? { sel.value }
    private let editIndex: Int?

    init(model: AppModel, initial: SettingsSection, editIndex: Int? = nil) {
        self.model = model
        self.editIndex = editIndex
        _sel = StateObject(wrappedValue: Box(initial))
    }

    var body: some View {
        NavigationSplitView {
            List(SettingsSection.allCases, selection: $sel.value) { s in
                Label {
                    Text(s.title)
                } icon: {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(s.tint.gradient)
                        .frame(width: 22, height: 22)
                        .overlay(Image(systemName: s.symbol).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white))
                }
                .tag(s)
                .padding(.vertical, 2)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 220)
        } detail: {
            Group {
                switch selection ?? .shortcuts {
                case .general: GeneralPane(model: model)
                case .shortcuts: ShortcutsPane(model: model, editIndex: editIndex)
                case .snippets: SnippetsPane(model: model)
                case .clipboard: ClipboardPane(model: model)
                case .permissions: PermissionsPane(model: model)
                }
            }
            .navigationTitle((selection ?? .shortcuts).title)
        }
    }
}

// MARK: 一般

struct GeneralPane: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            Section {
                Toggle(isOn: $model.settings.commandKanaSwitch) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("左右の ⌘ 空打ちで「英数 / かな」を切り替え")
                        Text("左 ⌘ だけを押して離すと英数、右 ⌘ だけでかな。US 配列キーボード向け。アクセシビリティ権限が必要です。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: { Text("入力") }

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
                Text("v0.1 の「音声入力 ON/OFF」の割り当てで使う送り方です。システム設定 › キーボード › 音声入力 の「ショートカット」を同じものに設定してください。Aqua Voice などは キーボードショートカット の「音声入力を呼び出す」で設定できます。")
                    .font(.caption).foregroundStyle(.secondary)
            } header: { Text("音声入力（v0.1 の割り当て）") }
            }

            Section {
                LabeledContent("パネルを開く") {
                    Text(model.settings.bindings.first { $0.action == .showPanel }?.combo.displayString ?? "未設定")
                        .foregroundStyle(.secondary)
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
                    Text(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")
                        .foregroundStyle(.secondary)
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
                    if !model.unreadableFiles.isEmpty {
                        Label("読み込めなかったファイル（新しい版で保存された設定・移行前に複製できなかったファイルを含む）があります（\(model.unreadableFiles.joined(separator: "、"))）。上書きせずに残しており、この起動中の変更は保存されません。画像は消さず、新しい画像のコピーも取り込みません。", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Button("読めないファイルを別名で退避して、保存を再開…") { model.preserveUnreadableAndResume() }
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

struct SnippetsPane: View {
    @ObservedObject var model: AppModel
    @StateObject private var _selected = Box<UUID?>(nil)
    private var selected: UUID? { get { _selected.value } nonmutating set { _selected.value = newValue } }

    var body: some View {
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                List(selection: $_selected.value) {
                    ForEach(model.snippets) { s in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(s.title.isEmpty ? "無題" : s.title)
                            Text(s.keyword.isEmpty ? " " : s.keyword).font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(s.id)
                    }
                    .onMove { model.snippets.move(fromOffsets: $0, toOffset: $1) }
                }
                Divider()
                HStack(spacing: 0) {
                    Button { addSnippet() } label: { Image(systemName: "plus").frame(width: 24, height: 22) }
                    Divider().frame(height: 16)
                    Button {
                        guard let id = selected else { return }
                        model.snippets.removeAll { $0.id == id }
                        selected = model.snippets.first?.id
                    } label: { Image(systemName: "minus").frame(width: 24, height: 22) }
                        .disabled(selected == nil)
                    Spacer()
                }
                .buttonStyle(.borderless)
                .padding(4)
            }
            .frame(width: 210)
            Divider()
            if let idx = model.snippets.firstIndex(where: { $0.id == selected }) {
                SnippetEditor(snippet: $model.snippets[idx])
            } else {
                Text("スニペットを選択してください").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { if selected == nil { selected = model.snippets.first?.id } }
    }

    private func addSnippet() {
        let s = Snippet(title: "新しいスニペット", body: "{{clipboard}}", keyword: "")
        model.snippets.append(s)
        selected = s.id
    }
}

struct SnippetEditor: View {
    @Binding var snippet: Snippet

    var body: some View {
        Form {
            Section {
                TextField("タイトル", text: $snippet.title)
                TextField("キーワード", text: $snippet.keyword, prompt: Text("検索用（例: yaku）"))
            }
            Section {
                TextEditor(text: $snippet.body)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(minHeight: 180)
                    .scrollContentBackground(.hidden)
            } header: {
                Text("本文")
            } footer: {
                Text("{{clipboard}} = 今のクリップボード、{{date}} = 今日の日付、{{time}} = 現在時刻")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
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
                        Text(trusted ? "許可されています（音声入力トグル・⌘ 空打ちに使います）" : "音声入力トグルと ⌘ 空打ちに必要です。使わない場合は許可しなくてかまいません")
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
