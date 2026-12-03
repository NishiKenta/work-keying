# Work Keying

メニューバーに常駐する macOS 用の効率化アプリ。クリップボード履歴・スニペット・自由に組めるグローバルショートカット（外付けテンキー・音声入力アプリ対応）をひとつにまとめています。v0.4 で、アプリのループ切替（画面上側中央のアイコン HUD）・押している間のカーソル加速 / 減速・他アプリとのショートカット被り対策（ダブルタップ / 長押し・アプリ別の有効範囲・一時素通し）・音声入力の汎用化（Typeless / Aqua Voice / Superwhisper / macOS 標準 / 任意のアプリ）を追加しました。v0.5 で、Clipy 風のスニペットフォルダ（パネルのタブ・フォルダ直結ショートカット・JSON / Clipy XML の入出力）、仮想キー（F13〜F20）と相手アプリへの学習送信、最大 3 キーの連続送出を追加し、MacBook 実機のカーソル加速・パネル外クリックで閉じる動作を修正しました。v0.6.0 で、どのアプリからでもショートカット 1 発・メニューバーの 1 クリックで開閉できるコンパクトな **ToDo パネル**（ローカル保存、または Obsidian などの `.md` チェックリストとの双方向同期）を追加しました。v0.6.1 で、直前のアプリと行き来する **前のアプリに戻る** 操作を追加し、Chrome リモート デスクトップなどを開いていると反応しなくなる問題に対策しました。v0.6.2 で、クリップボード・スニペットのパネルを **マウスの位置** でも開けるようにしました（既定は従来どおり画面の中央）。Swift + SwiftUI + AppKit 製で、Electron / WebView は使っていません。macOS 26 以降では Apple 純正の Liquid Glass で表示します（macOS 15 以前はすりガラスの互換表示）。

![パネル](docs/screenshots/panel.png)

