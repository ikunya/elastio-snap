# elio-backup 自動テストスイート 仕様書

## 1. 概要

`elio-backup-test`（リポジトリでは `tests/elio-backup-test`、インストール後は `/usr/bin/elio-backup-test`）は elio-backup のサブコマンド (backup / restore / dup / export) を
ブロックデバイス上で実行し、exit code と出力を検証する自動テストスイート。

- root 権限で実行
- elastio-snap カーネルモジュールのロードを前提
- 実デバイス (SSD / パーティション) または loop デバイスを使用
- テスト結果は結果ディレクトリにログ + サマリーで出力する。結果ディレクトリは `ELIO_TEST_RESULT_DIR` で指定できる。未指定の場合、インストール版（スクリプトが `/usr`・`/bin`・`/sbin` 配下）では `/var/log/elio-backup-test`、ソースツリーからの実行ではスクリプト隣の `results/` を使う。いずれも作成できない場合（例: root 以外での開発実行）は `/var/tmp/elio-backup-test-results` にフォールバックする。`/usr/bin` 配下へは書き込まない

## 2. インターフェース

```
sudo elio-backup-test [elio-backup-path] [--src <dev>] [--dst <dev>] [--dst-small <dev>] [--big <dev>]
```

### 2.1 引数

| 引数 | 必須 | 説明 |
|------|------|------|
| `elio-backup-path` | 任意 (デフォルト `/home/ikuya/git/elastio-snap/elio-backup`) | テスト対象スクリプトのパス |
| `--src <dev>` | 条件付き* | ソース: ディスク (`/dev/sdb`) またはパーティション (`/dev/sda5`) |
| `--dst <dev>` | 条件付き* | 転送先: ディスクまたはパーティション |
| `--dst-small <dev>` | 任意 | サイズ不足テスト用 (src より小さいこと) |
| `--big <dev>` | 任意 | multi-restore テスト用 (2 パーティション作成) |

\* `--src` / `--dst` を指定すると実デバイスモード、未指定で loop デバイスモード。

### 2.2 デバイス処理ルール

#### ソース (`--src`)

| 指定対象 | 条件 | 処理 |
|----------|------|------|
| パーティション + ファイルシステムあり | `blkid TYPE` が非空 | そのまま使用 (read-only) |
| パーティション + ファイルシステムなし | `blkid TYPE` が空 | `mkfs.ext4` でフォーマット |
| 空ディスク | `blkid` が空 | パーティション作成 (full) + `mkfs.ext4` |
| 空でないディスク | `blkid PTTYPE` 或 `TYPE` が非空 | **エラー終了 (exit 1)** |

ソースにはテスト実行中一切書き込まない (バックアップは読み取り専用操作)。

#### 転送先 (`--dst` / `--dst-small` / `--big`)

| 指定対象 | 条件 | 処理 |
|----------|------|------|
| 空パーティション | `blkid TYPE` が空 | `mkfs.ext4` でフォーマット |
| 空ディスク | `blkid` が空 | パーティション作成 + `mkfs.ext4` |
| ファイルシステムあり | `blkid TYPE` が非空 | **エラー終了 (exit 1)** |
| パーティションテーブルあり | `blkid PTTYPE` が非空 | **エラー終了 (exit 1)** |

ディスクのパーティション構成:

| オプション | レイアウト |
|-----------|-----------|
| `--dst` | 1 パーティション (full) |
| `--dst-small` | 1 パーティション (50%) |
| `--big` | 2 パーティション (50% each) |

#### サイズチェック

セットアップ完了後、`dst < src` の場合 **エラー終了 (exit 1)**。

```
ERROR: DST (32GiB) < SRC (465GiB)
  restore/dup tests require dst >= src.
  Use a larger destination device.
```

### 2.3 確認プロンプト

デバイスモードでは実行前に破壊対象を一覧表示し `y/N` を要求する。`y` / `Y` 以外で中断。

### 2.4 loop デバイスモード

`--src` / `--dst` 未指定時:

| 変数 | サイズ | 用途 |
|------|--------|------|
| `LOOP_SRC` | 256MB | ソース |
| `LOOP_DST` | 256MB | 転送先 |
| `LOOP_DST_SMALL` | 128MB | サイズ不足テスト |
| `LOOP_BIG` | 512MB | multi-restore |

