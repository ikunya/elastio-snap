# elio-backup GTK フロントエンド（elio-backup-gui）

PyGObject (GTK3) 製の GUI。目的は**シェルへの常駐アイコン**で、時間のかかる
バックエンド処理（backup / restore / dup / clone / export）の進捗を常時可见にする。
コアとは NDJSON イベント契約でのみやり取りする
（→ [protocol.md](protocol.md)）。

## 起動

```bash
elio-backup-gui                 # または elio-backup gui --frontend=gtk
```

**必ず一般ユーザーで実行する**（sudo しない）。Wayland では root の GUI は
コンポジタに拒否されるため、権限のいる処理は操作時に **pkexec** で昇格する。
root で起動した場合は警告を出す。

## 対応操作（単一ペアのみ）

| 操作 | 入力 | 出力 |
|------|------|------|
| バックアップ | パーティション | 保存先ファイル |
| リストア | イメージ | リストア先パーティション |
| パーティションコピー (`dup`) | 元パーティション | 先パーティション |
| ディスククローン (`clone`) | 元ディスク | 先ディスク |
| ディスクエクスポート (`export`) | イメージ | 出力イメージ |

破壊的な操作（リストア / dup / clone）は実行前に確認ダイアログを出す。
複数ペアの一括指定は現状 CLI のみ（GUI は 1 ペア）。

リストアで「存在しないターゲットを空きディスクに自動作成」する
`restore --create-partitions` は **CLI 専用**である。GUI はコアを `--yes` で
起動するため自動作成を有効にしない。空きディスクへの復元は CLI を使うこと。

## 常駐アイコン（StatusNotifierItem）

`AyatanaAppIndicator3`（無ければ `AppIndicator3`）で常駐表示。アイコン名は
テーマの `drive-harddisk`。状態は `ACTIVE`（待機・完了）/ `ATTENTION`（実行中・
失敗）に切り替える。GNOME HIG に従い**パネル上のアイコンに文字ラベルは付けず**、
現在の進捗・状態テキストはメニュー内の読み取り専用項目（非活性）に表示する。
メニューは「（状態表示）― 開く… ― 終了」。実行はウィンドウから行う（トレイに
「実行」項目は無い）。実行中は、ウィンドウを閉じると「バックグラウンドで継続する」
旨の確認を、トレイの「終了」を選ぶと「中止して終了してよいか」の確認を出す。
窓を閉じるとアイコンに格納され、処理は継続する。

## アイコン

- トレイ（常駐）: シンボリックアイコン `com.github.elio.backup-symbolic`
  （16px・単色・透過）。GNOME のトップバーで明暗に自動追従する。
- 起動/アプリ: カラーアイコン `com.github.elio.backup`（48px 対応・拡大可能）。
  `.desktop` の `Icon=` とウィンドウに使用。
- 出所: `gui/icons/hicolor/{symbolic,scalable}/apps/`。インストール後は hicolor テーマ
  に入り、アイコンキャッシュは dpkg トリガで更新される。ビルド前から試す場合は
  開発ツリーの `gui/icons` を `set_icon_theme_path()` で追加する。
- `.desktop`: `gui/com.github.elio.backup.desktop`（`desktop-file-validate` 合格）。
  `Exec=elio-backup-gui`, `StartupWMClass=elio-backup-gui`。

## 対応 Ubuntu バージョン

実コードが使う版依存要素（f-string=Python 3.6、`Gtk.ListBox`/`xalign`=GTK3 ≥ 3.16、
常駐アイコン=StatusNotifier 描画）に基づく下限：

| 構成 | 下限 |
|------|------|
| **そのまま（コード変更なし）** | **Ubuntu 18.04 LTS 以降** |
| 16.04（Python 3.5） | 非対応（f-string 不可） |

- `subprocess` は Python 3.6 互換の書き方（`capture_output`/`text=` 不使用）にしている。
- 常駐アイコンの実表示にはシェルの StatusNotifier 対応が必要。
  - Ubuntu (GNOME): `gnome-shell-extension-appindicator` を **17.10 以降**同梱。
  - KDE / XFCE など: 多くの場合ネイティブ表示される（拡張不要）。
- 依存: `python3-gi`, `gir1.2-gtk-3.0`, `gir1.2-ayatanaappindicator3-0.1`
  （18.04〜20.10 では Canonical 版の `AppIndicator3` に自動フォールバック）,
  `gir1.2-notify-0.7`, `pkexec`, `util-linux`。
