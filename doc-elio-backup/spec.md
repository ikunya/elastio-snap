# elio-backup 仕様書

## 1. 概要

`elio-backup` は elastio-snap を利用したブロックデバイス用バックアップ／リストアシェルスクリプト。
位置引数 2 つ（ブロックデバイス、イメージパス）で呼び出すと、フル／増分を自動判定して実行する。

サブコマンドの比較:

| サブコマンド | ソース | 転送先 | 圧縮 | 用途 |
|-------------|--------|--------|------|------|
| (なし) | ブロックデバイス | イメージファイル (local/SSH/FTP) | ○ | バックアップ取得 |
| `restore` | イメージファイル | ブロックデバイス | 展開 | バックアップからの復元 |
| `clone` | ディスク全体 | ディスク全体 | ✗ | ディスク丸ごと複製 (GPT + 全パーティション) |
| `dup` | パーティション | パーティション | ✗ | パーティション単位の直接コピー |
| `export` | イメージファイル群 | ディスクイメージファイル (qcow2/vdi/vmdk) | 展開 | VM 用ディスク作成 |

- `[user@]host:/path` 構文で SSH 経由の remote 操作に対応（`user@` 省略可）
- `ftp://` / `ftps://` 構文で FTP/FTPS サーバー経由の操作に対応（lftp 使用）
- SSH Connection Multiplexing でパスワード／パスフレーズは 1 回のみ

設計方針:

- 引数は最小限（位置引数 + `-h`/`--help`/`help`。`restore`/`dup` に `--shrink`、`restore` に `--create-partitions`、`export` に `-o`/`--boot`、`dup` に `--bs`/`--no-zero`/`--verify`、`clone` に `--grow`/`--verify`/`--bs`、グローバルに `-p`/`-i`/`-C`）
- 状態ファイルは置かない。`/proc/elastio-snap-info` と COW ファイルから状態を導出
- 圧縮ツールは環境に存在する最善を自動選択（zstd > xz > pigz > gzip）
- エラー時は非ゼロ exit code + stderr 出力

## 2. インターフェース

```
elio-backup [-p <port>] [-i <identity>] <block_device> <backup_image>
elio-backup [-p <port>] [-i <identity>] restore <image>:<bdev> [<image>:<bdev> ...]
elio-backup [-p <port>] [-i <identity>] restore [--shrink <size>] [--create-partitions] <image>:<bdev> [...]
elio-backup [-p <port>] [-i <identity>] export [--boot mbr|efi|hybrid] -o <output> <image1> [image2 ...]
elio-backup clone [--grow] [--verify] [--bs <size>] <src_disk> <dst_disk>
elio-backup dup [--bs <size>] [--no-zero] [--verify] [--shrink <size>] <src>:<dst> [...]
elio-backup -h | --help | help
```

イメージパスの構文:

| 構文 | 例 | バックエンド |
|------|-----|-------------|
| `/path` | `/backups/sda1.img` | local |
| `[user@]host:/path` | `user@192.168.1.100:/backups/sda1.img` | SSH |
| `ftp://[user@]host[:port]/path` | `ftp://user@ftp.example.com/backups/sda1.img` | FTP |
| `ftps://[user@]host[:port]/path` | `ftps://user@ftp.example.com/backups/sda1.img` | FTPS |

引数なしで実行するとヘルプが表示される。

### 2.1 グローバルオプション

| オプション | 説明 |
|-----------|------|
| `-p, -P <port>` | SSH ポート番号（デフォルト 22） |
| `-i <identity>` | SSH 秘密鍵ファイルのパス |

すべてのサブコマンドで任意の位置に指定可能。

### 2.2 バックアップ

| 引数 | 説明 |
|------|------|
| `block_device` | マウント済みパーティション（`/dev/sda1`）。ディスク全体（`/dev/sda`）は不可 |
| `backup_image` | イメージのベースパス。圧縮拡張子は自動付与。`[user@]host:/path` で remote 指定 |

バックアップ成功時、イメージ本体（`<image>.<ext>`）に加え、同じ場所に
`<image>.meta.json`（メタサイドカー）を書き出す。中身は次節の「メタサイドカー」参照。
メタの書き出し失敗は致命的とせず、イメージ本体は完成する（`WARN` を出す）。

### 2.3 リストア