全 4 つに `mkfs.ext4` でファイルシステムを作成する。

## 3. テスト一覧

### 3.1 Phase 1: Backup

| # | テスト名 | 内容 | PASS 条件 | SKIP 条件 |
|---|---------|------|-----------|-----------|
| 1 | `backup_full` | 初回バックアップ (フル) | exit 0 + `.zst` 生成 | elastio-snap がデバイス非対応 |
| 2 | `backup_incremental` | 2 回目バックアップ (増分, src 不変) | exit 0 | `backup_full` でイメージ未生成 |
| 3 | `backup_state_recovery` | COW ファイル削除後の回復 | exit 0 | `backup_full` でイメージ未生成 |

**検証項目:**
- #1: `elio-backup $SRC $img` が exit 0 で終わり、`$img.zst` が存在・非ゼロ
- #2: 同じコマンドの再実行が exit 0 (COW dirty page 追跡による増分)
- #3: `/var/lib/elio-backup/*.elastio-cow` を削除 → 再実行でフルにフォールバックして exit 0

**src への影響: なし** (elastio-snap COW はスナップショット経由の読み取りのみ)

### 3.2 Phase 2: Restore

| # | テスト名 | 内容 | PASS 条件 | SKIP 条件 |
|---|---------|------|-----------|-----------|
| 4 | `restore` | イメージを dst にリストア | exit 0 | バックアップイメージ未生成 |
| 5 | `restore_multi` | 同一イメージを 2 つの dst に同時リストア | exit 0 | バックアップイメージ未生成 |
| 6 | `restore_missing_image` | 存在しないイメージからのリストア | exit 10 | なし |
| 6b | `restore_create_partitions` | 空きディスクへ `--create-partitions` で自動作成→リストア | exit 0 | `--blank` 未指定 / 非空き / イメージ未生成 |

### 3.3 Phase 3: Dup

| # | テスト名 | 内容 | PASS 条件 | SKIP 条件 |
|---|---------|------|-----------|-----------|
| 7 | `dup_offline` | アンマウント src → dst へ dd コピー | exit 0 | なし |
| 8 | `dup_live` | マウント済み src → dst へ COW 経由コピー | exit 0 | なし |
| 9 | `dup_verify` | `--verify` 付き dup (cksum 検証) | exit 0 | なし |
| 10 | `dup_size_mismatch` | dst < src で拒否されること | exit 1 | `LOOP_DST_SMALL >= LOOP_SRC` |
| 11 | `dup_dst_mounted` | マウント済み dst へ dup が拒否されること | exit 1 | なし |
| 12 | `dup_shrink_ext4` | `--shrink` で ext4 を縮小コピー | exit 0 | `resize2fs` / `e2fsck` 不存在 |
| 13 | `dup_shrink_xfs` | `--shrink` で xfs が拒否されること | exit 1 | `mkfs.xfs` 不存在 |

**検証項目:**
- #7: src をアンマウント → `dup SRC:DST` (offline モード, dd 直接コピー)
- #8: src をマウント → `dup SRC:DST` (live モード, COW スナップショット経由)
- #9: `dup --verify SRC:DST` → コピー後 cksum で全一致を確認
- #10: `dup SRC:SMALL` → dst が src より小さいため事前検証で exit 1
- #11: dst をマウント → `dup SRC:DST` → マウント済み dst は exit 1
- #12: `dup --shrink 100G SRC:SMALL` → resize2fs で 100G に縮小してコピー
- #13: xfs パーティションに `dup --shrink` → 非対応 FS で exit 1

### 3.4 Phase 4: Export

| # | テスト名 | 内容 | PASS 条件 | SKIP 条件 |
|---|---------|------|-----------|-----------|
| 14 | `export_basic` | raw ディスクイメージ作成 | exit 0 | イメージ未生成 / `qemu-img` / `sfdisk` 不存在 |
| 15 | `export_efi` | `--boot efi` で qcow2 作成 | exit 0 | 同上 |
| 16 | `export_mbr` | `--boot mbr` で vdi 作成 | exit 0 | 同上 |
| 17 | `export_multi` | 複数イメージを 1 ディスクに統合 | exit 0 | 同上 |

### 3.5 Phase 5: Restore + Shrink

