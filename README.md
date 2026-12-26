# NameSearch

<img src="icon.png" width="128" alt="NameSearch icon">

A simple Mac app that searches by file name only, built out of
frustration with Spotlight.

Spotlight cannot find files that are not in its index, network volumes
are not indexed at all, and relevance ranking gets in the way when all
you want is to know where a file with a given name is.

NameSearch keeps no index. It walks the volumes on every search, so
results always reflect the current state, and SMB and other network
volumes work the same as local ones. No content search, no relevance
ranking — just names and extensions. Modern Mac disks are fast enough
that this is plenty.

## Features

- Search scopes: local/removable volumes selected individually,
  network volumes grouped under a single "Network" toggle
- Name matching (excluding extension): contains / starts with /
  ends with, space-separated AND (double quotes keep spaces in one term),
  insensitive to case, width, and diacritics
- Separate extension field (exact match)
- "Include path" toggle to also match folder names
- "Hidden files" toggle (off by default)
- Results stream in as they are found; editing the query cancels and
  restarts the scan
- Columns: Name / Path / Size / Date Modified / Kind, with centered
  headers. Column widths resize by dragging dividers (only the left
  column changes), column order changes by dragging headers, and both
  persist. Minimum column width keeps the label untruncated
- Dates always shown as `yyyy/MM/dd HH:mm`
- Click to select, Command-click to toggle, Shift-click for a range
  (no drag-to-select)
- Double-click or Return to open, Command-Return to reveal in Finder,
  copy paths
- Drag multiple selected files to Finder or other apps: move within a
  volume, copy across volumes, Option forces copy, Command forces
  move (Finder semantics)
- Move to Trash with confirmation (on network volumes this may delete
  immediately)
- Excluded: Trash, node_modules, .git, DerivedData, CoreSimulator,
  the insides of apps and photo libraries (the packages themselves
  still appear), and system areas / duplicate paths at the root of
  the boot volume
- Result cap of 10,000; shows scanned count, elapsed time, and the
  number of unreadable locations
- UI in English, or Japanese when the preferred language is Japanese

## Requirements

- macOS 26 or later
- Xcode Swift toolchain to build

## Build

```sh
zsh make-app.sh
rm -rf /Applications/NameSearch.app
cp -R NameSearch.app /Applications/
```

The app icon is generated from `icon.png` (1024x1024).

## Signing and permissions

With ad-hoc signing the app's identity changes on every build, so
folder-access permissions are requested again each time. Creating a
self-signed code-signing certificate once makes the grants survive
rebuilds.

```sh
zsh setup-signing.sh   # first time only
zsh make-app.sh        # signs with the certificate when present
```

No sandbox. Read access to Desktop/Documents/Downloads etc. is
requested on first use. To read deep into ~/Library, add NameSearch
under System Settings > Privacy & Security > Full Disk Access.

Scanning SMB volumes depends on the server's response speed.
Concurrency is capped at 8.

## License

MIT License. See [LICENSE](LICENSE).

---



Spotlightに困って作った、ファイル名だけで検索する単純なMacアプリ。

Spotlightは索引に入っていないファイルを見つけられず、ネットワーク
ボリュームは索引の対象外で、関連度順の並びも名前で探すときには
邪魔になる。探したいのは「その名前のファイルがどこにあるか」だけ
なのに、それが一番やりにくい。

NameSearchは索引を作らない。検索のたびにその場で走査するので、
結果は常に今の状態で、SMBなどのネットワークボリュームも同じように
対象にできる。内容検索も関連度もない。名前と拡張子だけを見る。
今のMacのディスクは速いので、それで十分間に合う。

## 仕様

- 検索範囲: ローカル／リムーバブルボリュームを個別に選択、
  ネットワークボリュームはまとめて「ネットワーク」として選択
- ファイル名（拡張子を除く）の「を含む／で始まる／で終わる」、
  スペース区切りAND（引用符で囲むとスペース込みで1語）、
  大文字小文字・全角半角・濁点の有無を吸収
- 拡張子の別枠指定（完全一致）
- 「パスも対象」トグルでフォルダ名にも一致させる
- 「隠しファイル」トグル（既定オフ）
- 結果は見つかり次第表示、入力変更で走査をキャンセルしてやり直し
- 列: ファイル名／パス／サイズ／更新日／種類。列ラベルは中央揃え。
  列幅は区切りドラッグ（左の列だけが変わる）、列順はラベルドラッグで
  変更でき、設定に保存される。列幅の最小値は列名が省略されない幅
- 日付表示は `yyyy/MM/dd HH:mm` 固定
- クリックで選択、Cmdクリックで追加・解除、Shiftクリックで範囲選択
  （ドラッグでの複数選択はなし）
- ダブルクリック・Enterで開く、Cmd+EnterでFinderに表示、パスコピー
- 複数選択してFinderや他のアプリへドラッグできる。同一ボリュームでは移動、
  別ボリュームではコピー、⌥でコピー強制、⌘で移動強制（Finderと同じ作法）
- ゴミ箱への削除（確認あり。ネットワークボリュームでは即時削除になる場合がある）
- 除外: ゴミ箱、node_modules、.git、DerivedData、CoreSimulator、
  アプリと写真ライブラリの内部（パッケージ自体は結果に出る）、
  起動ボリューム直下のシステム領域と重複経路
- 結果上限10,000件、走査件数・経過時間・読めなかった場所の数を表示
- UIは英語、優先言語が日本語の環境では日本語

## 要件

- macOS 26以降
- ビルドにXcodeのSwiftツールチェーン

## ビルド

```sh
zsh make-app.sh
rm -rf /Applications/NameSearch.app
cp -R NameSearch.app /Applications/
```

`icon.png`（1024x1024）からアプリアイコンを生成する。

## 署名とアクセス権

アドホック署名だとビルドのたびにアプリの身元が変わり、フォルダアクセスの
許可を毎回求められる。自己署名のコード署名証明書を1回作っておくと、
許可が再ビルド後も残る。

```sh
zsh setup-signing.sh   # 初回のみ
zsh make-app.sh        # 証明書があれば自動でそれで署名する
```

サンドボックスなし。デスクトップ／書類／ダウンロード等の読み取り許可が
初回に出る。~/Libraryの奥まで読むには、システム設定 >
プライバシーとセキュリティ > フルディスクアクセス にNameSearchを追加する。

SMBボリュームの走査はサーバー側の応答速度に依存する。並列度は8に抑えてある。

## ライセンス

MIT License。詳細は [LICENSE](LICENSE) を参照。
