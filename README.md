# elastio-snap

Linux カーネルモジュール (COW スナップショットドライバ) と、それを活用したブロックレベルバックアップツール `elio-backup` のリポジトリ。

## このリポジトリの内容

```
elastio-snap/
├── elio-backup                    # バックアップツール (bash: コア + zenity フロント)
├── src/                           # カーネルモジュール (COW スナップショットドライバ)
│   ├── main.c                     #   モジュール本体
│   └── elastio-snap.h             #   uapi / 共通ヘッダ
├── app/elioctl.c                  # スナップショット制御ツール (elioctl)
├── utils/update-img.c             # 増分マージツール (elastio-update-img)
├── lib/                           # ユーザランドライブラリ (libelastio-snap)
├── debian/                        # .deb パッケージング (debhelper / dpkg-buildpackage)
├── dist/                          # RPM spec と distro 配布スクリプト
├── tests/                         # テスト (elio-backup-test, elio-backup-meta-test, elio-test.sh, python)
│
├── README.md                      # このファイル
├── INSTALL.md                     # [elastio-snap] モジュールのビルド/インストール (英語・原典)
├── BUILDING-PACKAGE.md            # [elastio-snap] パッケージのビルド手順
├── LICENSING.md                   # [elastio-snap] ライセンス
├── README.orig.md                 # [elastio-snap] 元々のモジュール説明 (英語)
├── doc/                           # [elastio-snap] 元からのドキュメント
│   ├── STRUCTURE.md               #   .elastio COW ファイルの構造
│   ├── elioctl.8.md               #   elioctl マニュアルページ
│   └── elastio-update-img.8.md    #   elastio-update-img マニュアルページ
│
└── doc-elio-backup/               # elio-backup 用ドキュメント（下記一覧）
```

`[elastio-snap]` 印のファイルは元のリポジトリ由来のもので、本フォークでは
場所・名前を変えていない。`elio-backup` 用の新規ドキュメントだけが
`doc-elio-backup/` にまとまっている。

## elio-backup

elastio-snap を利用したブロックデバイス用バックアップツール。
初回=フルバックアップ、2回目以降=増分バックアップを自動判定する。

### サブコマンド

| コマンド | 説明 | 例 |
|---------|------|-----|
| (なし) | バックアップ取得 | `elio-backup /dev/sda1 /backups/sda1.img` |
| `restore` | バックアップからの復元（`--create-partitions` で空きディスクに自動作成可） | `elio-backup restore /backups/sda1.img.zst:/dev/sda1` |
| `clone` | ディスク全体を複製 (GPT + 全パーティション) | `elio-backup clone --grow /dev/sda /dev/sdb` |
| `dup` | パーティションを別デバイスにコピー | `elio-backup dup /dev/sda1:/dev/sdb1` |
| `export` | VM 用ディスクイメージ作成 | `elio-backup export -o disk.qcow2 sda1.img.zst sda2.img.zst` |
| `gui` | GUI 起動（既定は zenity） | `elio-backup gui` |
| `elio-backup-test` | 自動テストスイート | `sudo elio-backup-test` |

### 主な機能

- **ライブバックアップ**: COW スナップショットによりマウント中のパーティションをバックアップ
- **自動増分**: 初回は全量、以降は変更ブロックのみ転送
- **圧縮**: zstd > xz > pigz > gzip を自動選択
- **リモート**: SSH / FTP / FTPS に対応
- **パーティションコピー (`dup`)**: 圧縮なしで別 SSD に直接コピー、`--shrink` で縮小も可能
- **ディスククローン (`clone`)**: パーティションテーブル込みでディスク全体を複製、`--grow` で自動拡張
- **VM エクスポート (`export`)**: GPT + ブートパーティション付きのディスクイメージを作成
- **メタサイドカー**: バックアップ時に `<image>.meta.json`（元サイズ等）を記録し、リストアの容量検証に使用
- **空きディスクへの自動作成 (`restore --create-partitions`)**: 存在しないターゲットを、完全に空きのディスクへメタのサイズで作成してリストア（既存パーティションには触れない）

詳細: [doc-elio-backup/spec.md](doc-elio-backup/spec.md)

## カーネルモジュール (elastio-snap.ko)

Linux カーネルのブロックレイヤーに COW (Copy-on-Write) スナップショット機能を提供する。
Windows の VSS (Volume Shadow Copy Service) に相当する。

- マウント中のボリュームをライブスナップショット化
- 増分追跡 (変更ブロックのアドレスのみ記録)
- 予備ボリューム不要 (COW データをソースボリューム上のファイルに保存)

詳細: [README.orig.md](README.orig.md) (英語)、[doc/STRUCTURE.md](doc/STRUCTURE.md)

## ドキュメント

### elio-backup (`doc-elio-backup/`)