| # | テスト名 | 内容 | PASS 条件 | SKIP 条件 |
|---|---------|------|-----------|-----------|
| 18 | `restore_shrink` | `restore --shrink 100G` で dst に縮小リストア | exit 0 | イメージ未生成 / `resize2fs` 不存在 |

### 3.6 Phase 6: Clone (disk-level, 破壊的)

| # | テスト名 | 内容 | PASS 条件 | SKIP 条件 |
|---|---------|------|-----------|-----------|
| 19 | `clone` | src ディスク全体を dst ディスクへ複製 | exit 0 | 実ディスクモードでない / src の親ディスク不明 |
| 20 | `clone_grow` | `clone --grow` で dst が大きい時に最終パーティションを拡張 | exit 0 | 同上 / dst <= src / `growpart` 不存在 |

**検証項目:**
- #19: src ディスク (親) → dst ディスクへ clone。完了後 dst を `work+dst` に再パーティションして後続/後始末に備える
- #20: dst > src の環境でのみ `--grow` を実行。`growpart` + FS 拡張が走る
- src がマウント中のパーティションを持つため live モード (パーティションテーブル dd + パーティション毎 COW + `partprobe`) を通る

### 3.7 Phase 7: Edge Cases

| # | テスト名 | 内容 | PASS 条件 | SKIP 条件 |
|---|---------|------|-----------|-----------|
| 21 | `help` | `--help` が exit 0 | exit 0 | なし |
| 22 | `no_args` | 引数なしでヘルプ表示, exit 0 | exit 0 | なし |
| 23 | `invalid_device` | 存在しないデバイスで backup | exit 3 | なし |

## 4. 判定基準

### 4.1 判定種別

| 種別 | 意味 | 判定 |
|------|------|------|
| PASS | 期待通りの結果 | 成功 |
| FAIL | 期待と異なる結果 | 失敗 |
| SKIP | 前提条件を満たさず実行不能 | 無効 |

### 4.2 期待 exit code の対応

| テスト | 期待 code | 仕様書対応 |
|--------|-----------|-----------|
| backup 系 | 0 | §2.6: 0 = 成功 |
| restore (正常) | 0 | §2.6: 0 = 成功 |
| restore_missing_image | 10 | §2.6: 10 = イメージ不存在 |
| dup (正常) | 0 | §2.6: 0 = 成功 |
| dup_size_mismatch | 1 | §6.4 事前検証: exit 1 |
| dup_dst_mounted | 1 | §6.4 事前検証: exit 1 |
| dup_shrink_xfs | 1 | §6.4: 非対応 FS → exit 1 |
| invalid_device | 3 | §2.6: 3 = ブロックデバイス無効 |

### 4.3 スクリプト全体の exit code

- 全テスト PASS または SKIP → exit 0
- 1 つ以上 FAIL → exit 1

## 5. 出力物

| パス | 内容 |
|------|------|
| `<results>/<test_name>.log` | 各テストの詳細ログ |
| `<results>/summary.txt` | 全テストの PASS/FAIL/SKIP 一覧 + 集計 |

### 5.1 ログ形式

```
Test: backup_full
Description: First backup (full) of /dev/loop35 to /tmp/.../backups/test.img
Command: bash ../elio-backup /dev/loop35 /tmp/.../backups/test.img
Exit code: 0
Date: 2026-10-29 ...

--- Output (stdout + stderr) ---
[elio-backup] ...
--- End ---
  [verify] ...
```

## 6. クリーンアップ

| 対象 | 処理 |
|------|------|
| loop デバイスモード | 全 loop device を detach |
| 実ディスクモード (disk 指定) | パーティションテーブル wipe + 先頭 1MiB ゼロ埋め |
| 実ディスクモード (partition 指定) | 何もしない (パーティションは残る) |
| elastio-snap COW | 全 minor を destroy |
| 一時ディレクトリ | `/tmp/elio-backup-test-$$` を削除 |

## 7. 前提条件

### 7.1 必須

| 項目 | 確認方法 |
|------|---------|
| root 権限 | `EUID == 0` |
| elio-backup スクリプト | `-f` チェック |
| zstd / mkfs.ext4 / losetup / blockdev / dd / findmnt | `command -v` |
| elastio-snap カーネルモジュール | `modprobe` + `lsmod` |

