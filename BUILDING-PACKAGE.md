# elastio-snap パッケージビルドガイド

## ビルド構成

このプロジェクトは以下のコンポーネントを含む:

| ディレクトリ | 内容 |
|-------------|------|
| `src/` | カーネルモジュール (`elastio-snap.ko`) |
| `lib/` | ユーザランドライブラリ (`libelastio-snap`) |
| `app/` | 主要アプリケーション (`elioctl`) |
| `utils/` | ユーティリティ (`elastio-update-img` 等) |

パッケージビルドは [debbuild](https://github.com/debbuild/debbuild)（Debian）または `rpmbuild`（RPM）を使用する。

## 前提条件

### 共通

- `gcc` / `make`
- カーネルヘッダ: `linux-headers-$(uname -r)`（Ubuntu/Debian）または `kernel-devel`（Fedora/RHEL）
- `python3`（`genconfig.sh` が `/proc/elastio-snap-info` 形式の JSON を生成する際に使用）

### Debian / Ubuntu

- `debbuild`（[GitHub Releases](https://github.com/debbuild/debbuild/releases) から .deb を入手）
- `dpkg-buildpackage`（`dpkg-dev` パッケージ）
- `dkms`
- `systemd`（initramfs-tools 連携用）

### Fedora / RHEL

- `rpm-build`（`sudo dnf install rpm-build`）
- `dkms`
- `dracut`

## ソースからのビルド

カーネルモジュールとユーザランドコンポーネントを個別にビルドする:

```bash
# カーネルモジュールのみ（root 必須）
sudo make driver

# カーネルモジュール + ライブラリ + アプリケーション + ユーティリティ
sudo make all

# インストール
sudo make install

# アンインストール
sudo make uninstall

# クリーン
make clean
```

`make driver` 実行時に `src/kernel-config.h` が存在しない場合、`genconfig.sh` が自動実行される。
このスクリプトはカーネルバージョンに応じたコンパイル条件を 108 個の feature test から導出し、
`src/kernel-config.h` を生成する。

### genconfig.sh について

- 引数: `genconfig.sh <kernel-version>`（省略時は `uname -r`）
- `System.map` が読み込めない場合（例: `systemd` の mask による `cpusets` 制限）、
  WARNING を出力して stub 値（addr=0）で続行する
- 生成されるファイル: `src/kernel-config.h`

## Debian パッケージビルド（.deb）

```bash
make deb
```

またはリリース番号を指定:

```bash
make deb RELEASE_NUMBER=2
```

生成されるファイルは `pkgbuild/DEBS/<arch>/` に配置される。

### ビルド手順（内部処理）

1. `dpkg-buildpackage -us -uc -b` が `dist/elastio-snap.spec` を読み込んでビルド
2. `spec` 内の `BuildRequires` に従い `genconfig.sh` が実行される
3. `dpkg-gensymbols --ignore-missing` で symfile を生成
4. 結果が `pkgbuild/DEBS/<arch>/` に移動される

## RPM パッケージビルド

```bash
sudo make rpm
```

生成されるファイルは `pkgbuild/RPMS/` に配置される。

`make rpm` は `check_root` を含むため root 権限が必要（`pkgprep` がビルドディレクトリを作成するため）。

## ディレクトリ構造（ビルド時）

```
pkgbuild/
├── SOURCES/          ← elastio-snap.tar.gz（ソースタール）
├── SPECS/            ← elastio-snap.spec
├── BUILD/            ← ビルド作業ディレクトリ
├── BUILDROOT/        ← パッケージ配置
├── DEBS/
│   ├── all/
│   └── <arch>/       ← 生成された .deb
├── RPMS/             ← 生成された .rpm
└── SRPMS/
```

`make pkgclean` で `pkgbuild/` 全体を削除できる。

## 既知の問題と対処

### System.map が読み込めない

`/boot/System.map-$(uname -r)` が存在しない、または unreadable な場合、
`genconfig.sh` は WARNING を出力して stub 値で続行する。
モジュールのロード時に一部の最適化パスが無効になる可能性がある。

対処:

```bash
# Ubuntu/Debian
sudo apt install linux-image-$(uname -r)

# 既にインストール済みだが System.map が無い場合
ls /boot/System.map-*
# 存在しない場合は linux-image 再インストール
```

### debbuild の usrmerge 問題

Ubuntu 22.04（usrmerge 対応）では、debbuild が `/lib/` 以下のファイルを
`/usr/lib/` として検出できない場合がある。この場合、debbuild 側の
`dpkg_query_paths()` への usrmerge パスフォールバック修正が必要。

### dpkg-gensymbols

Debian ビルド時、`dpkg-gensymbols` が symfile 生成で失敗する可能性がある。
`dist/elastio-snap.spec` では `--ignore-missing` オプションで対処済み。