| 引数 / オプション | 説明 |
|------|------|
| `<image>:<bdev>` | リストアペア（1 つ以上）。image は完全パス（拡張子込み） |
| `--shrink <size>` | ファイルシステムを縮小してリストア（ext4/NTFS） |
| `--create-partitions` | 存在しないターゲットを、**完全に空きの親ディスク**上に `.meta.json` のサイズで自動作成する |

複数指定で一括リストア。確認プロンプトは 1 回のみ。

`--create-partitions` は既存パーティションを一切変更しない。作成は次の条件を
すべて満たすときだけ行う。

- ターゲット（`/dev/sdb3` 等）がまだ存在しない
- 親ディスク（`/dev/sdb`）が物理ディスク（TYPE=disk）
- 親ディスクにパーティションが 1 つもない
- 親ディスク自体にファイルシステム / RAID 署名がない（`blkid`）
- 親ディスクのいずれもがマウントされておらず、LVM/RAID/crypt に所属していない

条件を満たさない場合は作成を中止してエラー終了する（データ保護）。確認は既定
No。GUI は `--yes` で起動するため自動作成を有効にしない（CLI 専用）。

空きの親ディスクへ複数ペアを 1 コマンドで指定すると、順に空き領域へ追記する。

### 2.4 export

| 引数 / オプション | 説明 |
|------------------|------|
| `-o <output>` | 出力ファイル（`.qcow2` / `.vdi` / `.vmdk` / `.raw`） |
| `--boot <mode>` | `mbr` / `efi` / `hybrid`。ブートパーティションを先頭に追加 |
| `<image>...` | パーティションイメージ（1 つ以上、圧縮／raw 混在可） |

### 2.5 使用例

```bash
# ローカル バックアップ
sudo elio-backup /dev/sda1 /backups/sda1.img

# remote バックアップ（非標準ポート + 秘密鍵指定）
sudo elio-backup -p 2222 -i ~/.ssh/id_ed25519 /dev/sda1 user@192.168.1.100:/backups/sda1.img

# 複数パーティション一括リストア
sudo elio-backup restore /backups/sda1.img.zst:/dev/sda1 /backups/sda2.img.zst:/dev/sda2

# 空きディスクへリストア（存在しないパーティションをメタのサイズで作成）
#   /dev/sdc が完全に空きであれば sdc1/sdc2 を順に作成して書き込む
sudo elio-backup restore --create-partitions \
    /backups/sda1.img.zst:/dev/sdc1 /backups/sda2.img.zst:/dev/sdc2

# QEMU ブート可能なディスク作成（UEFI）
elio-backup export --boot efi -o /backups/full-disk.qcow2 /backups/sda1.img.zst /backups/sda2.img.zst

# VirtualBox BIOS ブート用 VDI
elio-backup export --boot mbr -o /backups/full-disk.vdi /backups/sda1.img.zst /backups/sda2.img.zst
```

バックアップは初回がフル、2 回目以降が増分として自動実行される。
圧縮形式は初回実行時に決定され、以降は既存イメージの拡張子から検出される。

### 2.6 終了コード

| Code | 意味 |
|------|------|
| 0    | 成功 |
| 1    | 引数エラー / リストアのキャンセル / 同時実行検出 |
| 2    | カーネルモジュール未ロード |
| 3    | ブロックデバイス無効（不存在 / 非ブロック）／backup 時のみ: ソースがマウント済み |
| 4    | 圧縮ツール・`qemu-img` 不存在 |
| 5    | フルバックアップ失敗 |
| 6    | 増分バックアップ失敗 |
| 7    | elastio-snap 状態異常 |
| 8    | 空き minor 不存在 |
| 9    | リストア失敗 / export の GPT 作成失敗 / dup・clone の検証不一致 |
| 10   | リストア元イメージ不存在 / 拡張子不明 |
| 11   | SSH 接続失敗 |

## 3. バックアップフロー

### 3.1 状態判定

`/proc/elastio-snap-info`（JSON）を python3 でパースし、minor 登録状況・既存イメージ・COW ファイル・state を総合判定する。

| minor | 既存イメージ | COW ファイル | state | 判定 |
|-------|-------------|-------------|-------|------|
| 未登録 | - | - | - | フルバックアップ |
| 登録あり | 存在 | 存在 | 2 (incremental) | 増分バックアップ |
| 登録あり | 存在 | 存在 | 1 or 3 | destroy → フルバックアップ |
| 登録あり | 存在 | 不在 | - | destroy → フルバックアップ |
| 登録あり | 不在 | - | - | destroy → フルバックアップ |

