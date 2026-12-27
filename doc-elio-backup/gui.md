# elio-backup GUI 仕様書（zenity）

## 1. 概要

`elio-backup gui` で起動すると zenity ダイアログによる GUI が表示される。
引数収集は GUI 上で行い、実行は backend CLI を `gui_run_core` 経由で起動する。`gui_run_core` は backend を `--events-fd=3 --yes` 付きの subprocess として実行し、NDJSON イベント（`progress`/`phase`/`info`/`result`）を zenity のプログレスダイアログに反映する。確認は GUI 側の zenity で済ませ、backend には `--yes` を渡す。
CLI の動作は変更されない。

### 1.1 設計方針

- zenity は対話的な引数収集と進捗表示のみの役割を持つ
- 実際の処理は backend CLI の subprocess (`gui_run_core`) で実行し、`die`/`exit` が GUI を終了させない
- SSH 認証は `SSH_ASKPASS` 機構で zenity ダイアログに転送する
- 進捗は backend の NDJSON `progress` イベントの数値 `pct` を zenity `--progress --percentage` に転送して表示する（`pct` が null のイベントは無視）
- 最後に選択したディレクトリをセッション中に記憶し、次のファイル選択ダイアログの初期表示に使用する（プログラム終了時に消滅）
- 操作開始前に内容と手順を説明するダイアログを表示する
- 操作完了後の共通メッセージ（例: export の grub-install 手順）は `post_msg` 関数で出力し、CLI では stdout、GUI では zenity ダイアログに表示する

## 2. インターフェース

```
elio-backup gui
```

引数は `gui [--frontend=zenity|gtk]`。`--frontend` でフロントエンドを選べる（既定 `zenity`。`gtk` は `gui/elio-backup-gui.py` を python3 で起動し、昇格は pkexec に任せる）。

## 3. 画面フロー

### 3.1 操作種別の選択

起動直後に `zenity --list` で操作種別を選択する。

| 表示名 | 内部処理 |
|--------|---------|
| バックアップ | `do_backup` |
| リストア | `do_restore` |
| ディスククローン | `do_clone` |
| パーティションコピー | `do_dup` |
| ディスクエクスポート | `do_export` |

キャンセル（ウィンドウ閉じる等）で終了（exit 1）。

### 3.2 バックアップ

```
 1. ブロックデバイス選択（zenity --list）
    - /dev/sd*, /dev/vd*, /dev/xvd*, /dev/nvme*p* のパーティションのみ
    - サイズ・FS・マウントポイントを一覧表示
 2. バックアップ先を選択（zenity --list）
    - local → 保存先ファイル選択（zenity --file-selection --save）
      既存の .zst/.xz/.gz を選択した場合、拡張子は除去してベースパスとして扱う
    - remote → host 入力 + パス入力（zenity --entry）
 3. SSH 接続確認（remote の場合）
    - 鍵認証なし + パスワード認証 → SSH_ASKPASS で zenity ダイアログ表示
 4. 実行（`gui_run_core` で backend CLI を NDJSON イベント経由で実行）
 5. 結果通知（zenity --info: "完了 (exit 0)" / zenity --error: "失敗 (exit N)"）
```

### 3.3 リストア（複数ペア対応）

```
 1. 説明ダイアログ表示（zenity --info）
    - 操作内容と WARNING の表示
 2. ループ（「もう 1 つ追加」で繰り返し）:
    a. イメージの場所選択（local: file-selection / remote: URL 入力）
    b. ターゲット bdev 選択（zenity --list）
    c. 「もう 1 つ追加しますか？」（zenity --question）
 3. リストア内容サマリ表示（zenity --info）
 4. 確認（zenity --question）: 「全データが上書きされます」
 5. 縮小オプション（zenity --question → はいの場合 zenity --entry でサイズ入力）
 6. 実行（`gui_run_core` に全ペアを渡して一括実行）
 7. 結果通知（zenity --info / --error）
```

### 3.4 ディスククローン（clone）

```
 1. 説明ダイアログ表示（zenity --info）
    - ディスク全体複製であることと WARNING の表示
 2. コピー元ディスク選択（zenity --list）
    - /dev/sd*, /dev/vd*, /dev/xvd*, /dev/nvme*n* のディスク全体のみ（パーティションは対象外）
 3. 転送先ディスク選択（zenity --list）
    - コピー元に選んだディスクは候補から除外
 4. 転送先の自動アンマウント → 失敗ならエラー
 5. サイズチェック: dst < src → エラー（クローンは不可）
 6. オプションチェックリスト（zenity --checklist）:
    - --grow（dst > src 時のみデフォルトチェック）/ --verify
 7. クローン内容サマリ（zenity --info）
    - 転送先に既存パーティションがあれば WARNING 表示
 8. 確認（zenity --question）: 「転送先ディスクの全データが上書きされます」
 9. 実行（`gui_run_core` で backend CLI を NDJSON イベント経由で実行）
10. 結果通知（zenity --info / --error）
```

