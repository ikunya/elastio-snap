# elio-backup バックエンド／フロントエンド間プロトコル

`elio-backup` のコア（バックエンド）と GUI（フロントエンド）を切り離すための
契約。フロントエンドは **このイベントストリームだけを** 読んで進捗・成否を
描画し、確認応答を返す。bash / zenity / PyGObject / PySide6 のどれからでも
同じ口を使える。

## 起動フラグ

| フラグ | 効果 |
|-------|------|
| `--json` | イベントを **stdout** へ出力。人間可読ログ（`log`・要約）は **stderr** に回す。`elio-backup ... --json` だけで読める NDJSON が出る。 |
| `--events-fd N` | 同上だがイベントを **fd N** へ出す。stdout/stderr は従来動作のまま（フロントエンドは `3>&1` 等で fd を回収する）。 |
| `-y`, `--yes` | `confirm` を自動的に "y" として扱う（非対話）。 |
| `--pass-fd N` | fd N から 1 行読んで FTP パスワードに使う（netrc / `LFTP_PASSWORD` の代替。秘密を argv に乗せない）。 |

`--events-fd` を使った場合、呼び出し側がその fd を用意する責任がある
（未用意だと書込みで失敗する）。

## 出力形式

1 行 = 1 JSON オブジェクト（改行区切り = NDJSON）。行頭に余計なものはない。
不明な `type` は無視すること（前方互換）。

### イベント種別

| type | 意味 | フィールド |
|------|------|-----------|
| `hello` | 起動時、最初に 1 回 | `tool`(str), `protocol`(int=1) |
| `phase` | フェーズ遷移 | `name`(str): `snapshot`/`copy`/`expand`/`merge`/`recompress`/`finalize`/`restore`/`partition`/`dup`/`clone`/`export`/`done` |
| `progress` | 進捗 | `pct`(int 0-100 or null), `phase`(str), `bytes`(int), `total`(int)。`pct=null` は不定（脈動表示用） |
| `confirm` | 確認が必要（`--yes` 時は出ない） | `msg`(str) |
| `info` | 補足メッセージ | `msg`(str) |
| `error` | 失敗 | `msg`(str), `rc`(int) |
| `result` | 終了マーカー（必ず最後に出る） | `rc`(int), `image`(str, 任意) |

`result` は EXIT トラップで常に発行される。`rc==0` が成功。

`restore --create-partitions` は、存在しないターゲットを空きディスクに自動作成
する際に `phase:partition` と追加の `confirm`（上書き確認とは別、既定 No）を発行
する。GUI は `--yes` で起動するため自動作成を有効にせず、これらのイベントは
発生しない。

## 入力の受け渡し

- `confirm` イベントの応答は **stdin に 1 行**（`y`/`Y` 以外で中止）を書く。
  `--json` 時だけこの仕様。TTY 実行時は従来どおり画面で y/N を受け取る。
- 秘密情報は `--pass-fd` か `LFTP_PASSWORD`/netrc。argv には乗せない。

## 例

```
{"type":"hello","tool":"elio-backup","protocol":1}
{"type":"phase","name":"snapshot"}
{"type":"phase","name":"copy"}
{"type":"progress","pct":6,"phase":"copy","bytes":67108864,"total":1073741824}
...
{"type":"progress","pct":100,"phase":"done","bytes":0,"total":0}
{"type":"result","rc":0,"image":"/backups/sda1.img.zst"}
```

## バックエンド実行の最小例（フロントエンド開発用）

```bash
elio-backup /dev/sda1 /backups/sda1.img --yes --events-fd=3 3>&1 >/dev/null 2>err.log |
while IFS= read -r line; do
    case "$line" in
        *'"type":"progress"'*) echo "pct=$(sed -n 's/.*"pct":\([0-9]*\).*/\1/p' <<<"$line")" ;;
        *'"type":"result"'*)   echo "done rc=$(sed -n 's/.*"rc":\([0-9]*\).*/\1/p' <<<"$line")" ;;
    esac
done
```