増分バックアップの途中（`transition-to-snapshot` 後の中断等）で state が 2 でない場合、
またはイメージパスが以前と異なり COW が別名で残っている場合、状態をリセットしてフルバックアップにフォールバックする。

### 3.2 フルバックアップ

```
 1. elioctl setup-snapshot <bdev> <cow_path> <minor>
 2. dd if=/dev/elastio-snap<minor> | <compress> > <image><ext>
 3. elioctl transition-to-incremental <minor>
 4. .meta.json 書き出し（元サイズ等を記録 / 失敗しても続行）
```

実行後の状態: incremental。

### 3.3 増分バックアップ

```
 1. elioctl transition-to-snapshot <cow_new> <minor>
 2. <decompress> <image><ext> → <image>.raw
 3. elastio-update-img /dev/elastio-snap<minor> <cow_old> <image>.raw
 4. <compress> <image>.raw → <image><ext>.new
 5. mv <image><ext>.new <image><ext>
 6. rm <image>.raw <cow_old>
 7. elioctl transition-to-incremental <minor>
 8. .meta.json 書き出し（元サイズ等を記録 / 失敗しても続行）
```

実行後の状態: incremental（新しい COW で記録継続）。

### 3.4 圧縮ツールの選択

| 優先 | ツール | 圧縮 | 展開 | 拡張子 |
|------|--------|------|------|--------|
| 1 | zstd | `zstd -T0 -q -c` | `zstd -T0 -d -c` | `.zst` |
| 2 | xz | `xz -T0 -z -c` | `xz -d -c` | `.xz` |
| 3 | pigz | `pigz -c` | `pigz -d -c` | `.gz` |
| 4 | gzip | `gzip -c` | `gzip -d -c` | `.gz` |

初回: 優先順に `command -v` で最初にヒットしたツールを使用。
2 回目以降: 既存イメージの拡張子から形式を決定。

## 4. リストアフロー

```
 1. 引数チェック + root 確認
 2. 全ペア検証（bdev: 存在・非マウント / image: 存在・拡張子判定）
    - bdev 未存在 && --create-partitions → 親ディスク空き確認 → 後段で作成
    - bdev 未存在 && --create-partitions 無し → exit 3
 3. --create-partitions 時に限り、存在しないターゲットを空きディスクへ
    新規作成（確認 既定 No / sfdisk --append / partprobe）
 4. 容量検証（.meta.json の size_bytes > 対象サイズ なら exit 3。--shrink 時はスキップ）
 5. サマリ表示 + 確認プロンプト（1 回）
 6. 各ペア: <decompress> <image> | dd of=<bdev> bs=4M
 7. sync
```

- elastio-snap を使用しない（単純な展開 + 書き込み）
- カーネルモジュール不要
- ターゲットがマウント済みなら exit 3
- `.meta.json` が無くても従来どおりリストアできる（容量検証と自動作成のみ不可）

## 4.5 メタサイドカー（`<image>.meta.json`）

バックアップがイメージ本体と同じ場所に書く JSON。リストア側が容量検証と
`--create-partitions` の作成サイズ決定に使う。zstd の `--content-size` は
ブロックデバイス入力では使えない（st_size=0）ため、メタファイルを別に書く。

```json
{
  "format": 1,
  "tool": "elio-backup",
  "kind": "full",
  "created": "2026-12-13T09:00:00Z",
  "source": {
    "dev": "/dev/sdb1",
    "type": "part",
    "disk": "/dev/sdb",
    "fstype": "ext4",
    "uuid": "…",
    "size_bytes": 10737418240
  },
  "image": { "ext": ".zst" }
}
```

- `size_bytes`: バックアップ時点のソースサイズ（`blockdev --getsize64`）
- `disk`: 親ディスク（パーティションなら PKNAME、無ければ名前から導出）
- リモート指定時はイメージと同じリモートパスに `.meta.json` を書く（`r_write`）
- 生成・書き出し失敗は致命的化しない（`WARN`）。リストア側は不在を許容


## 5. export フロー

```
 1. 引数チェック + qemu-img 確認
 2. 各イメージの展開後サイズを取得（1MiB アラインメント）
 3. raw ディスク作成（qemu-img create）
 4. GPT パーティションテーブル作成（sfdisk）
 5. ESP がある場合 FAT32 フォーマット（mkfs.vfat）
 6. 各パーティションを dd で書き込み
  7. qemu-img convert で出力形式に変換
  8. --boot 指定時は grub-install 手順を post_msg で出力
    （CLI: stdout / GUI: zenity ダイアログ）
```

