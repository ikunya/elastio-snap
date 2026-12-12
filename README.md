# elastio-snap

Linux カーネルモジュール (COW スナップショットドライバ) と、それを活用したブロックレベルバックアップツール `elio-backup` のリポジトリ。

## このリポジトリの内容

```
elastio-snap/
├── elio-backup                    # バックアップツール (bash スクリプト)
├── src/                           # カーネルモジュール (COW スナップショットドライバ)
│   ├── main.c                     #   モジュール本体
│   └── elastio-snap.h             #   uapi / 共通ヘッダ
├── app/elioctl.c                  # スナップショット制御ツール (elioctl)
├── utils/update-img.c             # 増分マージツール (elastio-update-img)
├── lib/                           # ユーザランドライブラリ (libelastio-snap)
├── debian/                        # .deb パッケージング (debhelper / dpkg-buildpackage)
│
├── README.md                      # このファイル
├── README.orig.md                 # 元々のカーネルモジュール説明 (英語)
├── INSTALL.md                     # カーネルモジュールのビルド/インストール手順
├── BUILDING-PACKAGE.md            # .deb パッケージのビルド手順
├── LICENSING.md                   # ライセンス
│
├── SPEC-elio-backup.md            # elio-backup 仕様書 (メイン)
├── SPEC-elio-backup-gui.md        # elio-backup GUI 仕様書
├── SPEC-elio-backup-tests.md      # elio-backup 自動テスト仕様書
│
└── doc/
    ├── STRUCTURE.md               # .elastio COW ファイルの構造
    ├── elioctl.8.md               # elioctl マニュアルページ
    └── elastio-update-img.8.md    # elastio-update-img マニュアルページ
```

## elio-backup

elastio-snap を利用したブロックデバイス用バックアップツール。
初回=フルバックアップ、2回目以降=増分バックアップを自動判定する。

### サブコマンド

| コマンド | 説明 | 例 |
|---------|------|-----|
| (なし) | バックアップ取得 | `elio-backup /dev/sda1 /backups/sda1.img` |
| `restore` | バックアップからの復元 | `elio-backup restore /backups/sda1.img.zst:/dev/sda1` |
| `clone` | ディスク全体を複製 (GPT + 全パーティション) | `elio-backup clone --grow /dev/sda /dev/sdb` |
| `dup` | パーティションを別デバイスにコピー | `elio-backup dup /dev/sda1:/dev/sdb1` |
| `export` | VM 用ディスクイメージ作成 | `elio-backup export -o disk.qcow2 sda1.img.zst sda2.img.zst` |
| `gui` | zenity GUI | `elio-backup gui` |

### 主な機能

- **ライブバックアップ**: COW スナップショットによりマウント中のパーティションをバックアップ
- **自動増分**: 初回は全量、以降は変更ブロックのみ転送
- **圧縮**: zstd > xz > pigz > gzip を自動選択
- **リモート**: SSH / FTP / FTPS に対応
- **パーティションコピー (`dup`)**: 圧縮なしで別 SSD に直接コピー、`--shrink` で縮小も可能
- **ディスククローン (`clone`)**: パーティションテーブル込みでディスク全体を複製、`--grow` で自動拡張
- **VM エクスポート (`export`)**: GPT + ブートパーティション付きのディスクイメージを作成

詳細: [SPEC-elio-backup.md](SPEC-elio-backup.md)

## カーネルモジュール (elastio-snap.ko)

Linux カーネルのブロックレイヤーに COW (Copy-on-Write) スナップショット機能を提供する。
Windows の VSS (Volume Shadow Copy Service) に相当する。

- マウント中のボリュームをライブスナップショット化
- 増分追跡 (変更ブロックのアドレスのみ記録)
- 予備ボリューム不要 (COW データをソースボリューム上のファイルに保存)

詳細: [README.orig.md](README.orig.md) (英語)、[doc/STRUCTURE.md](doc/STRUCTURE.md)

## ドキュメント

| ファイル | 内容 |
|---------|------|
| [INSTALL.md](INSTALL.md) | カーネルモジュールのビルド/インストール |
| [BUILDING-PACKAGE.md](BUILDING-PACKAGE.md) | .deb パッケージのビルド (Ubuntu/Debian) |
| [SPEC-elio-backup.md](SPEC-elio-backup.md) | elio-backup 完全仕様書 (backup/restore/dup/export/shrink/remote) |
| [SPEC-elio-backup-gui.md](SPEC-elio-backup-gui.md) | GUI (zenity) の操作フロー仕様 |
| [SPEC-elio-backup-tests.md](SPEC-elio-backup-tests.md) | tests/run-tests.sh 自動テストスイートの仕様 |
| [doc/STRUCTURE.md](doc/STRUCTURE.md) | .elastio COW ファイルのバイナリ構造 |
| [doc/elioctl.8.md](doc/elioctl.8.md) | elioctl コマンドリファレンス |
| [doc/elastio-update-img.8.md](doc/elastio-update-img.8.md) | elastio-update-img コマンドリファレンス |
| [LICENSING.md](LICENSING.md) | ライセンス (GPL) |

## 素早く試す

```bash
# 1. パッケージインストール (またはソースビルド: BUILDING-PACKAGE.md 参照)
sudo apt install ./elastio-snap-dkms_*.deb ./elastio-snap-utils_*.deb

# 2. パーティションをバックアップ
sudo elio-backup /dev/sda1 /backups/sda1.img

# 3. リストア
sudo elio-backup restore /backups/sda1.img.zst:/dev/sda1

# 4. 新 SSD にディスク丸ごとクローン
sudo elio-backup clone --grow /dev/sda /dev/sdb

# 5. パーティション単位でコピー
sudo elio-backup dup /dev/sda1:/dev/sdb1 /dev/sda2:/dev/sdb2

# 6. GUI
sudo elio-backup gui
```