### 3.5 パーティションコピー（dup）

```
 1. 説明ダイアログ表示（zenity --info）
    - 操作内容と WARNING の表示
 2. ループ（「もう 1 つ追加」で繰り返し）:
    a. コピー元 bdev 選択（zenity --list）
    b. 転送先 bdev 選択（zenity --list）
    c. サイズ / FS 種別チェック
       - xfs/btrfs + dst < src → 即エラー
       - その他 dst < src → 縮小が必要と通知
    d. 「もう 1 つ追加しますか？」（zenity --question）
 3. コピー内容サマリ表示（zenity --info）
 4. 確認（zenity --question）: 「全データが上書きされます」
 5. オプションチェックリスト（zenity --checklist）:
    - --verify / --no-zero / --shrink
    - --shrink ON の場合: サイズ入力ダイアログ
 6. 実行（`gui_run_core` で backend CLI を NDJSON イベント経由で実行）
 7. 結果通知（zenity --info / --error）
```

### 3.6 ディスク作成（export）

```
 1. 説明ダイアログ表示（zenity --info）
 2. パーティションイメージ複数選択（zenity --file-selection --multiple）
 3. 出力形式選択（zenity --list: qcow2 / vdi / vmdk / raw）
 4. 出力ファイル保存先選択（zenity --file-selection --save、拡張子は自動設定）
 5. --boot モード選択（zenity --list: なし / mbr / efi / hybrid）
 6. 実行（`gui_run_core` で backend CLI を NDJSON イベント経由で実行）
 7. 結果通知
    - 成功 + --boot 指定時: grub-install 手順をダイアログに表示
    - 成功 + --boot なし: 完了メッセージのみ
    - 失敗: exit code と対象パスを表示
```

## 4. SSH 認証（SSH_ASKPASS）

### 4.1 仕組み

GUI モードでは `/dev/tty` から直接パスワードを受け取れないため、
`SSH_ASKPASS` 環境変数に zenity ラッパーを指定し、SSH からパスワード要求があった際に GUI ダイアログで取得する。

```bash
# GUI 初期化時に生成
ASKPASS_SCRIPT="$TMP_DIR/askpass.sh"
cat > "$ASKPASS_SCRIPT" << 'EOF'
#!/bin/bash
zenity --entry --hide-text --title="elio-backup" --text="$1"
EOF
chmod +x "$ASKPASS_SCRIPT"

export SSH_ASKPASS="$ASKPASS_SCRIPT"
export SSH_ASKPASS_REQUIRE="force"
```

### 4.2 動作条件

| 条件 | 動作 |
|------|------|
| OpenSSH >= 7.4 | `SSH_ASKPASS_REQUIRE=force` で tty 有無に関係なく askpass 使用 |
| OpenSSH < 7.4 | `setsid ssh ... < /dev/null` で tty 切り離し |
| 鍵認証（パスフレーズ無） | askpass は呼ばれない（無音で接続） |
| 鍵認証 + パスフレーズ | 初回接続時に zenity でパスフレーズ入力 |
| パスワード認証 | 初回接続時に zenity でパスワード入力 |

Connection Multiplexing と組み合わせることで、パスワード/パスフレーズは **1 回のみ** 入力される。

### 4.3 セキュリティ

- パスワードは zenity の `--hide-text` でマスク表示
- `SSH_ASKPASS` の stdout を通して SSH に渡す（コマンドライン引数には現れない）
- `ps` 出力にパスワードは含まれない

## 5. 進捗表示

### 5.1 方式

backend は NDJSON イベントを `--events-fd=3` で出力し、`gui_run_core` がそれを読み取る。
`progress` イベントの数値 `pct` を zenity `--progress --percentage` に転送し、`phase`/`info`
イベントは `#テキスト` として表示する。`result` イベントの `rc` を `ELIO_CORE_RC` に保存する
（ stderr は `ELIO_CORE_LOG` に保存）。backend 終了時は zenity を `kill` で必ず閉じる
（ `--auto-close` に依存しないため、`pct:100` を出さずに終了してもハングしない）。