### 5.1 --boot オプション

| mode | 追加パーティション | 用途 |
|------|-------------------|------|
| なし | - | パーティションテーブルのみ |
| `mbr` | BIOS Boot Partition (1MiB, EF02) | BIOS/Legacy ブート |
| `efi` | EFI System Partition (512MB, EF00, FAT32) | UEFI ブート |
| `hybrid` | 上記両方 | BIOS + UEFI |

`--boot` はパーティションの作成のみ行う。GRUB のインストールは Live ISO からの `grub-install` による後処理が必要。

### 5.2 出力形式

拡張子で自動判定: `.qcow2` / `.vdi` / `.vmdk` / `.raw`。未対応の拡張子は qcow2。

## 5.5. clone（ディスククローン）

ディスク全体 (パーティションテーブル + 全パーティションデータ) を別ディスクに複製する。
`dup` はパーティション単位であるのに対し、`clone` は GPT/MBR テーブルも含めて丸ごとコピーする。

```
elio-backup clone [--grow] [--verify] [--bs <size>] <src_disk> <dst_disk>
```

| オプション | 説明 |
|-----------|------|
| `--grow` | dst が src より大きい場合、最後のパーティション + ファイルシステムを自動拡張 |
| `--verify` | コピー後、src と dst の cksum を比較する |
| `--bs <size>` | dd のブロックサイズ (デフォルト 4M) |

### 動作モード

| モード | 条件 | 実装 |
|--------|------|------|
| **offline** | src のパーティションが全てアンマウント済み | `dd if=src of=dst` (ディスク全体) |
| **live** | src のいずれかのパーティションがマウント中 | パーティションテーブル (1MiB) を dd + 各パーティションを COW snapshot 経由でコピー |

### --grow

dst サイズ > src サイズの場合、`growpart` で最後のパーティションをディスク末尾まで拡張し、
ファイルシステムを拡張する (ext4: `resize2fs`, xfs: `xfs_growfs`, NTFS: `ntfsresize`)。

### 制約

- 引数はディスク全体 (/dev/nvme0n1, /dev/sda など)。パーティション指定は不可
- dst ディスクの全パーティションはアンマウントされていること
- `--grow` は cloud-guest-utils (`growpart`) が必要
- ブートローダー (GRUB/EFI) の再インストールは別途必要

## 6. dup（パーティションコピー）

パーティションを別のブロックデバイスにブロックレベルで直接コピーする。
圧縮しない・中間ファイルを作らない・ブロックデバイス → ブロックデバイスに直書きする。
用途: 特定パーティションの複製、ストレージ移行 (パーティション単位)。

```
elio-backup dup [--bs <size>] [--no-zero] [--verify] [--shrink <size>] <src>:<dst> [<src>:<dst> ...]
```

| オプション | 説明 |
|-----------|------|
| `--bs <size>` | dd のブロックサイズ (デフォルト 4M) |
| `--no-zero` | dst が大きい場合、残りのゼロ埋めをしない |
| `--verify` | コピー後、src と dst を逐次読み込み比較する |
| `--shrink <size>` | ファイルシステムを指定サイズに縮小してコピー (例: `500G`) |

### 6.1 動作モード

ソースのマウント状態に応じて自動的に切り替わる。

| モード | 条件 | 実装 |
|--------|------|------|
| **offline** | src がアンマウント済み | `dd if=src of=dst` |
| **live** | src がマウント中 | elastio-snap COW → `dd if=/dev/elastio-snap$minor of=dst` |

### 6.2 offline モード

```
 1. dd if=<src> of=<dst> bs=4M iflag=direct oflag=direct status=progress
 2. sync
```

### 6.3 live モード

```
 1. elioctl get-free-minor → minor
 2. elioctl setup-snapshot <src> <cow_tmp> <minor>
 3. dd if=/dev/elastio-snap<minor> of=<dst> bs=4M oflag=direct status=progress
 4. [verify 時] dd /dev/elastio-snap<minor> | cksum と dd <dst> | cksum を比較
 5. elioctl destroy <minor>
 6. rm <cow_tmp>
 7. sync
```

- ソースは I/O 継続可能 (COW が旧ブロックを保持)
- verify は destroy 前に実行する

### 6.4 事前検証

コピー実行前に全ペアを検証する。**1 つでもエラーがあれば dd を一切実行しない。**

