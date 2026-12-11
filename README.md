# 3D Ambient

3D Ambient は、MacのGoogle Chromeブラウザ上で再生した音声を立体音響化するためのアプリです。AirPodsの空間オーディオ再生（ステレオを空間化）を再現してます。

## 動作環境

- macOS 14.2 以降
- Google Chrome
- Bluetoothイヤホン（ヘッドトラッキング機能はAirPods / Beatsのみ対応）

## インストール

配布しているアプリはAppleのDeveloper IDで署名し、Appleの公証（notarization）を受けています。

1. [Releases](https://github.com/sokiK/3d-ambient/releases) から `3D-Ambient-x.y.z.dmg` をダウンロードします。
2. DMG を開き、`3D Ambient.app` を「Applications」フォルダへドラッグします。
3. 「アプリケーション」フォルダから 3D Ambient を開きます。初回は「インターネットからダウンロードされたアプリケーションです」と確認が出るので「開く」を選んでください。

（任意）ダウンロードしたファイルの SHA-256 が Releases に載っている値と一致するかも確認できます。

```
shasum -a 256 ~/Downloads/3D-Ambient-x.y.z.dmg
```

### アップデートするとき

新しいバージョンがあるかは、設定の「3D Ambientについて › アップデートを確認」から確認できます。
GitHub リポジトリの Watch › Custom › Releases を有効にすると、リリース時に通知を受け取れます。

新しい DMG から「アプリケーション」フォルダのアプリを置き換えてください。アプリは1度終了してください。
許可した内容（システムオーディオ録音の許可など）はそのまま引き継がれます。

## 使い方

1. アプリを起動するとメニューバーにアイコンが表示されます。
2. メニューの「開始」を選びます。
3. 「システムオーディオ録音」の許可が必要です。
   初回で許可しなかった場合は「システム設定 › プライバシーとセキュリティ › 画面収録とシステムオーディオ録音」から3D Ambient を許可してください。
4. Bluetoothイヤホンが出力先のとき、Chromeブラウザ上で動画や音声を再生すると空間オーディオ仕様の音の鳴り方に変化します。

細かな調整はメニューの「設定を開く…」から行えます。

## 必要な許可

| 許可 | 用途 |
|---|---|
| システムオーディオ録音 | Chrome の音声を取り込んで空間化するため |
| モーションとフィットネス | ヘッドトラッキング（使う場合のみ） |

## プライバシー

- 取り込んだ音声はリアルタイムで処理して再生するだけで録音・保存は行ってません。
- 自動でネットワーク通信をすることはありません。
  設定の「3D Ambientについて」で **「アップデートを確認」を押したときだけ** で手動で通信を行います。
  GitHub（`api.github.com`）に最新リリースの情報を問い合わせます。個人を特定する情報は送りません。
- 保存するのはアプリの設定値（UserDefaults）だけです。

## ビルド

Xcodeで `3D Ambient.xcodeproj` を開いてビルドします。自分のMacで動かすだけなら Apple Developer アカウントは不要です。

アカウントなしで DMG（Apple Silicon / Intel 両対応・アドホック署名・公証なし）を作るには：

```
./scripts/build-release.sh --adhoc
```

`dist/` に DMG と SHA-256 が出力されます。公証済みの配布版を作る手順は [RELEASING.md](RELEASING.md) を参照してください。

## ライセンス

[MIT License](LICENSE)

Google Chrome は Google LLC の商標です。AirPods は Apple Inc. の商標です。本ソフトウェアは Google LLC および Apple Inc. とは関係がなく、両社による承認・提携を受けたものではありません。