```bash
# gui_run_core の骨子
zenity --progress --percentage=0 --auto-close --no-cancel < "$zfifo" &
# backend: $ELIO_SELF <args...> --yes --events-fd=3   (3>&1 でイベントをパイプへ)
#   progress(pct) → zenity に数値を送信 / phase|info → #テキスト
#   result(rc)    → ELIO_CORE_RC に保存
kill $zpid 2>/dev/null || true; wait $zpid 2>/dev/null || true
```

### 5.2 表示テキスト

| 操作 | title（gui_run_core に渡す） |
|------|------------------------------|
| バックアップ | `バックアップ中: <bdev>` |
| リストア | `リストア中: <N> 件`（全ペアを一括） |
| ディスククローン | `ディスククローン中: <src> → <dst>` |
| パーティションコピー | `パーティションコピー中: <N> ペア` |
| ディスクエクスポート | `ディスクエクスポート中` |

## 6. ブロックデバイス一覧の取得

一覧は用途により 2 系統ある。

| 関数 | 対象 | 用途 |
|------|------|------|
| `gui_list_partitions` | パーティションのみ (`type=part`) | バックアップ / リストア / dup |
| `gui_list_disks` | ディスク全体のみ (`type=disk`) | clone |

- `gui_select_bdev` は `gui_list_partitions` を使う（デバイス / サイズ / FS / マウント）
- `gui_select_disk` は `gui_list_disks` を使う（デバイス / サイズ / モデル）。第 2 引数で除外デバイスを指定でき、クローンの転送先選択でコピー元を除外する
- モデル名にスペースが含まれるため、各フィールドは `IFS=$'\t'` で分割し zenity 引数配列として渡す（スペースで word-split しない）
- 1 列 25 文字を超えないようモデル名は切り詰める（zenity の折り返し防止）

## 7. 依存関係

| 依存 | 条件 |
|------|------|
| `zenity` | `gui` 起動時のみ |
| X11 または Wayland セッション | `gui` 起動時のみ |
| 既存の CLI 依存（bash, python3, 圧縮ツール等） | 共通 |

`zenity` が存在しない場合、`gui` 起動時にエラーメッセージを出力して exit 4。

## 8. 制約

| # | 制約 | 説明 |
|---|------|------|
| 1 | GUI 環境でのみ動作 | TTY のみ（SSH セッション等）では `gui` は起動できない |
| 2 | root 権限必須 | CLI と同じ。sudo で起動すること |
| 3 | 非対話環境での `gui` は意味をなさない | cron 等では CLI を直接使用する |
| 4 | SSH の `-p` / `-i` は GUI で指定しない | `~/.ssh/config` で事前設定する |

## 9. コード構成

```bash
# === GUI (zenity) ===
check_zenity()                  # zenity 存在確認 + X 環境確認
gui_init()                      # TMP_DIR, ASKPASS 生成, 環境変数設定
gui_select_action()             # 操作種別選択
gui_select_bdev()               # パーティション一覧選択（gui_list_partitions）
gui_select_disk()               # ディスク一覧選択（gui_list_disks、除外可）
gui_list_partitions()           # lsblk からパーティション一覧生成
gui_list_disks()                # lsblk からディスク一覧生成
gui_select_image()              # イメージファイル選択（複数可）
gui_entry()                     # テキスト入力（remote パス等）
gui_question()                  # Yes/No 確認
gui_run_core()                  # backend CLI を NDJSON イベント経由で実行（進捗ダイアログ）
gui_info()                      # 情報表示
gui_error()                     # エラー表示
gui_do_backup()                 # バックアップフロー
gui_do_restore()                # リストアフロー
gui_do_clone()                  # ディスククローンフロー
gui_do_dup()                    # パーティションコピーフロー
gui_do_todisk()                 # ディスクエクスポートフロー
do_gui()                        # メイン: init → action select → dispatch
```

`main()` のディスパッチ（`--frontend` で切り替え）:

```bash
elif [[ "$1" == "gui" ]]; then
    shift
    frontend="${ELIO_FRONTEND:-zenity}"
    # --frontend zenity|gtk を解析
    case "$frontend" in
        zenity) do_gui ;;     # zenity フロントエンド
        gtk)    gui_gtk ;;    # GTK フロントエンド (gui/elio-backup-gui.py)
    esac
fi
```

### 9.1 追加行数（想定）

約 120〜150 行（コメント含む）。

## 10. 終了コード

CLI と同じ終了コードを使用（§2.6 参照）。
GUI 特有の追加:

| Code | 意味 |
|------|------|
| 4    | zenity 不存在 / X 環境なし（既存の 4 と共有） |
| 1    | ユーザーがキャンセル（ダイアログ閉じる、No 選択） |