| # | チェック | 失敗時 |
|---|---------|--------|
| 1 | src がブロックデバイスか | exit 3 |
| 2 | dst がブロックデバイスか | exit 3 |
| 3 | dst がアンマウント済みか | exit 3 |
| 4 | `dst_size >= src_size` (shrink 無しの時) | exit 1 |
| 5 | `dst_size >= shrink_size` (shrink 指定時) | exit 1 |
| 6 | shrink 指定時: FS が ext4/NTFS か | exit 1 (xfs/btrfs/vfat) |
| 7 | live モード時: 空き minor があるか | exit 8 |

dst が大きい場合: デフォルトで残りをゼロ埋め、`--no-zero` でスキップ。

### 6.5 ゼロ埋め

```bash
dd if=/dev/zero of=<dst> bs=1M seek=$((src_size / 1048576)) \
   count=$(( (dst_size - src_size) / 1048576 )) oflag=direct
```

### 6.6 verify

`cmp <(dd) <(dd)` は巨大データに対するプロセス置換で不安定な環境があるため、
単一ストリームの `cksum` で比較する（ソースサイズ分のみ読む）。

```bash
# live: destroy 前にスナップショットと dst を比較
sum_snap=$(dd if=/dev/elastio-snap<minor> bs=4M count=<N> | cksum)
sum_dst=$(dd if=<dst> bs=4M count=<N> | cksum)
[ "$sum_snap" = "$sum_dst" ]
# clone live: 各パーティションを destroy 前にスナップショット vs dst で比較
# clone offline: src ディスク全体 vs dst ディスク全体を cksum 比較
```

不一致時: exit 9

### 6.7 制約

- パーティション単位 (ディスク全体の GPT/MBR テーブルはコピーしない)
- 圧縮しない (転送速度 = ディスク書き込み速度が上限)
- live モードでは COW の I/O によるソースの性能劣化が発生する
- dst のファイルシステムは破壊される

## 7. --shrink (ファイルシステム縮小)

`restore` と `dup` に共通のオプション。小さいディスクにリストア/コピーする際にファイルシステムを事前に縮小する。

注: `restore --shrink` は圧縮イメージを一時的に**未圧縮の生ファイルへ展開**してから縮小する。展開は
`dd conv=sparse` による**疎ファイル**として行うため、ゼロ領域（未使用ブロック）は実ディスクを消費せず、
`-C` の一時ディレクトリには**イメージの非ゼロ分ぶんの空き**で足りる。それでも不足した場合は、展開
コンプレッサの "No space left" を待たず、`-C` を空きのあるファイルシステムへ向ける案内を出す。
`dup --shrink` はデバイス間コピー後のパーティションをその場で縮小するため、この一時領域を必要としない。

```
elio-backup restore --shrink 500G /backups/sda1.img.zst:/dev/sdb1
elio-backup dup --shrink 500G /dev/sda1:/dev/sdb1
```

### 7.1 対応ファイルシステム

| FS | 縮小コマンド | 事前チェック |
|----|-------------|-------------|
| ext4 | `resize2fs <img> <size>` | `e2fsck -f` |
| NTFS | `ntfsresize --size <size> <img>` | `ntfsfix` |
| xfs | **非対応** (grow のみ) | エラー表示 |
| btrfs | **非対応** | エラー表示 |
| vfat/fat32 | **非対応** | エラー表示 |

### 7.2 フロー

```
 1. ソースを temp raw イメージにコピー (dd / COW snapshot)
 2. ファイルシステム種別判定 (blkid)
 3. 非対応 FS → エラー
 4. 事前 fsck (e2fsck -f / ntfsfix)
 5. 使用量チェック: shrink_size >= 使用量
 6. 縮小: resize2fs / ntfsresize
 7. dst サイズチェック: shrink_size <= dst_size
 8. temp → dst へ dd 書き込み
 9. 後処理 fsck
10. temp 削除
```

### 7.3 使用例

```bash
# 1TB ext4 を 500GB に縮小して 512GB SSD にコピー
sudo elio-backup dup --shrink 500G /dev/sda1:/dev/sdb1

# 縮小してリストア
sudo elio-backup restore --shrink 500G /backups/sda1.img.zst:/dev/sdb1

# xfs に対して → エラー
$ sudo elio-backup dup --shrink 500G /dev/sda1:/dev/sdb1
ERROR: xfs は縮小をサポートしていません。
       512GB 以上のパーティションを使用してください。
```

## 8. SSH / FTP（remote）対応

### 8.1 パス判定

