import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WorkKeyingCore

// MARK: - 設定 › ToDo（v0.6.0）

struct TodoPane: View {
    @ObservedObject var model: AppModel
    @ObservedObject var todo: TodoModel
    @ObservedObject var router: SettingsRouter

    var body: some View {
        Form {
            Section {
                Toggle("メニューバーに ToDo ボタンを表示", isOn: $model.settings.todo.showsMenuBarButton)
                Toggle("未完了の件数をボタンの横に表示", isOn: $model.settings.todo.showsBadge)
                    .disabled(!model.settings.todo.showsMenuBarButton)
                LabeledContent("開閉のショートカット") {
                    HStack(spacing: 8) {
                        let combos = model.settings.bindings.filter { $0.enabled && $0.action == .toggleTodo }.map(\.combo)
                        if combos.isEmpty {
                            Text("未設定").foregroundStyle(.secondary)
                        } else {
                            ForEach(Array(combos.prefix(3).enumerated()), id: \.offset) { _, c in KeyCaps(combo: c) }
                        }
                        Button(combos.isEmpty ? "割り当てる…" : "追加…") { assignShortcut() }
                    }
                }
            } header: { Text("開き方") } footer: {
                Text("メニューバーの ToDo ボタンのクリック・ショートカット・メニューの「ToDo を開く」で開閉します。パネルの外をクリックするか Esc で閉じます。件数は未完了が 0 件のときは出しません。")
                    .footnote()
            }

            Section {
                Picker("保存先", selection: syncBinding) {
                    Text("この Mac（ローカル）").tag(false)
                    Text("Markdown ファイルと同期").tag(true)
                }
                .pickerStyle(.segmented)
                if model.settings.todo.markdownSyncEnabled {
                    markdownRows
                } else {
                    localRows
                }
            } header: { Text("保存先") } footer: {
                Text(model.settings.todo.markdownSyncEnabled ? Self.markdownFooter : Self.localFooter).footnote()
            }
        }
        .formStyle(.grouped)
    }

    static let localFooter = "設定は要りません。Application Support/WorkKeying/todos.json に、自分だけが読める権限（0600）で保存します（書き込みは一時ファイルからの置き換えで、途中で止まっても壊れません）。"
    static let markdownFooter = "指定した .md の標準のチェックリスト（- [ ] … / - [x] …）と双方向に同期します。見出し・メモ・ほかの節はそのまま残し、チェックボックスの行だけを書き換えます（新しいタスクは最後の未完了のタスクの下に足します。コードブロックの中の行は触りません）。Obsidian・AI などが書き換えても、パネルを開くたび・ファイルが変わるたびに読み直します。シンボリックリンク・1 MiB を超えるファイル・UTF-8 でないファイルは読み書きしません。"

    private var syncBinding: Binding<Bool> {
        Binding(get: { model.settings.todo.markdownSyncEnabled }, set: { on in
            if on, model.settings.todo.markdownPath.isEmpty {
                // まだファイルを選んでいなければ、先に選ぶ（やめたら OFF のまま）
                guard let path = Self.chooseMarkdownFile() else { return }
                model.settings.todo.markdownPath = path
            }
            model.settings.todo.markdownSyncEnabled = on
        })
    }

    @ViewBuilder private var markdownRows: some View {
        let path = model.settings.todo.markdownPath
        LabeledContent("ファイル") {
            HStack(spacing: 8) {
                Text(path.isEmpty ? "未選択" : (path as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(path.isEmpty ? .secondary : .primary)
                    .help(path)
                Button("選択…") { if let p = Self.chooseMarkdownFile() { model.settings.todo.markdownPath = p } }
                Button("新規作成…") { if let p = Self.createMarkdownFile() { model.settings.todo.markdownPath = p } }
            }
        }
        LabeledContent("状態") {
            HStack(spacing: 8) {
                if let problem = todo.problem {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(problem).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if todo.loading {
                    ProgressView().controlSize(.small)
                    Text("読み込み中…").foregroundStyle(.secondary)
                } else {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("同期中（未完了 \(todo.openCount) 件・完了 \(todo.completedItems.count) 件）").foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button("読み直す") { todo.repinAndReload() }
                Button("Finder で表示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                    .disabled(path.isEmpty)
            }
        }
    }

    @ViewBuilder private var localRows: some View {
        LabeledContent("ローカルの ToDo") {
            Text("\(todo.localCount) 件（未完了 \(todo.localOpenCount) 件）").foregroundStyle(.secondary)
        }
        if todo.localUnreadable {
            LabeledContent("読み込めないファイル") {
                HStack {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text("todos.json を読み込めないため、上書きせずに残しています").font(.caption).foregroundStyle(.secondary)
                    Button("別名で退避して再開") { todo.preserveUnreadableLocal() }
                }
            }
        }
    }

    /// 空いていれば ⌃⌥T（無ければ F13〜F20 の空き）を仮のトリガーにして、ToDo を開閉するルールの編集画面を開く。
    private func assignShortcut() {
        let preferred = KeyCombo(keyCode: 0x11, modifiers: KeyCombo.control | KeyCombo.option)
        let used = Set(model.settings.bindings.map(\.combo))
        let combo = used.contains(preferred) ? ShortcutsPane.spareCombo(model.settings.bindings) : preferred
        router.pendingEdit = ShortcutBinding(combo: combo, action: .toggleTodo)
        withAnimation { router.section = .shortcuts }
    }

    private static var markdownTypes: [UTType] {
        [UTType(filenameExtension: "md"), UTType(filenameExtension: "markdown")].compactMap { $0 }
    }

    /// 既存の .md を選ぶ。リンクはたどらずに確かめる（リンク・大きすぎる・UTF-8 でないファイルは選べない）。
    static func chooseMarkdownFile() -> String? {
        let p = NSOpenPanel()
        p.allowedContentTypes = markdownTypes
        p.allowsMultipleSelection = false
        p.canChooseDirectories = false
        p.resolvesAliases = false
        p.message = "ToDo と同期する Markdown ファイル（.md）を選んでください。チェックボックスの行（- [ ] …）だけを読み書きします"
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let url = p.url else { return nil }
        return validated(url.path)
    }

    /// 新しい .md を作る（既にあるファイルは上書きせず、そのまま使う）。
    static func createMarkdownFile() -> String? {
        let p = NSSavePanel()
        p.allowedContentTypes = markdownTypes
        p.nameFieldStringValue = "today-todo.md"
        p.message = "ToDo を書く Markdown ファイルを作ります（既にあるファイルを選んだときは、上書きせずにそのまま使います）"
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let url = p.url else { return nil }
        if case .failure(let e) = TodoMarkdownFile.createIfMissing(path: url.path) {
            Toast.show("ファイルを作れませんでした: \(e.message)", symbol: "exclamationmark.triangle.fill")
            return nil
        }
        return validated(url.path)
    }

    /// 正規化した場所（途中のシンボリックリンクを解決した実際の場所）を返す。同期はこの場所のフォルダに固定する
    /// （v0.6.0 第1回レビュー 高2）。
    private static func validated(_ path: String) -> String? {
        switch MarkdownSyncTarget.canonicalPath(path).flatMap({ p in TodoMarkdownFile.read(path: p).map { _ in p } }) {
        case .success(let p): return p
        case .failure(let e):
            Toast.show("このファイルは使えません: \(e.message)", symbol: "exclamationmark.triangle.fill")
            return nil
        }
    }
}
