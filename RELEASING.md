# リリース手順

配布物：Developer ID で署名・公証した DMG を GitHub Releases で配布する。

## 初回だけ：署名と公証の準備（Apple Developer Program 加入後）

1. **Team ID を確認して設定する**
   - [developer.apple.com › Account › Membership](https://developer.apple.com/account) で Team ID を確認する。
   - Xcode でターゲット「3D Ambient」の Signing & Capabilities › Team を加入したチームにする
     （プロジェクトの `DEVELOPMENT_TEAM` が変わる）。
2. **Developer ID Application 証明書を作る**
   - Xcode › Settings › Accounts › チームを選択 › Manage Certificates… › 「＋」› Developer ID Application。
   - 作った証明書はキーチェーンアクセスから `.p12` で書き出し、パスワード付きで安全な場所にバックアップする。
     **リポジトリには絶対に入れない**（`.gitignore` で `*.p12` は除外済み）。
3. **公証用の認証情報を登録する**
   - [account.apple.com](https://account.apple.com) で App 用パスワードを作る。
   - 次を実行してキーチェーンに保存する（プロファイル名は build-release.sh の既定値）。
     ```
     xcrun notarytool store-credentials "3d-ambient-notary" \
         --apple-id "<Apple ID>" --team-id "<Team ID>" --password "<App 用パスワード>"
     ```
4. **最初の公証済みビルドで動作を確認する**（下の「毎回の手順」で DMG を作ってから）
   - 別の Mac（または別ユーザー）で DMG を開き、警告なしで起動できる。
   - 「システムオーディオ録音」の許可ダイアログが出て、Chrome の音が空間化される。
   - ヘッドトラッキングが動く（「モーションとフィットネス」の許可ダイアログが出る）。
   - 音の取り込みが動かない場合は、ターゲットの Signing & Capabilities › Hardened Runtime で
     **Audio Input** にチェックを入れて作り直す（Hardened Runtime 下で必要になる場合がある）。
   - 次のバージョンに置き換えても許可が残る（2 回目のリリース時に確認）。

## 毎回の手順

1. **バージョンを上げる**（Xcode › ターゲット「3D Ambient」› General）
   - Version（`MARKETING_VERSION`）：例 `0.2.0`
   - Build（`CURRENT_PROJECT_VERSION`）：前回より大きい整数
2. **テストを実行する**（Xcode の Product › Test、またはコマンドで）
   ```
   xcodebuild test -project "3D Ambient.xcodeproj" -scheme "3D Ambient"
   ```
3. **コミットしてプッシュする**
   ```
   git commit -am "Release 0.2.0"
   git push origin main
   ```
4. **DMG を作る**（Archive → Developer ID で書き出し → アプリを公証 → DMG → DMG を公証 → 検証）
   ```
   ./scripts/build-release.sh
   ```
   `dist/3D-Ambient-<バージョン>.dmg` と `.sha256` ができる。公証は 1 回あたり数分かかる。
5. **GitHub でリリースを作る**
   ```
   gh release create v0.2.0 dist/3D-Ambient-0.2.0.dmg \
       --title "3D Ambient 0.2.0" --notes-file <リリースノート> --draft
   ```
   - タグは `v` + Version（アプリのアップデート確認はこのタグとアプリの Version を比べる）。
   - リリースノートに SHA-256（`.sha256` の中身）を載せる。
   - 下書きを確認してから GitHub 上で公開する。**Pre-release にはしない**
     （アップデート確認の「最新リリース」に含まれなくなるため）。
6. **アップデート確認を試す**：ひとつ前のバージョンで「3D Ambientについて › アップデートを確認」を押し、
   新しいバージョンが見つかることを確認する。

## アカウントなしで作る場合

```
./scripts/build-release.sh --adhoc
```

アドホック署名・公証なしの DMG ができる（動作確認用。配布には使わない）。

## トラブルシューティング

- 公証が失敗したら、ログを見る：
  ```
  xcrun notarytool log <submission ID> --keychain-profile "3d-ambient-notary"
  ```
- Gatekeeper の判定を確かめる：
  ```
  spctl --assess --type execute --verbose=2 "/Applications/3D Ambient.app"
  ```