`://` を含む → FTP/FTPS、`:` を含むが `://` 含まず `:` 前が `/` で始まらない → SSH、それ以外 → local。

```
/path                          → local
user@host:/path                → SSH
host:/path                     → SSH (ローカルユーザー名)
ftp://[user@]host[:port]/path  → FTP
ftps://[user@]host[:port]/path → FTPS
```

SSH: `~/.ssh/config` のエイリアスも利用可能。

### 8.2 接続と認証

事前チェックの順序:

1. `ssh -o BatchMode=yes` で鍵認証を試行（プロンプトなし）
2. 失敗 + 対話 tty あり → パスワード／パスフレーズプロンプト（この接続が ControlMaster として確立）
3. 失敗 + 非対話 → exit 11

Connection Multiplexing により以降の SSH 呼び出しは認証なしで再利用される。

| 項目 | 値 |
|------|-----|
| 制御ソケット | `/tmp/elio-backup-ssh-<host:port の md5 先頭 12 桁>` |
| 持続時間 | 最後の接続から 60 秒（`ControlPersist=60`） |
| 閉鎖 | スクリプト終了時に `ssh -O exit` |

認証方式との対応:

| 方式 | 対話 | 非対話（cron 等） |
|------|------|-----------------|
| 鍵（パスフレーズ無） | OK | OK |
| 鍵 + パスフレーズ | OK（1 回） | NG |
| ssh-agent | OK | OK |
| パスワード | OK（1 回） | NG |

### 8.3 remote バックアップフロー

**フル**:
```
 1. elioctl setup-snapshot <bdev> <cow_local> <minor>
 2. dd if=/dev/elastio-snap<minor> | <compress> | ssh <host> "cat > <path><ext>"
 3. elioctl transition-to-incremental <minor>
```

**増分**:
```
 1. elioctl transition-to-snapshot <cow_new> <minor>
 2. ssh <host> "cat <path><ext>" | <decompress> → <base>.raw
 3. elastio-update-img /dev/elastio-snap<minor> <cow_old> <base>.raw
 4. <compress> <base>.raw | ssh <host> "cat > <path><ext>.new"
 5. ssh <host> "mv <path><ext>.new <path><ext>"
 6. rm <base>.raw <cow_old>
 7. elioctl transition-to-incremental <minor>
```

**リストア**:
```
ssh <host> "cat <path>" | <decompress> | dd of=<bdev> bs=4M
```

### 8.4 制約

- remote 側に必要なのは `cat` と書き込み権限のみ（圧縮ツール不要）
- COW ファイルは常にローカル（`/var/lib/elio-backup/`）に保存。COW I/O のレイテンシがスナップショットの安定性に直結するため
- 増分時は展開用 raw イメージ分のローカル temporary 領域が必要
- 接続途絶時は `.new` ファイルが残る可能性がある（`mv` で原子的に置換するため本体は安全）

### 8.5 FTP/FTPS（lftp）

`lftp` をバックエンドに使用する。各操作ごとに接続を確立する（SSH の ControlMaster と違い永続接続はない）。

#### 認証

パスワードの取得順（URL 内の `user:pass@` はサポートしない）:

| 優先度 | 方法 | 例 |
|--------|------|-----|
| 1 | `LFTP_PASSWORD` 環境変数 | `LFTP_PASSWORD='secret' elio-backup ...` |
| 2 | `~/.netrc` (0600) | `machine host login user password pass` |
| 3 | GUI での入力 (zenity --hide-text) | GUI のみ |

`lftp -u <user> --env-password` によりパスワードを環境変数から渡す (ps に現れない)。

#### 操作マッピング

| 操作 | lftp コマンド |
|------|-------------|
| ファイル読取 | `lftp -c 'cat /path' $url` |
| ファイル書込 | FIFO → `lftp -c 'put /tmp/fifo /path' $url` |
| rename | `lftp -c 'rename /a.new /a' $url` |
| 存在確認 | `lftp -c 'ls /path' $url` (exit code) |
| サイズ取得 | `lftp -c 'size /path' $url` |
| ディレクトリ作成 | `lftp -c 'mkdir -p /path' $url` |

#### 書き込み (FIFO 方式)

SSH と同じくパイプ構造 (`compress | r_write`) を維持するため:

```
pipe → cat → mkfifo → lftp put → FTP server
```

`lftp put` が FIFO をオープンしてブロック待ちし、`cat` が stdin から FIFO に書き込む。
FIFO バッファ (64KB) が自然なフロー制御になる。