### 7.2 任意 (該当テストのみ)

| ツール | 必要なテスト |
|--------|-------------|
| `qemu-img` (qemu-utils) | export 系 (#14-#17) |
| `sfdisk` (util-linux) | export 系 (#14-#17) |
| `resize2fs` (e2fsprogs) | shrink 系 (#12, #18) |
| `e2fsck` (e2fsprogs) | shrink 系 (#12, #18) |
| `mkfs.xfs` (xfsprogs) | #13 |

## 8. 制約・既知の制約

| 項目 | 内容 |
|------|------|
| loop デバイス + elastio-snap | COW スナップショットが作れない環境あり → backup 系テストは SKIP |
| loop デバイス + `O_DIRECT` | loop は `iflag=direct` / `oflag=direct` をサポートしない → elio-backup 側で自動回避 |
| 同時実行 | テストは直列実行 (並列不可) |
| 破壊的 | dst デバイスは全データが消去される。実行前の確認プロンプトで保護 |
| src 不変保証 | ソースデバイスにはテスト中一切書き込まない |

## 9. 既存仕様書との整合性

### 9.1 整合している項目

| 項目 | 仕様書参照 | 状態 |
|------|-----------|------|
| backup: フル→増分自動判定 | §3.1 状態判定 | OK |
| backup: 読み取り専用 (src 不変) | §3.2 (COW 経由 dd) | OK |
| restore: 複数ペア一括 | §2.3 | OK |
| dup: offline / live モード | §6.1 | OK |
| dup: 事前検証 (dst < src → exit 1) | §6.4 | OK |
| dup: 非対応 FS shrink → exit 1 | §6.4 | OK |
| export: -o / --boot | §2.4 | OK |
| exit 0 / 1 / 3 の意味 | §2.6 | OK |

### 9.2 過去に修正した差異

| 項目 | 内容 | 修正内容 |
|------|------|---------|
| `restore` + 存在しないイメージ | main() の引数チェック `>= 3` が 1 ペア (2 引数) を弾き exit 1 になっていた | `>= 2` に修正 → 正しく do_restore に到達し exit 10 を返す |
| `dup` + マウント済み dst | §2.6 で「マウント済み」→ exit 3 と記載されていた | §2.6 の exit 3 説明を backup 限定に修正 (dup は §6.4 事前検証で exit 1) |

## 10. ルート不要のユニットテスト

`elio-backup-test` とは別に、`tests/elio-backup-meta-test`（インストール後は
`/usr/bin/elio-backup-meta-test`）は root も実ブロックデバイスも不要な軽量テストである。`elio-backup` を source し、外部コマンド
(`lsblk` / `blkid` / `blockdev` / `findmnt` / `sfdisk` など) と `is_block()` を
スタブに差し替えて、メタサイドカーとパーティション自動作成の判断ロジックを検
証する。

```
$ tests/elio-backup-meta-test
...
passed=26 failed=0
```

対象:

| 対象 | 検証内容 |
|------|---------|
| `partition_parent_disk` | `sdb3→sdb` / `nvme0n1p2→nvme0n1` / `mmcblk0p1→mmcblk0`、番号なし (`sdz`) は reject、`PKNAME` 優先 |
| `disk_is_blank` | 空きディスクは受理、パーティションあり / ホルダーあり / マウント済み / 非ブロックは棄却 |
| `create_one_partition` | MiB 切り上げサイズ、既存テーブル時は `--mklabel` をスキップ、`sfdisk --append` に `,N M` を stdin で渡す |
| `write_meta` / `read_meta_field` | `.meta.json` の生成と JSON 妥当性、`size_bytes` / `fstype` / `uuid` / `disk` の往復、不在時は空 |
| `meta_base_from_spec` | 拡張子 `.zst/.xz/.gz` の除去 |

### 10.1 `--create-partitions` の実機テスト

パーティション実作成を含む挙動は `elio-backup-test` の実デバイスモードで
カバーする。空きディスク (`--blank <disk>`) を渡すと、存在しないターゲットへ
の自動作成 → リストアを確認するケースが走る（未指定なら SKIP）。判定ロジック
自体は上記ユニットテストで担保するため、実機ケースは付加的である。