| ファイル | 内容 |
|---------|------|
| [doc-elio-backup/spec.md](doc-elio-backup/spec.md) | elio-backup 完全仕様書 (backup/restore/dup/export/shrink/remote) |
| [doc-elio-backup/gui.md](doc-elio-backup/gui.md) | GUI (zenity) の操作フロー仕様 |
| [doc-elio-backup/tests.md](doc-elio-backup/tests.md) | 自動テスト（root 必須スイート + ルート不要ユニットテスト）の仕様 |
| [doc-elio-backup/frontend-gtk.md](doc-elio-backup/frontend-gtk.md) | GTK3 フロントエンド（常駐アイコン）と対応 Ubuntu バージョン |
| [doc-elio-backup/protocol.md](doc-elio-backup/protocol.md) | バックエンド／フロントエンド間 NDJSON イベント契約 |

### elastio-snap（元のリポジトリ由来・未変更）

| ファイル | 内容 |
|---------|------|
| [INSTALL.md](INSTALL.md) | モジュールのビルド/インストール |
| [BUILDING-PACKAGE.md](BUILDING-PACKAGE.md) | .deb / .rpm パッケージのビルド |
| [doc/STRUCTURE.md](doc/STRUCTURE.md) | .elastio COW ファイルのバイナリ構造 |
| [doc/elioctl.8.md](doc/elioctl.8.md) | elioctl コマンドリファレンス |
| [doc/elastio-update-img.8.md](doc/elastio-update-img.8.md) | elastio-update-img コマンドリファレンス |
| [LICENSING.md](LICENSING.md) | ライセンス (GPL) |

## 素早く試す

通常の使い方（次の手順）は従来どおりで変わらない。

```bash
# 1. パッケージインストール (またはソースビルド: BUILDING-PACKAGE.md 参照)
sudo apt install ./elastio-snap-dkms_*.deb ./elastio-snap-utils_*.deb

# 2. パーティションをバックアップ
sudo elio-backup /dev/sda1 /backups/sda1.img

# 3. リストア
sudo elio-backup restore /backups/sda1.img.zst:/dev/sda1

# 3b. 空きディスクへリストア（存在しないパーティションをメタのサイズで作成）
sudo elio-backup restore --create-partitions /backups/sda1.img.zst:/dev/sdc1

# 4. 新 SSD にディスク丸ごとクローン
sudo elio-backup clone --grow /dev/sda /dev/sdb

# 5. パーティション単位でコピー
sudo elio-backup dup /dev/sda1:/dev/sdb1 /dev/sda2:/dev/sdb2

# 6. GUI
sudo elio-backup gui

# テストスイート（要 root・専用ブロックデバイス）
sudo elio-backup-test

# ルート不要のユニットテスト（メタ・空きディスク判定・パーティション計算）
elio-backup-meta-test
```

## 開発者向け: バックエンド／フロントエンド分離

`elio-backup` は特権コア（バックエンド）と GUI（フロントエンド）を NDJSON
イベント契約で分離した。コアに `-y/--yes`、`--json` / `--events-fd N`、
`--pass-fd N` を渡すと対話不要で機械可読になり、GUI はその口を読む差し替え
可能な実装になった（既定は `gui --frontend=zenity`）。

```bash
# コアをヘッドレスで走らせ、進捗イベントだけを拾う例
sudo elio-backup /dev/sda1 /backups/sda1.img --yes --json
```

契約の詳細とフロントエンド追加手順は [doc-elio-backup/protocol.md](doc-elio-backup/protocol.md) を参照。
**通常ユーザの起動方法や既存テスト（`elio-test.sh`, `elio-backup-test`）の使い方は変わらない。**

### GUI フロントエンド（zenity / gtk）

| 起動 | 実体 | 権限 |
|------|------|------|
| `elio-backup gui` | zenity（既定） | `sudo elio-backup gui`（全体 root） |
| `elio-backup gui --frontend=gtk` / `elio-backup-gui` | PyGObject (GTK3) | **一般ユーザーで実行**。操作時のみ pkexec で昇格 |

GTK フロントエンド（`elio-backup-gui`）は **AppIndicator3 の常駐アイコン**を持ち、
backup / restore / dup / clone / export のいずれも、実行中はアイコンを
`ATTENTION`（注意）に切り替える。進捗の文字は GNOME HIG に従いパネルには出さず、
アイコンのメニュー内の読み取り専用表示で確認できる。Ubuntu の
`ubuntu-appindicators` シェル拡張がトレイ領域を描画する。Wayland 対応のため
**sudo せず通常ユーザーで**起動し、root 権限の作業は pkexec で行う。
詳細・対応 Ubuntu バージョンは [doc-elio-backup/frontend-gtk.md](doc-elio-backup/frontend-gtk.md) を参照。