#### 制約

- 1 バックアップあたりの接続数: フル=2, 増分=4, リストア=1
- 接続途絶時は `.new` ファイルが残る可能性（SSH と同じ）
- パッシブモードが既定（NAT 越しで動作）

## 9. ファイル配置

### 9.1 ローカルバックアップ

```
/backups/
├── sda1.img.zst            ← バックアップイメージ
├── sda1.img.meta.json      ← メタサイドカー（元サイズ等）
├── sda1.img.zst.new        ← 再圧縮中（増分実行時のみ）
└── sda1.img.elastio-cow    ← COW ファイル

/tmp/elio-backup.XXXXXX/
└── image.raw               ← 展開中（増分実行時のみ、trap で削除）
```

### 9.2 remote バックアップ

COW ファイルはローカルの `/var/lib/elio-backup/<ファイル名>.elastio-cow` に保存。

### 9.3 export temporary

```
/tmp/elio-backup.XXXXXX/
├── disk.raw                ← 統合中の raw ディスク
└── esp.img                 ← ESP フォーマット用（--boot efi/hybrid 時のみ）
```

## 10. 依存関係

| 依存 | 用途 | 条件 |
|------|------|------|
| elastio-snap.ko | COW エンジン | バックアップ時 |
| elioctl / elastio-update-img | スナップショット制御・増分マージ | バックアップ時 |
| bash >= 4.4 | スクリプト実行（`set -u` 下の空配列展開に 4.4 以降が必要） | 常時 |
| python3 | /proc JSON パース・メタ生成/読取 | バックアップ・リストア時 |
| zstd / xz / pigz / gzip | 圧縮・展開 | いずれか 1 つ以上 |
| ssh | SSH remote 操作 | SSH 使用時 |
| lftp | FTP/FTPS 操作 | FTP/FTPS 使用時 |
| qemu-img | export 変換 | export 使用時 |
| sfdisk | GPT 作成 / 空きディスクへのパーティション追記 | export・`restore --create-partitions` 時 |
| blkid / lsblk / findmnt | 空きディスク判定・メタ収集 | バックアップ・`--create-partitions` 時 |
| partprobe / udevadm | 作成後のデバイスノード再読込 | `restore --create-partitions` 時 |
| mkfs.vfat (dosfstools) | ESP フォーマット | `--boot efi/hybrid` 時 |

root 権限必須（ブロックデバイスアクセス、モジュールロード）。

## 11. エラーハンドリング

- `set -euo pipefail`
- 失敗時は stderr に原因を出力し非ゼロで終了
- トランザクショナル処理（transition → update → transition）の途中失敗では状態が壊れる可能性がある。
  次回実行で minor 登録あり + COW 不在を検出したら `elioctl destroy` → フルバックアップにフォールバックする

### 11.1 クリーンアップ

- `/tmp/elio-backup.XXXXXX/` は EXIT trap で削除
- 増分失敗時は COW ファイルを残して再試行可能にする
- SSH 接続失敗時は `.new` ファイルが remote に残る場合がある

### 11.2 出力例

```
[elio-backup] SSH 接続確認: backupuser@192.168.1.100 ... OK
[elio-backup] 圧縮ツール: zstd
[elio-backup] 状態: incremental → 増分バックアップ実行
[elio-backup] transition-to-snapshot ...
[elio-backup] イメージ展開中...
[elio-backup] 増分マージ中...
[elio-backup] 再圧縮中...
[elio-backup] 完了: /backups/sda1.img.zst
```

## 12. 制約

| # | 制約 |
|---|------|
| 1 | ソースはマウント済みパーティションのみ（ディスク全体不可） |
| 2 | 1 bdev に対して 1 イメージ（flock で同時実行を排他） |
| 3 | モジュール再起動後はフルバックアップが再実行される |
| 4 | 増分は展開 → マージ → 再圧縮のため、大容量では時間がかかる |
| 5 | リストアは対話式（y/N プロンプト）|
| 6 | COW ファイルは遅いストレージ（NFS 等）に置かない |

## 13. テスト方針

### バックアップ

| ケース | 期待動作 |
|--------|---------|
| 初回（zstd 有） | `.zst` 生成、exit 0 |
| 初回（圧縮ツール皆無） | exit 4 |
| 2 回目 | 増分実行、同じ形式で更新 |
| bdev 不存在 | exit 3 |
| 非 root | exit 1 |
| 同時実行 | 2 回目が exit 1 |
| イメージ削除後 | destroy → フルバックアップ再開 |
| モジュール再起動後 | フルバックアップ再実行 |