> **English summary** — Work Keying is a menu-bar utility for macOS 14+ that combines a Spotlight-style clipboard history, text snippets, and fully customizable global shortcuts. v0.3 adds a Liquid Glass UI on macOS 26+ (with a material fallback on older systems), an Arc-style command bar with type filters (All / Text / Images / Pinned / Snippets), `⌘1–9` instant copy and `⇧↩` plain-text copy, snippets with tags and variables (`{{date}}`, `{{time}}`, `{{datetime}}`, `{{clipboard}}`), a visual numeric-keypad keymap, JSON export/import of rules and snippets (validated; `⌘V` rules are dropped and custom URL schemes are never auto-approved), a focus-safe glass HUD, and a 3-step onboarding. v0.4 adds an app-cycling action (press one shortcut to bring 2–8 apps to the front in turn, with a Liquid Glass icon HUD at the top center of the screen that springs the highlight to the current app and marks the next one), a hold-to-change cursor speed modifier (e.g. hold Right Option for 1.5× or Right Shift for 0.4×, range 0.3–3.0 since v0.5.1; it never touches the system tracking speed — only mouse-move deltas are scaled while the key is held, clamped to the displays), conflict avoidance with other apps (double-tap / long-press triggers that pass a single press through to the frontmost app, per-app enable/exclude lists that unregister the hotkey while an excluded app is frontmost, gentle hints for keys commonly used by macOS or apps such as Claude Desktop or Raycast, clear messages when macOS refuses a hotkey, and a 5-minute pass-through from the menu bar), and a generic voice-input action for Typeless, Aqua Voice, Superwhisper, macOS Dictation or any app. Shortcuts can be triggered by any key combination including external numeric keypad keys (shown as `⇧Num1`, distinct from `⇧1`) and can open the clipboard panel, invoke a voice-input app such as Aqua Voice (send Fn / any key, tap or hold-to-talk, or bring the app to front), launch or focus an app, open a URL (dangerous schemes such as `file:` and `javascript:` are blocked), or send a key combination (`⌘V` is reserved and never sent by key-sending rules). v0.6.0 adds a compact Liquid Glass ToDo panel that toggles from any app with one shortcut (new “Toggle ToDo” action) or one click on its menu-bar button (with an optional open-task count badge): type and press Return to add, ↑↓ + Space to complete, a collapsible “Completed” section with one-click cleanup, reordering (⌘↑↓ or drag), inline editing and deletion. ToDos are stored locally (`todos.json`, 0600, atomic writes) or optionally synced two-way with the standard checklist lines (`- [ ]` / `- [x]`) of any Markdown file (e.g. an Obsidian daily note) — non-destructively: only checkbox lines change, headings, notes, code blocks, line endings and BOM are preserved byte-for-byte; the file is re-read on every open and watched for external changes; symlinks, files over 1 MiB and invalid UTF-8 are refused. v0.5.1 adds dedicated Copy / Paste / Cut actions (Paste uses the same marked, dedicated path as the panel's instant paste) and an Open Mission Control action, and fixes the cursor-speed feature that ran away at 2.0× and froze at 0.6× on real hardware. v0.6.1 adds a “Previous app” action (switch to the app you used just before, press again to come back — like a single ⌘Tab) and fixes Work Keying going unresponsive while Chrome Remote Desktop and similar apps are open: event taps that macOS silently disabled are re-enabled every 2 seconds, Secure Event Input left on by a background app (a known Chrome behavior after a PIN/password field) and global-hotkey suppression (often caused by VM / remote-desktop / streaming apps capturing the keyboard; macOS does not say which app, so the app that was frontmost when it started is shown only as a possible cause) are detected and explained in the menu bar, and the accessibility query inside the event tap gets a 0.25 s messaging timeout (instead of the 6 s default). v0.6.2 lets the clipboard/snippet panel open at the mouse pointer instead of the screen center (Settings › General or Settings › Snippets, one click; the default stays at the center). The panel is kept fully inside the visible area of the display under the pointer, including displays placed to the left of or above the main one. Apple Silicon (arm64) only. Builds are ad-hoc signed, not notarized — see “初回起動” below for how to open it the first time (right-click → Open, or `xattr -cr`). MIT License.

## v0.6.2 の新機能

| 機能 | 内容 |
|---|---|
| **パネルをマウスの位置で開く** | クリップボード・スニペットのパネルを開く位置を「画面の中央」（既定。これまでと同じ、マウスのある画面の中央やや上）と「マウスの位置」から選べる。設定 › 一般 の「パネル」、または 設定 › スニペット のフォルダのバーの右端の切り替えで 1 クリック（どちらも同じ設定）。「マウスの位置」では、パネルの左上をマウスの位置に合わせ、画面の右端・下端の近くでは内側へ寄せて、パネル全体をマウスのある画面のメニューバー・Dock を除いた範囲に収める。複数の画面（メインの画面の左・上に置いた画面を含む）では、マウスのある画面に出す。パネルが画面より大きいときは、検索欄のある上端と左端をそろえる。フォルダを直接開くショートカットも同じ位置で開く |

設定ファイルの形式は 7 のまま（項目を 1 つ足しただけ）です。v0.6.1 以前の設定はそのまま読め、開く位置は「画面の中央」になります。v0.6.1 に戻しても設定はそのまま使え、開く位置の選択だけが消えて「画面の中央」に戻ります。開く位置はこのマシンでの好みの設定なので、設定の書き出し（ルールとスニペット）には入れません（書き出しの形式も変わりません）。

## v0.6.1 の新機能・修正

| 機能 | 内容 |
|---|---|
| **前のアプリに戻る** | ルールの操作に追加（「＋ ルールを追加」› アプリ・ウィンドウ、または「…」› サンプル「前のアプリに戻る（F15）」）。直前に使っていたアプリを前面にし、もう一度押すと元のアプリへ戻る（⌘Tab を1回押して離すのと同じ行き来）。前面になったアプリを通知で追い、Work Keying 自身・メニューバーのアプリ・終了したアプリは飛ばす。設定画面やパネルから押したときは、最後に使っていたアプリへ戻る |
| **Chrome リモート デスクトップなどで反応しなくなる問題の対策** | ① macOS が止めたキーの監視（イベントタップ）を 2 秒ごとに確かめて自動で動かし直す（止めた通知が来ないまま止まり続けることがある）② 前面にいないアプリが「安全な入力」を有効にしたまま（Chrome は PIN・パスワード欄の後に解除しないことがある）のときと、macOS のグローバルショートカットが無効になっているとき（macOS の非公開の値で判定する。仮想マシン・リモートデスクトップ・ゲーム配信のアプリがキーボードを取り込むと起きることが多い）を検知し、メニューバーのアイコン（⚠︎）・メニューのいちばん上・設定 › 権限 に直し方を出す。安全な入力では macOS が示す持ち主のアプリを示す。ショートカットの無効化では、どのアプリが無効にしたかは macOS から分からないため、無効化が始まったときの前面のアプリを「可能性のあるアプリ」として示すだけ（原因とは限らない）。画面のロック中・ほかの利用者に切り替えている間は確かめない（同じ出来事につき通知は 1 回。無効化が続いている間に前面のアプリが変わっても知らせ直さない）③ ダブルタップ・長押しのキーの宛先をアクセシビリティで問い合わせるとき（キーの情報に宛先が無いときだけ）の待ち時間の上限を、既定の 6 秒から 0.25 秒にした（上限を設定できないときは問い合わせない。上限は問い合わせ 1 回の目安で、キー入力の遅れを完全に無くすものではない） |

設定ファイルの形式は 7 になります。v0.6.1 を最初に起動したとき、移行前の設定を `settings.json.backup-v6-*` に複製してから保存します。v0.6.0 は形式 7 の設定を「新しい版の設定」として上書きしません（「前のアプリに戻る」のルールがあると読めず、既定値で動きます）。v0.6.0 に戻すときは、この複製を `settings.json` に戻してください。「前のアプリに戻る」を使うルールを書き出したファイルは形式 6 になり、v0.6.0 までの版では読み込めません。

ショートカットが反応しないときの見方は、下の「権限」›「ショートカットが反応しないとき」を参照してください。

## v0.6.0 の新機能: ToDo トグルパネル

![ToDo パネル](docs/screenshots/todo-panel.png)

| 機能 | 内容 |
|---|---|
| **トグルで開閉** | ルールの操作「ToDo を開閉」（`toggleTodo`。「＋ ルールを追加」› ToDo、または 設定 › ToDo の「割り当てる…」で `⌃⌥T` を仮に入れて編集画面を開く）で、どのアプリからでも 1 発で開閉。メニューバーの ToDo ボタン（メインのアイコンの左隣）は 1 クリックで開閉、右クリックで小さなメニュー（完了済みを整理・設定・ボタンを隠す）。メインのメニューにも「ToDo を開く」 |
| **未完了の件数バッジ** | ToDo ボタンの横に未完了の件数を控えめに表示（既定 ON・0 件のときは数字を出さない・100 件以上は 99+）。設定 › ToDo で ボタン / 件数 をそれぞれ OFF にできる |
| **Liquid Glass のパネル** | macOS 26 以降は Liquid Glass（`NSGlassEffectView`・`.glassEffect`）、それより前はすりガラス。メニューバーのボタンの下に開き、パネルの外のクリック・`Esc`・ほかのアプリへの切り替えで閉じる（クリップボードのパネルと同じ表示の世代の管理） |
| **軽快な操作** | 上の 1 行の欄に書いて `↩` で追加。`↑↓` で選んで `Space` / `↩`（またはクリック）で完了を切り替え。完了済みは下の「完了済み N 件」に折りたたみ（`⌘D` で開閉）、「完了済みを整理」（`⌘⇧⌫`）でまとめて削除。並べ替えは `⌘↑` / `⌘↓`・ドラッグ・右クリック、編集は `⌘E`・ダブルクリック、削除は `⌘⌫`・ホバーのゴミ箱。日本語入力の変換中のキーは入力に任せる |
| **ローカル保存（既定）** | 設定不要。`Application Support/WorkKeying/todos.json` に 0600・一時ファイルからの置き換え（原子保存）で保存。読めないファイルは上書きせず、設定 › ToDo で別名に退避して再開できる |
| **Markdown（.md）との双方向同期** | 設定 › ToDo › 保存先 で「Markdown ファイルと同期」を選び、`.md` を選択（または新規作成）。標準のチェックリスト（`- [ ] …` / `- [x] …`。`*` `+` `1.` も可）を読み書きする。**チェックボックスの行だけを書き換え**、見出し・メモ・ほかの節・空行・行末の空白・改行（LF / CRLF）・BOM は 1 バイトも変えない。コードブロック・先頭の YAML の前付けの中の行は触らない。新しいタスクは最後の未完了のタスク（とその子の行）の下に、同じ字下げ・印で足す |
| **外部の更新に追従** | パネルを開くたびに最新のファイルを読み直し、ファイルの変化（Obsidian・AI などの書き換え・置き換え保存）も監視して即反映。書くときは毎回最新を読んでから操作を当て、置き換える直前に外部で変わっていたら読み直してやり直す（外部の変更を消さない） |
| **安全な読み書き** | シンボリックリンク（末端）・1 MiB を超えるファイル・UTF-8 でない / NUL を含むファイル・自分が所有しないファイル・通常のファイルでないものは読み書きしない。書き込みは同じフォルダの一時ファイルから置き換え（元の権限を保つ） |

![Markdown と同期した ToDo パネル](docs/screenshots/todo-panel-markdown.png)

設定ファイルの形式は 6 になります（v0.5.1 は「新しい版の設定」として上書きしません。v0.5.1 に戻すときは起動時に作る `settings.json.backup-v5-*` を使ってください）。「ToDo を開閉」を使うルールを書き出したファイルは形式 5 になり、v0.5.1 までの版では読み込めません。ToDo の中身と同期する `.md` の場所は書き出しません。

## v0.5.1 の新機能・修正

| 機能 | 内容 |
|---|---|
| **カーソル加速 / 減速の根本修正** | v0.5.0 の実機で、×2.0 が制御できないほど速く暴走し、×0.6 ではカーソルが動かなくなっていた問題を修正。原因は、イベントの位置・移動量から手の動きを推定していたため、自分のワープで跳ばした距離を次のイベントで拾い直すフィードバック（移動量が 1 イベントごとに倍率倍になる）と、ワープが小数を切り捨てて減速の小さな前進を毎回消していたこと。v0.5.1 は手の動きを「今の本物のカーソル位置 − 前回置いた後に読み直した位置」で測り、倍率を掛けた位置は小数のまま積み上げてから整数の位置に置く（1pt × 100 回で ×0.6 はちょうど 60pt、×2.0 はちょうど 200pt）。 |
| **倍率の範囲と既定値** | 範囲を 0.3〜3.0 に（以前は 0.2〜4.0。範囲外の保存値は読み込みで収める）。加速の既定を ×1.5 に（以前は ×2.0） |
| **コピー・ペースト・カット** | ルールの操作に「コピー（⌘C）」「ペースト（⌘V）」「カット（⌘X）」を追加（「＋ ルールを追加」の「編集」から 1 クリック）。`⌘V` は引き続き「ショートカットを送る」からは送れず、専用の「ペースト」操作だけがパネルの即ペーストと同じ専用の経路（合成の印付き）で送る。一時停止・素通しの間は送らない。⌘C・⌘X をトリガーにしたほかのルールは、送ったキーで発火しないよう無効になる |
| **ミッションコントロールを開く** | ルールの操作に追加。macOS の `⌃↑` を変更・無効にしていても動くよう、`/System/Applications/Mission Control.app` を直接起動する |

新しい操作（コピー・ペースト・カット・ミッションコントロール）を使うルールを書き出したファイルは形式 4 になり、v0.5.0 までの版では読み込めません。

## v0.5 の新機能・修正

| 機能 | 内容 |
|---|---|
| **選んだら即ペースト**（Instant Paste） | パネルで履歴・スニペットを `↩`・`⌘1〜9`・ダブルクリック（ホバーの貼り付けボタン）で選ぶと、コピーしてパネルを閉じ、元のアプリへ `⌘V` まで 1 アクションで貼り付ける（既定 ON。設定 › 一般 › パネル で OFF にできる）。`⌥↩`・`⌥` ダブルクリック・`⌥⌘1〜9`・右クリックの「コピーのみ」は貼り付けずにコピーだけ。フォルダ直開きショートカット → `⌘1〜9` で最短 2 アクション。パネルを開く直前の前面のアプリ（PID・Bundle ID）を記録し、閉じた後にキー入力がそのアプリへ戻り、書き込んだクリップボードが変わっていないことを確かめてから送る。別のアプリへ切り替えた・アプリが終了した・Work Keying が前面のまま・アクセシビリティ未許可・一時停止 / 素通し中のときは送らずにコピーだけにして知らせる。`⌘V` はキー送出のルールでは引き続き送れず、パネルの専用経路だけが送る（合成の印付きで、自分のタップでは取り込まない）。貼り付けたスニペットは履歴に積まない |
| **スニペットフォルダ**（Clipy 風） | 設定 › スニペット でフォルダを作成・名前変更・並び替え・削除（中身は未分類へ移すか一緒に削除）。初期は「定型文」「プロンプト」の 2 つ。パネル上部のタブが **すべて / 履歴 / ピン留め / 各フォルダ（/ 未分類）** になり、`⇥`・`⇧⇥`・`←→`（検索欄が空のとき）・`⌃1〜9` でキーボードだけで切り替え（`⌘1〜9` は即貼り付け） |
| **履歴 → スニペットへ昇格** | 履歴の項目で `⌘S`（またはホバーのボタン・右クリック › スニペットに保存）を押し、保存先のフォルダを `↑↓`・`1〜9`・`↩` で選ぶ。その場で新しいフォルダも作れる。同じフォルダに同じ本文があれば重複させない |
| **フォルダを直接開くショートカット** | ルールの操作「スニペットフォルダを開く」で、指定したフォルダのタブでパネルを開く |
| **JSON / Clipy の入出力** | 設定 › スニペット › フォルダ ▾ から、フォルダとスニペットを JSON に書き出し（0600）・読み込み。Clipy の `snippets.xml` も読み込める（DOCTYPE / ENTITY を含む XML は読まない＝XXE・エンティティ膨張を防止）。読み込みは追加のみで、同じ名前のフォルダへ入れ、同じ内容は足さない |
| **仮想キー（F13〜F20）と学習送信** | 送るキーを「選ぶ」から、キーボードに無い F13〜F20 と修飾キーの組み合わせ（例: `⌃⌥F19`）で直接選べる。「3 秒後に送信」を押してから Typeless / Aqua Voice の登録欄をクリックすると、その仮想キーを 1 回送って覚えさせられる（待っている間と送った直後は Work Keying のショートカットを止めるので、設定中に音声入力が始まらない） |
| **最大 3 キーの送出** | 「ショートカットを送る」と音声入力のトグルで「＋ キーを追加（最大 3 つ）」。1 つ目 → 2 つ目 → 3 つ目を 120 ms ずつ空けて送る（並べ替え・削除可）。各キーは `⌘⇧4`・`⌃⌥F19` のような同時押し。1 つだけなら v0.4 と同じ形で保存 |
| **カーソル加速の修正** | MacBook 実機で効かなかった原因（ワープ後の入力抑制・位置の一致判定・左右ビットの無い修飾キー）を修正。設定 › カーソル速度 に「テスト（今の認識状態）」を追加（押しているキー・認識状態・倍率を掛けた移動の回数をその場で表示。JIS 配列には右⌥ が無いことも案内） |
| **パネル外クリックで閉じる** | デスクトップ・ほかのアプリ・Work Keying の設定画面のクリック（左・右・その他のボタン）、⌘Tab などでほかのアプリへ移ったときに閉じる。パネル内・右クリックメニュー・プルダウンでは閉じない |

![フォルダのタブ](docs/screenshots/panel-folder-tab.png)

![⌘S でスニペットに保存](docs/screenshots/panel-save-to-folder.png)

![3 つのキーを順に送る](docs/screenshots/settings-shortcut-keys.png)

![相手のアプリに仮想キーを覚えさせる](docs/screenshots/settings-shortcut-teach.png)

## v0.4 の新機能

| 機能 | 内容 |
|---|---|
| **アプリをループ切替**＋**上部中央のアイコン HUD** | 1つのルールに 2〜8 個のアプリ（`.app` を選ぶ・起動中のアプリから選ぶ・並び替え・削除）を登録し、押すたびに順番に前面へ。前面のアプリが一覧にあれば次へ、無ければ 1 番目へ。未起動のアプリは「自動で起動して巡回」か「起動中のアプリだけ巡回」を選べる。発動すると画面上側中央（メニューバー・ノッチの下）に Liquid Glass の横長カプセルが出て、登録した全アプリのアイコンを順番に並べ、今のアプリを拡大＋ハイライト＋名前、次のアプリに矢印の印を付ける。続けて押している間は閉じずにハイライトだけがスプリングで移動し、約 1 秒で消える（フォーカスは奪わない） |
| **押している間のカーソル速度** | 設定 › カーソル速度 で、トリガーキー（右⌥・右⇧ など左右を区別した修飾キー、テンキーなど任意のキー）と倍率（加速 ×1.5 / ×2.0 / ×2.5 / ×3.0、精密 ×0.4 / ×0.6）を ON/OFF できる（最大 4 件）。**macOS のトラッキング速度は一切書き換えない**: キーを押している間だけ、マウス移動（ドラッグを含む）の移動量に倍率を掛けた位置へカーソルを置き、画面の端・ディスプレイの境目で止める。キーを離した瞬間・一時停止・終了で通常の速さに戻る（落ちても OS の設定は汚れない） |
| **ショートカット被り対策** | 押し方を **単押し / ダブルタップ / 長押し（0.35 秒）** から選べる。ダブルタップ・長押しのルールはホットキーに登録せず、キー入力の入口（イベントタップ）で押下を止め、発動しなかった単押しだけを、押したときの前面のアプリへ**1回**直接送り直すので、そのアプリの中のショートカットと共存できる（アクセシビリティ権限が必要。前面のアプリが変わっていたら送らない。直接届けるため、ほかのアプリのグローバルショートカットとしては動かない。押した時点で入力先のアプリを確かめられない押下 — 前面のアプリを切り替えた直後や、Spotlight など前面のアプリ以外への入力 — は止めずに、そのまま届ける）。単押しのルールは専用（排他）で登録し、ほかのアプリが先に専用で登録していて届かないときは原因を表示する（そのアプリが登録をやめると自動で使えるようになる）。ルールごとに **すべてのアプリで有効 / 指定アプリでは無効（除外）/ 指定アプリだけ有効** を選べる（除外中はホットキーの登録自体を外し、そのアプリへキーがそのまま届く）。macOS 標準（`⌘C`・`⌘Tab`・`⌘Space` など）や常駐アプリが使いがちなキー（`⌥Space` など）には 💡 のヒントを表示。macOS が登録を拒否したときは原因と「キーを変更」ボタンを表示。メニューバーの「ショートカットを 5 分間素通し」で一時的に全ショートカットを止められる |
| **音声入力 / キー送出の汎用化** | 「音声入力を呼び出す」を特定のアプリに固定せず、**Typeless / Aqua Voice / Superwhisper / macOS 標準 / 任意のアプリ** から選ぶ形に。アプリ側に設定したキー（Fn・右⌥・`⌥Space` など）をトグル・ホールドで送る。v0.3 の設定は自動で移行（Aqua Voice の設定はそのまま） |
| **ゼロから組む導線** | 設定 › ショートカット の先頭に「＋ ルールを追加」を置き、テンプレートは右の「…」› サンプルから追加 へ。オンボーディングも「ゼロから自分で組む（おすすめ）」を主に |
| **アプリアイコン** | 青×白の「スーツのピクトグラムがキーを叩く」アイコンを同梱。`scripts/build-icon.sh design.png`（1024×1024）で別の PNG に差し替えて再ビルドするだけで反映（アイコンの中の画像のメタデータは取り除く） |

![アプリの巡回の HUD（画面上側中央）](docs/screenshots/cycle-hud.png)

![アプリをループ切替の設定](docs/screenshots/settings-shortcut-cycle.png)

![押している間のカーソル速度](docs/screenshots/settings-cursor-speed.png)

## 特徴（v0.3 まで）

| 機能 | 内容 |
|---|---|
| **Liquid Glass**（v0.3） | macOS 26 以降は Apple 純正の Liquid Glass（`glassEffect`・`GlassEffectContainer`・`glassEffectID` のモーフィング）。macOS 15 以前は多層マテリアル＋1px の光沢の縁＋控えめな影に自動で切り替え。ライト / ダークの両方に対応 |
| コマンドバー風パネル | 既定は `⌥Space`（初期設定の割り当てはこの1件だけ）。大きな角丸のガラスに検索欄と**ピル型の種別切り替え（すべて / テキスト / 画像 / ピン / スニペット）**。各行にコピー元アプリのアイコン・相対時刻（「2分前」）・種別と文字数・画像のサイズ、上位9件に `⌘1〜⌘9` のバッジ。ホバーでコピー・書式なしコピー・ピン・削除のボタンが出る |
| キー操作 | `↑↓` 選択、`↩` 貼り付けて閉じる（v0.5。自動ペーストを OFF にするとコピーだけ）、`⌥↩` コピーのみ、**`⌘1〜⌘9` で上位1〜9件を即貼り付け**（`⌥⌘1〜9` はコピーのみ）、**`⇧↩` 書式なし（プレーンテキスト）**、`⌃↩` 前後の空白を除く（v0.4 までの `⌥↩` から移動。右クリックメニューからも）、`⇥` / `⇧⇥` で種別の切り替え、`⌘P` ピン、`⌘⌫` 削除、`⌘,` 設定。パネルの表示中は、同じキーのグローバルショートカットよりパネルの操作を優先する |
| クリップボード履歴 | テキスト・URL・画像（サムネイル）。ピン留めは上限で消えない。既定 300 件（50〜2000 件） |
| 機密コピーの除外 | `org.nspasteboard.ConcealedType` / `TransientType` / `AutoGeneratedType` や 1Password の型が付いたコピーは保存しない。除外アプリ（パスワード管理アプリなど）からのコピーも保存しない |
| **スニペット**（v0.3 で拡張） | タイトル・本文・キーワード・**タグ**。登録・編集・削除・並び替え。変数 `{{date}}`（YYYY-MM-DD）・`{{time}}`（HH:mm）・`{{datetime}}`（YYYY-MM-DD HH:mm）・`{{clipboard}}`（今のクリップボードのテキスト。画像や空のときは空文字）。パネルの検索・「スニペット」ピルからコピー、ショートカットの「スニペットをコピー」でテンキー1発コピー |
| **自由ショートカット** | ルールを何個でも追加・編集・削除・一時無効化できる。トリガーは設定画面で実際に押して録音（修飾キー `⇧⌃⌥⌘` ＋任意のキー、外付けテンキーを含む）。表示は Apple 風の等幅キーキャップ（`⇧` `Num 1`） |
| **テンキーのビジュアルマップ**（v0.3） | ショートカット設定で「リスト / テンキー配列」を切り替え。ガラスのキーキャップのテンキー（`Num0〜9`・`.`・`Enter`・`+`・`-`・`*`・`/`・`=`・`Clear`）に割り当てを表示し、修飾キーのフィルタ（単体 / `⇧` / `⌃` / `⌥` / `⌘`）で切り替え。キーをクリックすると編集シートが開く |
| **設定の共有（JSON）**（v0.3） | ショートカットのルールとスニペットを JSON で書き出し・読み込み（社内共有向け）。読み込み時は形式・大きさ・件数を検証し、`⌘V` を使うルールは取り込まず、独自の URL スキームは未許可のまま取り込む。先に今の設定を別名で保存する |
| **HUD**（v0.3） | コピー・ショートカット・音声入力の呼び出し時に、画面下部へ小さなガラスのカプセル（「コピーしました」「Typeless 起動」など）を約 0.8 秒表示。フォーカスは奪わない。設定 › 一般 で OFF にできる |
| **オンボーディング**（v0.3） | 初回起動時だけ、①アクセシビリティの確認 ②始め方の選択（ゼロから自分で組む / サンプルから始める）③完了とショートカットの確認 の3ステップ。いつでもスキップでき、設定 › 一般 から再表示できる |
| メニューバー | SF Symbols のモノクロのアイコンで 通常 / 一時停止 / 素通し中 / 録音中（音声入力のキーを押し続けている間）を表示。メニューの「一時停止」でショートカットとクリップボードの取り込みを止める（再起動で解除。停止中も、コピーの機密判定だけは本文を読まずに続ける）。「ショートカットを 5 分間素通し」はショートカットだけを止め、キーを前面のアプリへそのまま届ける（5 分で自動的に戻る） |
| ⌘ 空打ちで英数/かな | 設定 › 一般 で ON（既定 OFF） |

`⌘V` は手動の貼り付けとパネルの「選んだら即ペースト」用に予約していて、トリガーにも送出キーにも使えません（v0.5 の自動ペーストはパネルで選んだときだけ、v0.5.1 の「ペースト」操作はそのルールを押したときだけ、専用の経路で送ります）。

### ショートカットで割り当てられる操作

1. **クリップボード履歴パネルを開く**
2. **音声入力 / キー送出（Typeless・Aqua Voice など）** — アプリ（Typeless / Aqua Voice / Superwhisper / macOS 標準 / 任意のアプリ）を選び、キーを1回押す（トグル）／押している間だけ押し続ける（ホールド）／アプリを前面に・起動／macOS の音声入力（Control 2回）。送るキーは Fn・右⌥ など修飾キー単体や任意の組み合わせ
3. **アプリをループ切替（巡回）**（v0.4） — 登録した 2〜8 個のアプリを押すたびに順番に前面へ（上部中央にアイコンの HUD）
4. **アプリを起動 / 前面に** — `.app` を選ぶか、Bundle ID・アプリ名で指定（前面のときにもう一度押すと隠す）。Bundle ID を指定したときは、その ID のアプリだけを起動する。`.app` を選んだときは、同じ Bundle ID の別のコピーではなく、選んだ場所のアプリを起動する
5. **URL を開く** — `https://` の Web ページ。アプリの URL スキーム（`obsidian://`・`mailto:` など）は、編集画面で開くアプリを確認して「このスキームを許可」を押したものだけ開く（許可は確認したアプリの Bundle ID とインストール先に結び付き、どちらかが変わったら許可し直すまで開かない。開くときは、確認したそのアプリを指定して開く）。`file:`・`javascript:`・`smb:` など危険なスキームは開かない
6. **ショートカットを送る** — 任意のキーの組み合わせを前面のアプリへ送る
7. **コピー / ペースト / カット**（v0.5.1） — 前面のアプリへ `⌘C` / `⌘V` / `⌘X` を送る（ペーストは専用の経路）
8. **ミッションコントロールを開く**（v0.5.1） — Mission Control.app を直接起動する
9. **ToDo を開閉**（v0.6.0） — ToDo パネルを開く（もう一度押すと閉じる）
10. **前のアプリに戻る**（v0.6.1） — 直前に使っていたアプリへ切り替える（もう一度押すと戻る）

ほかに v0.1 からの「範囲スクショ → クリップボード」「スニペットをコピー」も使えます。どのルールも、押し方（単押し / ダブルタップ / 長押し）と有効にするアプリ（すべて / 除外 / 指定アプリだけ）を選べます（v0.4）。

初期設定の割り当ては「`⌥Space` でパネルを開く」だけです。ほかは先頭の「＋ ルールを追加」で、キーと操作を自由に組み合わせて足します。見本が欲しいときは右の「…」› サンプルから追加（外付けテンキー・Lofree Flow Lite 84 の右端4キー・音声入力・アプリ巡回）も使えます。

`⌥Space` は Claude Desktop・Raycast などもよく使うキーなので、一覧に 💡 のヒントが出ます。そのアプリのショートカットを使い続けるなら、Work Keying のルールは別のキーにしてください（Work Keying のルールは専用で登録するので、後から起動したそのアプリには届きません）。前面のアプリの中のショートカットと被るときは、そのルールを **ダブルタップ** か **長押し** にするか（単押しは前面のアプリへ1回だけ届く）、「有効にするアプリ」でそのアプリを除外してください。

![ショートカット一覧](docs/screenshots/settings-shortcuts.png)

### テンキーのビジュアルマップ（v0.3）

設定 › ショートカット の上部で **テンキー配列** を選ぶと、割り当てをテンキーの形で確認できます。修飾キーのフィルタ（単体 / `⇧` / `⌃` / `⌥` / `⌘`）を切り替え、キーをクリックすると、そのキーのルールの編集シートが開きます（割り当てが無いキーは、そのキーをトリガーにした新しいルール）。キーの右上の点は 有効（青）/ 無効（灰）/ 問題があり実行しない（赤）。

![テンキーのビジュアルマップ](docs/screenshots/settings-keymap.png)

### スニペット（v0.3）

設定 › スニペット で、タイトル・キーワード・タグ・本文を編集します。`+` / `−` で追加・削除、ドラッグか `∧` `∨` で並び替え。本文の下のボタンで変数を挿入できます。「ショートカットを割り当て…」で、このスニペットをテンキーなどのキー1つでコピーするルールを作れます。

| 変数 | 展開される内容 |
|---|---|
| `{{date}}` | 今日の日付（YYYY-MM-DD） |
| `{{time}}` | 現在時刻（HH:mm） |
| `{{datetime}}` | 日付と時刻（YYYY-MM-DD HH:mm） |
| `{{clipboard}}` | 今のクリップボードのテキスト。画像・空のときは空文字 |

クリップボードの内容が機密扱い（パスワード管理アプリからのコピーなど）のときは、変数の有無にかかわらずスニペットのコピーを中止します（機密の内容を読まず、上書きもしない）。展開後が 1 MB を超えるスニペットもコピーしません。パネルのプレビューはクリップボードの本文を読まず、`{{clipboard}}` を「（クリップボード）」と表示します（`{{clipboard}}` を使わないスニペットは、コピーするときも本文を読みません）。`{{clipboard}}` を使うスニペットは、機密でないことを確かめてから本文を裏で読み、読み終わってからコピーします（大きな本文や応答の遅いアプリでも、読み終わるまで画面やショートカットを固まらせません。1 MB を超える本文は使わずに中止します）。本文を読んでいる間（通常は一瞬）は、Work Keying からの別のコピーを受け付けず、その間にほかのアプリで行われたコピーは、出所を確かめられないため履歴に入れません。削除したスニペットを指すショートカットは実行せず、設定画面に問題として表示します。

![スニペット](docs/screenshots/settings-snippets.png)

### 設定の書き出し・読み込み（v0.3）

設定 › 一般 の「設定の共有」か、サイドバー下部の「書き出す… / 読み込む…」から使います。チームで同じテンキーの割り当て・定型文をそろえる用途を想定しています。

- 書き出すのは **ショートカットのルールとスニペットだけ**です。スニペットの本文を含む暗号化していない JSON なので、自分だけが読める権限（`0600`）で保存します。保存先のフォルダの共有設定（継承される ACL）によって、作った時点のファイルがほかのユーザーにも開ける場所には書き出しません（書類フォルダなどに書き出してから、必要なら共有先へ移してください）。読み込み側の上限（長さ・件数）を超える設定は書き出さず、どの項目かを表示します。選んだアプリの場所（ユーザー名を含むことがある）と、URL スキームの許可（このマシンで確認したアプリに結び付く）は書き出しません。
- 読み込むときは、リンクをたどらずに通常のファイルだけを開き、形式・版・大きさ（2 MB まで。それ以上は読まない）・件数（ルール 500・スニペット 1000 まで）・各項目の長さを検証し、壊れたファイルやこの版が知らない操作を含むファイルは何も読みません。
- `⌘V`（手動の貼り付け用に予約）をトリガー・送出に使うルールと、修飾キーだけのトリガーは取り込みません。`file:` などの危険な URL は無効にして取り込みます。
- 独自の URL スキーム（`slack://` など）のルールは**無効にして**取り込みます（ファイルに許可が書いてあっても使わず、このマシンで同じスキームを許可していても有効にしません）。確認画面に URL を出すので、編集画面で URL と開くアプリを確認してから有効にしてください。
- 「置き換える」か「今の設定に追加する」を選べます（追加のときは、同じキーのルールは足しません）。取り込む前に今の `settings.json` と `snippets.json` を `.backup-before-import-<日時>` の名前で保存し、保存できなければ取り込みません。2つのファイルを両方保存し、取り込み中の記録（`import-in-progress.json`）を片付けられたときだけ切り替えます（片方を保存できなければ元に戻します）。取り込みの途中でアプリが終了した場合は、次の起動で取り込み前の設定に戻します。確定や復旧を完了できず記録が残っている間は、設定・スニペットの変更を保存せず、新しい取り込みもしません（その間の変更が次の起動の復旧で消えないようにするため）。再起動すると復旧をもう一度試み、設定 › 一般 のボタンで記録を退避すると、いまの内容のまま保存を再開します。

### HUD とオンボーディング（v0.3）

![HUD](docs/screenshots/hud.png)

初回起動時は3ステップのガイドが開きます（スキップ可。設定 › 一般 の「もう一度表示…」、メニューバーの「はじめのガイド…」から再表示できます）。

![オンボーディング](docs/screenshots/onboarding.png)

### 設定例: 外付けテンキー

設定 › キーボードショートカット › 右上の **… › サンプルから追加 › 外付けテンキー（⇧ + テンキー）** で、次の5件が入ります（既に同じキーがあるものは追加しません）。

| トリガー | 操作 |
|---|---|
| `⇧Num0` | クリップボード履歴パネルを開く |
| `⇧Num1` | 音声入力（Aqua Voice・押している間 Fn。編集画面で Typeless などに変えられる） |
| `⇧Num2` | Google Chrome を起動 / 前面に |
| `⇧Num3` | 範囲スクショ → クリップボード |
| `⇧Num+` | `⌘⇧4` を送る |

テンキーのキーは `Num1` のように表示し、通常の数字キー（`1`）とは別のキーとして扱います（`Num0〜9`・`Num.`・`Num*`・`Num+`・`Num-`・`Num/`・`Num=`・`NumClear`・`Num↩ Enter`・JIS の `Num,`）。修飾キーなしのテンキーも割り当てられますが、数字入力ができなくなる旨の警告が出ます（専用のテンキーなら問題ありません）。

### 設定例: 音声入力（Typeless・Aqua Voice・Superwhisper など）

1. 設定 › キーボードショートカット › **＋ ルールを追加 › 音声入力 / キー送出**
2. トリガー欄をクリックして、使いたいキー（例: `⇧Num1`・`⇧⌘Space`）を押す。ほかのアプリと被るなら、押し方を **ダブルタップ** か **長押し** に
3. 「アプリ」で **Typeless / Aqua Voice / Superwhisper / macOS 標準 / 任意のアプリ** を選ぶ（選んだアプリの既定の呼び出し方が入る）
   - **Typeless・Aqua Voice** — 既定は「押している間だけ Fn を押し続ける（ホールド）」。アプリ側をトグル式にしているなら「Fn トグル」
   - **Superwhisper** — 録音キー（例: `⌥Space`）を1回送る（トグル）。アプリ側でキーを変えていたら「送るキー」を合わせる
   - **macOS 標準** — Control キーを2回押す（システム設定 › キーボード › 音声入力 のショートカットを合わせる）
   - **任意のアプリ** — アプリ名とそのアプリに設定したキーを指定（音声入力以外のキー送出にも使える）
4. 必要なら「有効にするアプリ」で、そのキーを自分で使うアプリ（ターミナルなど）を除外
5. 「保存」

![音声入力の設定（ダブルタップ・Typeless）](docs/screenshots/settings-shortcut-voice.png)

- キーの送出にはアクセシビリティ権限が必要です（下の「権限」）。
- Fn で絵文字ビューアや macOS の音声入力が開いてしまう場合は、システム設定 › キーボード の「🌐キーを押して」を「何もしない」にするか、音声入力アプリの起動キーを `右⌥` などに変えて同じキーを Work Keying に記録してください。
- 同じキー（Fn など）を押し続けるルールが複数あっても、最後の1つを離すまで Fn は離しません。
- 押し続けているキーと同じキー（修飾キーの組み合わせが違っても同じキーコード）は、同時にはもう1つ押し続けられず、1回押しでも送りません（先のホールドを途中で終わらせないため）。
- アプリの設定によっては、起動キーの2回押しでハンズフリー（押し続けない）録音になります。Work Keying の「トグル」は1回押しなので、アプリ側を1回押しで開始・停止する設定にするか、「ホールド」を使ってください。
- 「起動していなければ起動する」が ON のとき、アプリが起動していなければ（前面にせず）起動します。起動直後はキーを受け取れないので、準備ができたらもう一度押してください。
- v0.3 で作った Aqua Voice などのルールは、そのまま v0.4 で動きます（アプリの種類は名前から自動で判定）。

## インストール

1. [Releases](https://github.com/NishiKenta/work-keying/releases) から `WorkKeying-v<バージョン>.dmg` をダウンロードする（同じ場所の `.sha256` で `shasum -a 256 -c WorkKeying-v<バージョン>.dmg.sha256` と照合できます）
2. DMG を開き、`Work Keying.app` を `Applications` へドラッグする

動作環境: macOS 14 以降・Apple Silicon（arm64）のみ。Intel Mac には対応していません（配布する DMG もビルドスクリプトも arm64 専用です）。

> **古い版（v0.1〜v0.3）を使っている場合は、古い版を終了してから v0.4 を起動してください。** 同じ保存先に2つのバージョンが同時にアクセスすると、履歴や画像が壊れるおそれがあります。

### 初回起動（Apple Developer ID 未署名アプリ）

配布ビルドは ad-hoc 署名で、Apple の Developer ID 署名・公証をしていません。そのため初回はダブルクリックだけでは開けず、「"Work Keying" は開かれていません」「開発元を検証できません」などと表示されます。まず、ダウンロードしたファイルが Releases の公開物と同じこと（SHA256）を確認してから、macOS のバージョンに合わせて次のどれかで開いてください。

**macOS 15（Sequoia）以降**（右クリック →「開く」では許可できません）

1. `Applications` の `Work Keying.app` をダブルクリックし、警告を「完了」で閉じる
2. システム設定 › プライバシーとセキュリティ を開き、下の方にある「"Work Keying" は…ブロックされました」の「**このまま開く**」を押す（管理者のパスワードを求められます）
3. もう一度開き、確認のダイアログで「このまま開く」を押す

**macOS 14（Sonoma）**

1. Finder で `Work Keying.app` を右クリック（または Control + クリック）→「開く」→ ダイアログで「開く」
2. 開けない場合は、上の macOS 15 と同じく システム設定 › プライバシーとセキュリティ の「このまま開く」

**ターミナルを使う場合（どのバージョンでも）**: 隔離属性を外してから開く

```sh
xattr -cr "/Applications/Work Keying.app"
open "/Applications/Work Keying.app"
```

## 権限

- **アクセシビリティ**（任意）: 音声入力の呼び出し・ショートカットの送出・ダブルタップ / 長押しのルール（許可が無い間は動かず、キーはそのまま前面のアプリへ届く）・カーソル速度・⌘ 空打ちを使うときだけ必要。履歴・スニペットのコピーやアプリの巡回には要りません。
- **画面収録**: 範囲スクショ（`screencapture -i -c`）の初回に求められたら許可。
- ホットキー自体は Carbon `RegisterEventHotKey` なので権限なしで動きます。

### ショートカットが反応しないとき（v0.6.1）

メニューバーのアイコンが ⚠︎ になっていたら、メニューのいちばん上の案内を選ぶと、考えられる原因と直し方が出ます（設定 › 権限 の「キー入力の状態」にも出ます）。安全な入力では macOS が示す持ち主のアプリを、ショートカットの無効化では可能性のあるアプリ（原因とは限らない）を示します。

- **安全な入力（Secure Event Input）**: パスワード欄などでアプリが有効にすると、macOS の保護でダブルタップ・長押し・カーソル速度・⌘ 空打ちが効きません（Work Keying 側では回避できません）。前面のアプリのパスワード欄から離れれば戻ります。Chrome（Chrome リモート デスクトップ・Chrome のアプリを含む）は PIN・パスワード欄の後、別のアプリへ切り替えても解除しないことがあるので、Chrome を終了（⌘Q）して開き直してください。ターミナルで `ioreg -l -w 0 | grep kCGSSessionSecureInputPID` を実行すると、有効にしているプロセスの番号が分かります。
- **ショートカットの無効化（キーボードの取り込み）**: macOS のグローバルショートカットが無効になっている間は、どのアプリの単押しのショートカットも届きません。仮想マシン・リモートデスクトップ・ゲーム配信のアプリがキーボードを取り込むと起きることが多いですが、Work Keying が読めるのは「無効になっている」という macOS の非公開の値だけで、どのアプリが無効にしたかは分かりません。そのため、無効化が始まったときの前面のアプリを可能性のあるアプリとして示すだけで、原因とは限りません。心当たりのあるアプリの取り込みを解除するか、そのアプリを終了してください（別のアプリへ切り替えると取り込みを解除するアプリもあります）。そのアプリを前面にしたまま使いたいルールは、ダブルタップ・長押しにすると届きます。

ad-hoc 署名のため、**アップデート・再ビルドするとアクセシビリティの許可が外れることがあります**。その場合は システム設定 › プライバシーとセキュリティ › アクセシビリティ で Work Keying を一度削除（−）して入れ直してください。

## ビルド（Xcode 不要）

```sh
scripts/test.sh                 # ユニットテスト（swift-testing）
scripts/build-app.sh            # release ビルド（arm64）+ ad-hoc 署名 → build/Work Keying.app
scripts/build-app.sh --install  # → ~/Applications/Work Keying.app にもコピー
scripts/build-dmg.sh            # → dist/WorkKeying-v<VERSION>.dmg と .sha256（マウント・署名検証まで行う）
scripts/build-icon.sh design.png  # PNG（1024×1024）から Resources/AppIcon.icns を作る（メタデータを除き、確かめてから置き換える）
scripts/build-icon.sh           # 引数なしは、スクリプトで描く暫定アイコン（同梱のアイコンを置き換えるので注意）
```

アプリアイコンは `Resources/AppIcon.icns` を `build-app.sh` が同梱し、`Info.plist` の `CFBundleIconFile` に設定します。デザインを差し替えるときは `scripts/build-icon.sh design.png` の後に `scripts/build-app.sh`（または `build-dmg.sh`）を実行するだけです。

Apple Silicon の Mac と Command Line Tools（Swift 6）だけでビルドできます。見本データで画面だけ確認するには:

```sh
"build/Work Keying.app/Contents/MacOS/WorkKeying" --demo --show-panel
"build/Work Keying.app/Contents/MacOS/WorkKeying" --demo --settings-section shortcuts --edit-binding 2
"build/Work Keying.app/Contents/MacOS/WorkKeying" --demo --settings-section shortcuts --shortcuts-view keymap
"build/Work Keying.app/Contents/MacOS/WorkKeying" --demo --show-onboarding --onboarding-step 1
"build/Work Keying.app/Contents/MacOS/WorkKeying" --demo --settings-section shortcuts --edit-binding 1  # アプリの巡回
"build/Work Keying.app/Contents/MacOS/WorkKeying" --demo --settings-section pointer                    # カーソル速度
"build/Work Keying.app/Contents/MacOS/WorkKeying" --demo --cycle-hud 1                                # 上部中央の巡回 HUD
```

`--demo` は毎回新しい一時ディレクトリを使い、実際のクリップボードを読まず、グローバルショートカットも登録しません（普段使いのデータ・設定に触れません）。

## データ

`~/Library/Application Support/WorkKeying/` に固定（`settings.json` / `history.json` / `snippets.json` / `todos.json`（v0.6.0）/ `images/`）。ToDo を Markdown と同期しているときは、選んだ `.md` も読み書きします（チェックボックスの行だけ）。

- 保存先を同時に使えるのは、1つの Work Keying だけです。起動時に保存先のフォルダを排他ロック（`flock`）し、取れなければ（別の Work Keying が使用中）何も読み書きせずに、その旨を表示して終了します。ロックは終了時（異常終了を含む）に外れます。
- 保存先は Bundle ID が違う版でも共通です。保存先のロックに対応していない古いビルドと同時には動かしません。別の版が起動している間は起動せず、起動中に別の版が起動したときは、その版に終了を求めて通知します。古い版が使っていた `pending-images.json` は読みません（残っていても害はありません）。

- このフォルダとその `images/` が自分の実ディレクトリ（リンクでない・所有者が自分）のときだけ使い、0700 / 0600 にします。使えないときは保存せずメモリ上だけで動き、設定 › 一般 に表示します。
- 読めない（壊れた）ファイルは上書きしません。設定 › 一般 で別名に退避して保存を再開できます。その間は新しい画像をディスクへ取り込みません。
- 画像ファイルは、履歴から外した画像だけを、外した後の履歴の保存が成功してから消します。消す直前に、保存先にある履歴ファイル（名前に `history` を含むファイルすべて。`history.json` と、その複製・退避 `history.json.*`、手で作った写し）を読み、どれかが名前を含む画像は消しません（名前は大文字・小文字や JSON の書き方の違いを区別せずに比べます）。保存先の一覧を取れない・読めないファイルがある・JSON として解釈できないファイルがある、のどれか1つでも当てはまるときは、画像を1枚も消しません（設定 › 一般 に表示します。壊れた複製・退避を保存先から移動すると再開します）。ロックなどで消せなかった画像は `pending-images-v2.json` に記録し、次の保存（再起動後も）で再試行します（設定 › 一般 から再試行も可）。
- 履歴や `pending-images-v2.json` の保存に失敗している間は、新しい画像を取り込みません（設定 › 一般 に表示し、「もう一度保存」で再試行できます）。保存前に書いた画像も `pending-images-v2.json` に記録し、保存済みの履歴に載らないまま終了したときは次の起動後の保存で回収します。
- 新しい版の Work Keying で保存された `settings.json` は、読めた内容で動きますが上書きしません（設定 › 一般 で別名に退避すると保存を再開できます）。
- v0.1〜v0.3 の設定ファイルはそのまま読めます。新しい版で初めて起動したとき、移行前の `settings.json` を `settings.json.backup-v<旧版の形式>-<日時>`（v0.3 からは `settings.json.backup-v3-<日時>`）に複製してから新しい形式（v0.4 は形式 4）で保存します。v0.3 のルールは「単押し・すべてのアプリで有効」、音声入力はアプリ名から種類（Aqua Voice など）を判定して移行し、カーソル速度は OFF で始まります。v0.4 の項目（押し方・有効にするアプリ・アプリの巡回）を使うルールを書き出したファイルは形式 2 になり、v0.3 では読み込めません（使っていなければ v0.3 でも読める形式 1）。v0.2 から移行した人には、オンボーディングは出しません。v0.2 の `snippets.json`（タグが無い）もそのまま読めます。起動時に件数の上限を適用して既存の履歴が減る場合も、先に `history.json.backup-before-limit-<日時>` を作ります。
- 1件で 128 KiB（JSON に書いたときの大きさ）を超えるテキストは履歴に入れません。

### 旧版の保存先から移す

旧版の `WORK_KEYING_DATA_DIR` は使いません。起動環境にこの変数が残っている場合だけ、旧データを検出して設定 › 一般 で場所を示します（読み込み・移動はしない）。移すときは:

1. Work Keying を終了する
2. 今の保存先 `~/Library/Application Support/WorkKeying` を丸ごと別名で退避する
3. 旧フォルダの `settings.json` / `history.json` / `snippets.json` と **`images/` フォルダごと** を、新しく作った `~/Library/Application Support/WorkKeying` にコピーする
4. Work Keying を起動して確認する

## 構成

- `Sources/WorkKeyingCore` — UI 非依存のロジック（除外判定・履歴・検索・スニペット展開・ショートカット設定と検証・URL の検証・保存・設定の書き出し / 読み込みの検証・テンキーのマップ・パネルのキー操作・アプリの巡回の順番・カーソル速度の計算・ダブルタップ / 長押しの状態機械・アプリ別の有効範囲・被りのヒント・スニペットフォルダとパネルのタブ・JSON / Clipy XML の読み書き・複数キーの送出・仮想キー・パネルを閉じる判定・パネルを開く位置（マウスのある画面の中へ収める計算））。テスト対象。
- `Sources/WorkKeying` — AppKit / SwiftUI 本体（`NSPanel` + `NSGlassEffectView` / `NSVisualEffectView`、Liquid Glass と互換表示の共通部品 `Glass.swift`、Carbon ホットキー、CGEventTap（⌘ 空打ち・カーソル速度・ダブルタップ / 長押し）とその復旧、安全な入力・キーボードの取り込みの検知、前のアプリの履歴、巡回の HUD、メニューバー）。
- Command Line Tools だけの環境では SwiftUI の `@State` マクロのプラグインが無いため、`@StateObject` + `Box` で状態を持っています。

## ライセンス

[MIT License](LICENSE) © 2026 Kenta Nishi / Work Keying Contributors