### リストア

| ケース | 期待動作 |
|--------|---------|
| 正常（y） | 書き込み、exit 0 |
| キャンセル（n） | exit 1 |
| ターゲットマウント済み | exit 3 |
| イメージ不存在 | exit 10 |
| 複数ペア一括 | 確認 1 回、順次実行 |
| ターゲットが小さすぎる（meta あり） | 実行前に exit 3（--shrink を案内） |
| 存在しないターゲット・`--create-partitions` 無し | exit 3（自動作成を案内） |
| 存在しないターゲット + 空きディスク | 確認後 sfdisk で作成 → リストア exit 0 |
| 存在しないターゲット + 非空きディスク | 作成中止 exit 3（既存保護） |
| meta 無し + 存在しないターゲット | exit 3（サイズ不明で作成不可） |

### メタサイドカー

| ケース | 期待動作 |
|--------|---------|
| フル/増分バックアップ | `<image>.meta.json` を同所的に生成 |
| meta 内容 | `source.size_bytes` / `disk` / `fstype` / `uuid` が正しい |
| meta 生成不可 | バックアップ本体は成功、`WARN` を出す |

メタ往復・空きディスク判定・パーティションサイズ計算は、root 不要のユニット
テスト `tests/elio-backup-meta-test` で検証する（外部コマンドはスタブ化）。

### SSH

| ケース | 期待動作 |
|--------|---------|
| remote フル | remote にイメージ生成 |
| remote 増分 | 取得 → ローカル更新 → 書き戻し |
| 接続不可 | exit 11 |
| 非対話 + 鍵認証なし | exit 11 |

### export

| ケース | 期待動作 |
|--------|---------|
| zst 2 枚 → .vdi | GPT 付き VDI 生成 |
| --boot efi → .qcow2 | ESP (FAT32) + GPT 付き qcow2 |
| --boot hybrid → .vdi | BBI + ESP + GPT 付き VDI |
| raw + zst 混在 | 正常統合 |
| -o 未指定 | exit 1 |
| qemu-img 不存在 | exit 4 |

## 14. イメージの利用

### 14.1 単一パーティションの変換

```bash
zstd -d -c /backups/sda1.img.zst | qemu-img convert -f raw -O qcow2 - /backups/sda1.qcow2
```

### 14.2 複数パーティションの統合

`export` を使用（§2.4, §5 参照）。

```bash
# VirtualBox BIOS ブート用
elio-backup export --boot mbr -o /backups/disk.vdi /backups/sda1.img.zst /backups/sda2.img.zst
```

生成後、Live ISO から `grub-install` を実行する。

### 14.3 QEMU / VirtualBox でブート

```bash
# QEMU (UEFI)
qemu-system-x86_64 -drive file=/backups/disk.qcow2,if=virtio -m 2048 -enable-kvm

# VirtualBox: VDI をディスクにアタッチ、Firmware = BIOS/UEFI で起動
```

### 14.4 loop デバイスとしてマウント

```bash
sudo losetup -fP /backups/sda1.img.raw
sudo mount /dev/loop0 /mnt
```

## 15. リストア時の注意点

| # | 項目 |
|---|------|
| 1 | ターゲットは必ずアンマウントする |
| 2 | root パーティションのリストアは Live USB/CD から実行する |
| 3 | ターゲットサイズはイメージサイズ以上であること |
| 4 | リストア後は `fsck` を実行する |
| 5 | リストア後に再起動する（カーネルモジュールの残留状態をクリア） |
| 6 | 別ハードウェアにリストアする場合は fstab / initramfs / GRUB / ネットワーク設定を確認する |

### 15.1 リストア手順（典型例）

```bash
# Live USB からブート
lsblk
sudo umount /dev/sda1 2>/dev/null
sudo umount /dev/sda2 2>/dev/null

sudo elio-backup restore \
  /media/sdb1/sda1.img.zst:/dev/sda1 \
  /media/sdb1/sda2.img.zst:/dev/sda2

sudo fsck /dev/sda1
sudo fsck /dev/sda2
sudo reboot
```

### 15.2 リストア後の COW 状態

リストアは elastio-snap の状態に影響しない。
- リストア後に同じ bdev でバックアップすると**フルバックアップ**が実行される
- 既存 COW が残っていれば増分として扱われる
