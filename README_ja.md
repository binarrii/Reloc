<div align="center">
  <img src="docs/icon.png" alt="Reloc Icon" width="96" height="96" />
  <h1>Reloc</h1>
  <p><strong>iPhone・iPad 向けオンデバイス仮想アクセサリ位置情報シミュレーター</strong></p>
  <p>
    Swift・Objective-C 製 · 6言語対応（日本語・英語・簡体字中国語・繁体字中国語・韓国語・アラビア語） · オンデバイス仮想アクセサリによるアクセサリ級 GPS 注入
  </p>
  <p>
    <a href="./README.md">中文</a> · <a href="./README_en.md">English</a> · <strong>日本語</strong> · <a href="./README_ar.md">العربية</a>
  </p>
  <p>
    <a href="#更新終了のお知らせ"><img src="https://img.shields.io/badge/Status-Discontinued-6E7781?style=flat-square" height="20" /></a>
    <a href="#対応環境"><img src="https://img.shields.io/badge/Platform-iOS%20%7C%20iPadOS%2016.0%E2%80%9327.3.1-0A84FF?style=flat-square" height="20" /></a>
    <a href="#ソースからビルド"><img src="https://img.shields.io/badge/Stack-Swift%20%7C%20ObjC-F05138?style=flat-square" height="20" /></a>
    <a href="#免責事項とライセンス"><img src="https://img.shields.io/badge/License-MITNC--1.0-red?style=flat-square" height="20" /></a>
  </p>
</div>

---

## 更新終了のお知らせ

> [!NOTE]
> **本プロジェクトは更新およびメンテナンスを終了しました。**
>
> Reloc は一貫して無料のオープンソースかつ**開発・デバッグ用途限定**として公開してきましたが、無断転売・グレー／ブラックマーケットでの悪用、およびやむを得ない不可抗力の事情により、更新とメンテナンスを終了することにしました。今後は新バージョンの公開、OS 互換性対応、技術サポートを行いません。有料での転売品には十分ご注意いただくとともに、違法・不正な用途での使用は固くお断りします。

- **iOS 27.4 beta 以降で動作不可**：Apple 公式ファームウェアの `accessoryd` 比較解析により、**iOS 27.4 beta（`24D5036h` / `24D5036l`）** では `com.apple.accessories.transport-server` に対してプライベート entitlement `com.apple.private.accessories.transport-client` の強制検証が有効化され、未認可アプリの XPC 接続が直接拒否されることが確認されました。**非脱獄の iOS 27.4+ ではアプリコード側での回避は不可能です。** 詳細は [対応環境](#対応環境) を参照してください。
- **配布チャネル**：Reloc のパッケージは **AltStore Classic 公式内蔵のおすすめソース** に掲載されました。AltStore Classic から直接取得・インストールできます（引き続き完全無料・オープンソースですので、有料での購入にご注意ください）。

---

## 概要

**Reloc** は、iPhone および iPad 本体のみで動作するアクセサリ級の位置情報シミュレーションアプリです。システムの `CoreAccessories` を通じてデバイス内に仮想アクセサリ接続と iAP2 エンドポイントを直接構築し、iAP2 リンク同期・MFi-v3 認証・NMEA-0183（`$GPGGA` / `$GPRMC`）ストリーム送信を行うことで、iOS に標準外部 GPS アクセサリとしてリアルタイム座標を認識させます。

**物理アクセサリ不要・PC不要・ペアリングファイル不要・ループバックプロキシ／VPN 不要・Wi-Fi 不要**で、モバイルデータ通信（4G/5G）環境下でも単体で位置注入が完結します。

---

## 主な機能

| モジュール | 機能詳細 |
| :--- | :--- |
| **固定位置シミュレーション** | 地図タップ選択、表示範囲内のリアルタイム検索候補（Apple `MKLocalSearch` + OpenStreetMap Nominatim フォールバック）、WGS-84 / GCJ-02 座標・標高の手動入力、実際の地形標高の自動取得、多段逆ジオコーディング、実位置との距離計測および 15 km 超の遠距離警告、実行中のターゲット位置ホット更新 |
| **ルートシミュレーション** | **道路ルート作成**（複数経由地の道路スナップ、長押しドラッグで微調整）、**手描きルート**（1本指でトラック／公園周回を描画し始点付近で自動ループ閉合）、**GPX インポート／エクスポート**（GPX 1.0/1.1）に対応。**途中地点からの開始**（スライダーで任意位置から出発）、歩行／ランニング／自転車／車の4プリセット、リアルタイム速度調整と **ペース（min/km）表示**、自然なペース変動とカーブ減速、任意の **信号待ち／小休止シミュレーション**、単発／往復／ループおよび **目標距離・目標周回数での自動停止** を搭載 |
| **仮想ジョイスティック** | 独立した **360° フローティング仮想ジョイスティック** による自由移動モード。リアルタイムの方向操作、4段階クイック速度と自由変速、**方位ロック自動クルーズ**（バックグラウンドでも固定方位へ定速移動）に対応 |
| **マルチマップ・座標補正** | デフォルトはネイティブ **Apple マップ（MapKit）** で、中国本土ポリゴンによる高精度 GCJ-02 ↔ WGS-84 双方向補正を内蔵（香港・マカオ・台湾および海外はオフセットゼロ）。さらに API キー不要の純粋 WGS-84 タイル地図（**Esri 世界地図 / OpenStreetMap / 衛星写真**）を内蔵。±0.3 m の滑らかな微小ゆらぎ、Dynamic Island／ステータスバー表示のオン／オフ切替に対応 |
| **ローカル直結・戻し防止** | **航空級スクリーニング回避モード（`CLActivityType.airborne`・標準オン）** と **デュアル SIM モバイル切替シールド** を内蔵；ローカル仮想アクセサリ切断時の自動指数バックオフ再接続、**位置情報サービスをワンタップ更新（PiP カウントダウン：自動 7秒/18秒 または 7/15/30秒）**、Surge / Shadowrocket / Loon / Clash / Quantumult X 向けの安全な戻し防止プロキシルール（Apple `gs-loc`、`cl2.apple.com` 基地局タイル、AutoNavi `bluedot` 検証のみ遮断し地図と検索を維持）を内蔵 |
| **長時間バックグラウンド維持** | 純粋なネイティブ位置情報バックグラウンドモード（無音音声再生の競合・余分な電力消費なし）、イベント駆動の低ウェイクアップループ、単調クロックによる時刻補正耐性、一時切断や意図しない購読解除からの自動復旧 |
| **ショートカット・自動化** | 4つのネイティブ **Apple ショートカット（App Intents）**：**仮想位置情報を開始**、**保存済みルートを開始**、**座標を指定して位置を開始**（WGS-84 / GCJ-02 対応）、**仮想位置情報を停止**（いずれも PiP ガイド表示のオン／オフ対応）。`reloc://start`、`reloc://route`、`reloc://favorite`、`reloc://stop` URL スキームにも対応 |
| **データ管理・診断** | お気に入りの **グループタグ・キーワード検索・完全編集（座標／標高／メモ）**、お気に入り＋ルート一括の **JSON バックアップ／移行および重複排除マージインポート**、6言語切替（日・英・簡体中・繁体中・韓・アラビア語 RTL 完全対応）、リアルタイム `CoreLocation` 診断パネルとプロトコルログを内蔵 |

---

## 他の位置情報ツールとの違い

非脱獄 iOS 環境における主な単体位置情報ツールは、**オンデバイス仮想アクセサリ（Reloc）**、**MitM ネットワーク位置書き換え（MitM 版 Wloc）**、**開発者向け位置シミュレーション（RoamControl 等）** の 3 方式に大別されます。注入レイヤー・前提要件・システム識別フラグ・ポリシー互換性に本質的な違いがあります。

| 比較項目 | Reloc（オンデバイス仮想アクセサリ） | MitM 版 Wloc（ネットワーク位置書き換え） | RoamControl（開発者向け位置シミュレーション） |
| :--- | :--- | :--- | :--- |
| **基本原理** | システムの `CoreAccessories` でローカル仮想アクセサリと iAP2 エンドポイントを作成し、MFi-v3 認証後に NMEA-0183（`$GPGGA` / `$GPRMC`）をストリーム注入 | プロキシモジュールまたはローカル Packet Tunnel で `gs-loc`（`/clls/wloc`）を HTTPS 復号（MitM）し、返却される Wi-Fi／基地局座標を書き換え | `LocalDevVPN` ローカルループバックとデバイスペアリングを介して、iOS の開発者向け位置シミュレーションサービス（Xcode `Simulate Location` と同系統）を呼び出し |
| **前提環境** | 署名済みアプリのインストールのみ。**PC・ペアリングファイル・VPN／プロキシループバック・CA 証明書は不要**、モバイル通信単体で動作 | Surge / Shadowrocket / Loon / QX 等のプロキシアプリまたは内蔵 Packet Tunnel が必要。加えて**自己署名ルート CA 証明書のインストールと完全な信頼**が必須 | **`LocalDevVPN`** の導入・常時接続およびデバイスペアリングが必要（一部 OS では初回ペアリングに PC が必要） |
| **VPN スロット占有** | **占有しない**（15 km 以内はプロキシ不要、遠距離の戻し防止ルールも既存プロキシを併用可能） | **占有する**（プロキシアプリまたは Packet Tunnel による通信処理に依存） | **占有する**（`LocalDevVPN` トンネルの維持が必要で、他のプロキシアプリとの併用が困難） |
| **`CoreLocation` ソース識別** | `isProducedByAccessory = true`<br>`isSimulatedBySoftware = false`（標準外部 GPS アクセサリ扱い） | `isProducedByAccessory = false`<br>`isSimulatedBySoftware = false`（通常のネットワーク測位扱い） | `isProducedByAccessory = false`<br>`isSimulatedBySoftware = true`（システムがソフトウェア模擬と明示） |
| **トラストアセットバージョン `1014` の影響** | **影響なし**（HTTPS MitM 復号を行わず、任意の戻し防止ルールも `REJECT` 遮断のみ） | **トラストアセットバージョン `1014` では動作不可、それ以前のバージョンで有効** | **影響なし**（`gs-loc` の MitM 復号に依存しない） |
| **主な制約** | サイドロード／署名が必要。15 km 超の遠距離は `CLNmeaScreener` の検査対象（戻し防止ルールまたは Wi-Fi 完全オフ／機内モードが必要）。バックグラウンドは Jetsam の制御対象 | **トラストアセットバージョン `1014` で MitM が無効化**。近年の iOS では `locationd` キャッシュが強く、機内モードや再起動によるクリアが必要になりやすい | ペアリング状態と `LocalDevVPN` トンネルの維持が必要。システムレベルで `isSimulatedBySoftware = true` フラグが付与される |

---

## 対応環境

> [!WARNING]
> **iOS 27.4 beta（`24D5036h` / `24D5036l`）以降、オンデバイス仮想アクセサリ方式は動作しません。**
> `accessoryd` でプライベート entitlement `com.apple.private.accessories.transport-client` が強制チェックされるようになり、通常署名・サイドロード・開発者証明書では取得できません。継続利用は **iOS 27.3.1 以前** に限られます。

| デバイス / OS | 対応状況 | 備考 |
| :--- | :---: | :--- |
| **iPhone · iOS 16.0 – 27.3.1** | 対応 | iOS 16.0 以降の非脱獄実機にて動作確認済み。`27.2.1` / `27.3.x` では監査警告ログが出力されますが接続は許可されます |
| **iPad · iPadOS 16.0 – 27.3.1** | 対応 | iPadOS 16.0 以降の Wi-Fi / Cellular モデル実機にて動作確認済み（iPadOS ファームウェアは個別未検証ですが、同じ `accessoryd` ポリシーが適用される見込みです） |
| **iPhone / iPad · 27.4 beta+** | **動作不可** | 公式 iOS 27.4 beta（`24D5036h` / `24D5036l`）の `accessoryd` にて未認可 XPC 接続の強制拒否を確認済み |

> オンデバイス仮想アクセサリ通信路のシステム認証を通過するには、有効な **MFi-v3** 認証情報が必要です。

### iOS 27.4 beta で動作しなくなった原因

iOS 27.4 beta では `CoreAccessories.framework` の読み込みや `ACCTransportClient` の 6 つの ObjC メソッド署名検証は通過するものの、`createConnectionWithType:0 andIdentifier:` が `nil` を返し、`error.virtual.create_conn`（`仮想アクセサリ接続の作成がシステムにより拒否されました。プロトコルログを確認してください。`）が発生します。

`iPhone12,1` 公式ファームウェアの `/System/Library/PrivateFrameworks/CoreAccessories.framework/Support/accessoryd` を比較した結果は以下のとおりです：

| OS バージョン | Build | リリース日 | `ACCTransportServer` の挙動 |
| :--- | :--- | :--- | :--- |
| **iOS 27.0.1** | `24A446` | 2026-09-28 | チェックなし（`isConnectionEntitled:` / `shouldAcceptConnection:` / `com.apple.private.accessories.transport-client` 自体が存在しない） |
| **iOS 27.3 beta 1** | `24C5037i` | 2026-11-03 | **監査ログのみ（許可）**：ブール値 entitlement `com.apple.private.accessories.transport-client` を確認し、欠落時に `Unentitled XPC connection...` を出力するが、`shouldAcceptConnection:` は常に `YES`（`mov w0, #0x1`）を返却 |
| **iOS 27.2.1** | `24B156` | 2026-11-09 | **監査ログ文字列を確認**：同様に `com.apple.private.accessories.transport-client` と `Unentitled XPC connection...` を保持 |
| **iOS 27.3 beta 3 / 27.3.1** | `24C5058a` / `24C101` | 2026-11-30 / 2026-12-21 | **監査ログのみ（許可）**：`27.3.1` でも `Unentitled XPC connection...` を出力して `YES` を返却 |
| **iOS 27.4 beta** | `24D5036h` / `24D5036l` | 2026-12-15 / 2026-12-22 | **強制拒否**：`Rejecting XPC connection from pid %d! (Missing entitlement: '%@')! (API: ACCTransportClient / acc_transport_client)` を出力して `NO` を返却し、`ACCXPCServerBase listener:shouldAcceptNewConnection:` が `com.apple.accessories.transport-server` への `NSXPCConnection` を即座に拒否 |

`hasBooleanEntitlement:` は `valueForEntitlement:` のブール値のみを参照し、ホワイトリスト・代替 entitlement・デベロッパモードでの回避経路はありません。`com.apple.private.accessories.transport-client` は Apple のプライベート entitlement のため、**非脱獄の iOS 27.4+ ではアプリコードの修正による復旧はできません**。

---

## 入手方法・使い方

- **AltStore Classic 公式内蔵おすすめソース（推奨）**：Reloc のパッケージは **AltStore Classic 公式内蔵のおすすめソース** に掲載されており、AltStore Classic から直接インストールできます（iOS 版 Safari での `.ipa` 破損リスクを回避可能）。
- **その他の署名・導入方法**：従来どおり GitHub Releases の未署名 IPA を署名して導入するか、下記手順でソースからビルドできます。

1. Reloc を開き、**「位置情報」** タブで地図タップ・住所検索・WGS-84 座標の手動入力（地形標高は自動取得・手動変更可）で地点を選び、**「位置情報を開始」** をタップします。
2. 開始後すぐにシステムの位置が切り替わらない場合は、ホームカードの **「位置情報サービスをワンタップ更新（PiPガイド）」** をタップし、フローティング PiP の案内に従って iOS の「位置情報サービス」をオフにし、7秒待ってから再度オンにします。
3. ホーム画面に **「アクセサリGPSが有効です」** と表示されたら、そのまま他のアプリへ切り替えて使用できます。
4. 終了時は **「停止して復元」** をタップします。古いキャッシュが残る場合は、案内どおりに復元用の更新手順を実行してください。

> プロトコルログのハンドシェイクや ACK は仮想アクセサリ通信路への送信完了のみを示します。実際にシステム側へ反映されたかは、ホーム状態または **「診断」** タブの `CoreLocation` 実測座標と `isProducedByAccessory` フラグで確認してください。
>
> **遠距離利用時の注意（>15 km）**：現在地から 15 km 以内であれば Wi-Fi・モバイル通信オンのまま安定して動作します。15 km を超える県外・海外の座標やルートをシミュレートする場合は、下の **[遠距離戻し防止プロキシルール](#遠距離戻し防止プロキシルール)**（Apple `gs-loc` と AutoNavi `bluedot` のみ遮断、通信維持）を設定するか、機内モードをオンにしたうえで「設定 → Wi-Fi」から Wi-Fi を完全にオフにして、`CLNmeaScreener` による現在地への引き戻しを防いでください。

---

## 遠距離戻し防止プロキシルール

現在地から **15 km 以上** 離れた座標（都市間・国境越え）をシミュレートする場合やモバイルデータ通信中は、iOS の `locationd` や一部地図 SDK が Apple の `gs-loc`、`cl2.apple.com`（基地局測位タイル）および AutoNavi（高徳）の `bluedot` ネットワーク測位検証ドメインへ周辺の Wi-Fi・基地局情報を照会し、`CLNmeaScreener` による NMEA 拒否・推測航法の停止・実位置への引き戻しが発生する場合があります。

アプリ内蔵の **「モバイル耐干渉モード（`.airborne` スクリーニング回避・標準オン）」** に加え、プロキシアプリで以下 4 つの厳密なルールを `REJECT-DROP`（Quantumult X は `reject`）し IPv6 / DNS ハイジャックを有効にすることで、**機内モードにせず通常どおりインターネット接続を保ったまま** モバイル通信・遠距離セッションの安定性を大幅に向上できます。アプリ内の **「設定 → 遠距離戻し防止プロキシルール」** からワンタップでコピー・モジュール書き出しが可能です（Surge では任意の `include-all-networks` 強化スイッチも選択可能）。手動で追加する場合は以下のルールを使用してください：

**Surge（`.sgmodule`）**

```ini
#!name=Reloc Anti-Snapback
#!desc=Block Apple gs-loc, cl2 cellular location tiles, and AutoNavi bluedot verification endpoints to stabilize virtual GPS over Wi-Fi and Cellular without breaking map tiles or search.

[General]
ipv6 = true
ipv6-vif = always
hijack-dns = %APPEND% *:53

[Rule]
AND,((DOMAIN-KEYWORD,apple),(DOMAIN-KEYWORD,gs-loc)),REJECT-DROP
DOMAIN-SUFFIX,cl2.apple.com,REJECT-DROP
DOMAIN-SUFFIX,bluedot.is.autonavi.com,REJECT-DROP
DOMAIN-SUFFIX,bluedot.is.autonavi.com.gds.alibabadns.com,REJECT-DROP
```

**Shadowrocket（`.module`）/ Loon（`.plugin`）**

```ini
#!name=Reloc Anti-Snapback
#!desc=Block Apple gs-loc, cl2 cellular location tiles, and AutoNavi bluedot verification endpoints to stabilize virtual GPS over Wi-Fi and Cellular without breaking map tiles or search.

[Rule]
AND,((DOMAIN-KEYWORD,apple),(DOMAIN-KEYWORD,gs-loc)),REJECT-DROP
DOMAIN-SUFFIX,cl2.apple.com,REJECT-DROP
DOMAIN-SUFFIX,bluedot.is.autonavi.com,REJECT-DROP
DOMAIN-SUFFIX,bluedot.is.autonavi.com.gds.alibabadns.com,REJECT-DROP
```

**Clash (Mihomo) / Stash**

```yaml
rules:
  - AND,((DOMAIN-KEYWORD,apple),(DOMAIN-KEYWORD,gs-loc)),REJECT-DROP
  - DOMAIN-SUFFIX,cl2.apple.com,REJECT-DROP
  - DOMAIN-SUFFIX,bluedot.is.autonavi.com,REJECT-DROP
  - DOMAIN-SUFFIX,bluedot.is.autonavi.com.gds.alibabadns.com,REJECT-DROP
```

**Quantumult X**

```ini
[filter_local]
host-wildcard, *gs-loc*apple*, reject
host-suffix, cl2.apple.com, reject
host-suffix, bluedot.is.autonavi.com, reject
host-suffix, bluedot.is.autonavi.com.gds.alibabadns.com, reject
```

> **重要**：上記 4 ルールは `apple` + `gs-loc` の複合一致、`cl2.apple.com` 基地局タイルおよび AutoNavi `bluedot` サフィックスのみを厳密に遮断します。`ls.apple.com` や `autonavi.com` 全体の遮断、または `apple` を伴わない単独 `gs-loc` の遮断は地図表示・検索・経路案内に影響するため避けてください。ルール有効化後、一度「位置情報サービスをワンタップ更新」を実行して古いキャッシュを消去すると最も効果的です。

---

## ショートカット

Reloc は 5 つのネイティブ **Apple ショートカット（App Intents）** を提供し、すべて「PiP 更新ガイドの表示」切替と `reloc://` URL スキームに対応しています：

| アクション名 | 機能説明 |
| :--- | :--- |
| **仮想位置情報を開始** | お気に入り地点を選択（または固定指定）→ 仮想アクセサリ GPS を開始 → 任意で PiP 更新タイマーを起動し「位置情報サービス」画面へ遷移してキャッシュを消去（`prefs:root=Privacy&path=LOCATION` も出力） |
| **保存済みルートを開始** | 保存済みのルートを直接読み込んで移動シミュレーションを開始（PiP ガイドと設定遷移は任意） |
| **座標を指定して位置を開始** | 任意の緯度・経度（WGS-84 / GCJ-02 対応）と標高を直接渡して仮想 GPS を開始。NFC タグやオートメーション連携に最適 |
| **仮想位置情報を停止** | 仮想アクセサリ通信路を切断 → 任意で復元用 PiP カウントダウンを起動し「位置情報サービス」画面へ遷移して残留キャッシュを消去、実 GPS へ迅速に復帰 |
| **位置情報キャッシュを更新** | 稼働中（7秒/18秒更新 PiP）・停止中（7秒復元 PiP）を自動判別して `prefs:root=Privacy&path=LOCATION` を出力。標準「URL を開く」と組み合わせて **コントロールセンター／背面タップ／アクションボタン** から画面切替なしで直接遷移可能 |

> 他アプリへの切替や画面ロック後も長時間安定して動作させるため、iOS 設定で Reloc の位置情報権限を **「常に」** にしておくことを推奨します。

---

## ソースからビルド

### 必要環境

- macOS および Xcode
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）

純粋な Swift + Objective-C で構成されており、Rust や追加のブリッジライブラリは不要です。

### 1. MFi-v3 認証情報の準備

有効な MFi-v3 認証情報を用意し、以下のローカルパスへ配置します（`.gitignore` 指定済み、リポジトリへコミットしないでください）：

- `Reloc/Resources/MFi/certificate.p7b`
- `Reloc/Resources/MFi/identity.pk8`

### 2. 未署名 Release IPA のワンコマンドビルド（推奨）

ビルド時に MFi-v3 認証情報を自動検証して暗号化 Vault としてバイナリへ埋め込み（生の `.p7b`/`.pk8` は `.app`/`.ipa` に同梱しません）、Release 構成で全シンボル剥離と漏洩チェックを自動実行します：

```bash
./scripts/build_release.sh
```

認証情報検証、`xcodegen generate`、Release ビルド、漏洩・シンボル監査を一括実行し、バージョン付き `build/Reloc-v<Version>.ipa` を生成します（認証情報なしの CI ビルド検証のみ `ALLOW_EMPTY_MFI_VAULT=1 ./scripts/build_release.sh` を使用可能）。

### 3. Xcode で直接ビルド（任意）

```bash
xcodegen generate
open Reloc.xcodeproj
```

Xcode でご自身の署名を設定して直接インストールするか（`Debug` ビルドは認証情報なしでもコンパイル可能）、生成された `build/Reloc-v<Version>.ipa` を署名してインストールしてください。Bundle ID は `dev.reloc.ios`、表示名は `Reloc` です。

---

## よくある質問（FAQ）

<details>
<summary><strong>1. 開始または停止しても、システムの位置情報がすぐに切り替わらない／元に戻らない？</strong></summary>

位置情報が `locationd` に届いた後も、iOS のソース選別やキャッシュ戦略の影響を受けることがあります：

- **開始後に切り替わらない**：ホームの **「位置情報サービスをワンタップ更新（PiPガイド）」** をタップし、PiP の案内に従って iOS の「位置情報サービス」を 7 秒間オフにしてから再度オンにすると、即座にアクセサリ GPS ソースへ切り替わります。
- **停止後も前の位置に残る**：停止時に仮想アクセサリを解放して本体測位へ戻しますが、室内など GPS 信号が弱い環境で旧キャッシュが残る場合は、停止後の更新手順を実行してください。
</details>

<details>
<summary><strong>2. プロトコルログでハンドシェイク／ACK 成功と出ているのに、地図の位置が変わらない？</strong></summary>

iAP2 ハンドシェイクと NMEA ACK はデータがローカル仮想アクセサリへ送信されたことのみを示し、`locationd` がその座標を採用した保証ではありません。ホーム状態および **「診断」** タブの `CoreLocation` 実測値と `isProducedByAccessory` フラグを確認し、必要に応じて位置情報サービスの更新を行ってください。
</details>

<details>
<summary><strong>3. デフォルトの Apple マップで中国本土が「高徳地図（Amap）」表示になるのはなぜ？</strong></summary>

中国本土の測絵規制により、iOS ネイティブの `MapKit` は中国本土環境で自動的に Amap ベースマップを使用します。Amap 表記のない国際 WGS-84 地図を使いたい場合は、地図右側のレイヤーボタンまたは **「設定」** から **世界地図（Esri）/ OpenStreetMap / 衛星写真** に切り替えてください（すべて API キー不要）。
</details>

<details>
<summary><strong>4. ルートシミュレーションが動き出さない、途中で止まる、または元の位置に戻される？</strong></summary>

主に以下の2つのシステム仕様が原因です：

1. **始点ロック未完了**：システムがアクセサリソースへ切り替わる前に空走するのを防ぐため、Reloc は始点で高速 NMEA を送信し、`CoreLocation` が `isProducedByAccessory = true` かつ誤差 `< 25 m` を確認してから移動を開始します。ロック待ちのまま進まない場合は先に位置情報サービスの更新を行ってください。
2. **iOS の `CLNmeaScreener` 遠距離スクリーニング**：`locationd` は外部 NMEA と周辺の **Wi-Fi（約 15 km 閾値）** および **携帯基地局／LAC（約 1.4 km〜149 km 閾値）** を常時照合しています：
   - **15 km 以内の近距離ルート**：Wi-Fi・モバイル通信オンのまま滑らかに移動可能。
   - **15 km を超える遠距離ルート**：周辺 Wi-Fi や基地局との距離乖離が大きいと後続ポイントが `CLNmeaScreener` に拒否され、`@ClxADL` 推測航法で停止または実位置へ引き戻されます（その間 Reloc は自動で一時停止し再ロックを待機します）。

**対処法**：実位置から **15 km 超** の連続ルートでは、**[遠距離戻し防止プロキシルール](#遠距離戻し防止プロキシルール)**（Surge / Shadowrocket / Loon / Clash / Quantumult X で Apple `gs-loc` と AutoNavi `bluedot` の検証ドメインを `REJECT`、通信維持可）を有効にするか、**機内モード**をオンにし「設定 → Wi-Fi」で Wi-Fi を完全にオフにしてください（コントロールセンターでオフにしてもバックグラウンドスキャンは継続します）。
</details>

<details>
<summary><strong>5. 遠距離（都市間・海外）の位置が、更新しても反映されない？</strong></summary>

PiP ガイドの **7 秒カウントダウン** は近距離向けの目安であり、**遠距離では 7 秒にこだわらないでください**：

- 遠距離への座標切替時は、`locationd` が本体 GNSS・Wi-Fi・基地局の統合キャッシュをより長く保持するため、7 秒ですぐオンに戻すと古いキャッシュが残って外部座標が拒否されることがあります。
- **対処法**：位置が切り替わらない場合は、**もう一度「位置情報サービス」をオフにし、より長く（15〜30 秒、必要に応じて 45〜60 秒；設定から PiP タイマーを自動 7秒/18秒 や 15秒/30秒 に変更可）待ってから再度オンにしてください**。周辺ネットワークの干渉が続く場合は、**[遠距離戻し防止プロキシルール](#遠距離戻し防止プロキシルール)** を有効にするか、「設定 → Wi-Fi」で Wi-Fi を完全にオフ／機内モードにして試してください。
</details>

<details>
<summary><strong>6. バックグラウンドで無期限に動き続けられない（しばらくすると切れる）のはなぜ？</strong></summary>

Reloc の仮想アクセサリ通信路はアプリプロセス内で動作するため、非脱獄 iOS のバックグラウンド制御を受け、脱獄デーモンのように永久常駐はできません：

1. **メモリ回収（Jetsam）**：カメラ、大型ゲーム、動画編集など高メモリ消費アプリを前面で使うと、iOS がバックグラウンドの Reloc を終了させることがあり、その時点で仮想アクセサリが切断され実 GPS へ戻ります。
2. **位置情報権限とスリープ制御**：権限が **「常に」** でない場合や、**低電力モード**・長時間の画面ロックによるディープスリープ時は、RunningBoard / CoreLocation がバックグラウンド実行を停止することがあります。
3. **定期的なネットワーク再検証**：長時間放置中も `locationd` は定期的に Wi-Fi／基地局で再照合するため、遠距離座標は再ブロック・引き戻しを受けることがあります。

**安定稼働を延ばすコツ**：

- iOS 設定で Reloc の位置情報権限を **「常に」**、**「正確な位置情報」** をオンにする；
- 15 km 超の長時間稼働では **[遠距離戻し防止プロキシルール](#遠距離戻し防止プロキシルール)**（Apple `gs-loc` と AutoNavi `bluedot` 検証ドメインを遮断）を有効にする；
- **低電力モード**をオフにし、メモリ消費の大きいアプリへの切替を控える；
- 設定で **「微小ゆらぎ（±0.3m GPSドリフト）」** をオンにし、NMEA 送信間隔を **2.0〜3.0 秒** 程度に広げて CPU ウェイクアップと消費電力を抑える；
- もしシステムに終了されてしまった場合は、Reloc を再度開いてホームの **「再開」** をタップすれば直前の位置をワンタップで復帰できます。
</details>

<details>
<summary><strong>7. <code>gs-loc</code> プロキシルールを入れても、遠距離の固定位置で <code>dead_reckoning_screening_block</code> が出て戻ることがあるのはなぜ？</strong></summary>

ログの `dead_reckoning_screening_block` はモーションセンサー／ジャイロ検査**ではなく**、`CLNmeaScreener` が外部 NMEA を拒否した際に `locationd` の `@ClxADL` 推測航法が 10〜30 秒間惰性維持し、垂直精度が単調悪化（`>= 20 m`）して最終的に実位置へ戻る挙動を検出したログです。**固定位置でもルート移動でも、15 km を超えると同一のスクリーニングを通過します。**

プロキシルールで新規ネットワーク照会を止めても、遠距離では以下の3経路でオフライン検出される場合があります：

1. **端末内のローカルキャッシュ**：自宅や職場など普段滞在する場所の Wi-Fi BSSID・基地局／LAC タイルは `locationd` が端末内に永続キャッシュしており、オフラインでも一致します。
2. **システムデーモンのプロキシ回避**：`locationd` はシステムプロセスのため、プロキシアプリがシステム全体の通信を捕捉していないと直通する場合があります。
3. **本体デュアルバンド GNSS**：窓際や屋外ではネットワークなしでも本体の衛星測位が成立し、遠距離 NMEA と競合します。

**最も安定した運用方法**：

- **必ず「設定 → Wi-Fi」から Wi-Fi を完全にオフにする**（コントロールセンターでのオフは接続解除のみで、バックグラウンドスキャンが継続してスクリーニングを誘発します）；
- 最高安定性が必要な場合は、衛星信号が届きにくい室内で **機内モード + 設定から Wi-Fi 完全オフ** を併用してください。キャッシュが極端に頑固な場合は、「位置情報サービス」をオフにした状態で一度 iPhone を再起動し、起動後に Reloc を開始してから位置情報サービスをオンにすると改善します。
</details>

<details>
<summary><strong>8. IPA の署名・インポート時に破損や Bundle ID 不一致（<code>does not match "Reloc.i"</code> など）のエラーが出る？</strong></summary>

一部の iOS バージョンでは、**iOS 版 Safari** から GitHub Releases の `.ipa` を直接ダウンロードすると確率的にファイルが破損・途中切れすることがあり、AltStore / SideStore / LiveContainer 等の署名ツールでエラーになります。

- **対処法**：**AltStore Classic 公式内蔵のおすすめソース** からの直接インストールを推奨します。手動で取得する場合は iOS Safari を避け、**Chrome・PC ブラウザ・専用ダウンローダー** などで再取得し、ファイルサイズが正常であることを確認してから署名・インストールしてください。
</details>

<details>
<summary><strong>9. 「ワンタップ更新」が「位置情報サービス」ではなく設定トップ画面に飛ぶのはなぜ？自動オン／オフはできない？</strong></summary>

- **自動オン／オフ不可**：非脱獄 iOS のサンドボックス仕様上、サードパーティアプリからシステムの「位置情報サービス」スイッチを自動操作することは禁止されています。
- **サブ画面への直接遷移制限**：iOS のサンドボックス仕様により、サードパーティアプリから `App-Prefs:` / `prefs:` の非公開リンクを直接開けません（Reloc 個別の権限画面ではシステム全体のキャッシュを消去できません）。
- **ワンステップ直通の方法（2通り）**：
  1. **ポップアップなし直通（推奨・コントロールセンター／背面タップ／アクションボタン）**：2アクションのショートカット（Reloc「位置情報キャッシュを更新」＋標準「URL を開く」）をコントロールセンターや背面ダブルタップに割り当てると、隠しバナー経由で**ショートカットアプリ画面を表示せず（タスク一覧にも残さず）**直接「位置情報サービス」へ移動できます。
  2. **アプリ内ボタン直通**：「設定 → ショートカット → 「位置情報サービス」ワンタップ設定」で **`Reloc Location Services`**（「URL を開く」→ `prefs:root=Privacy&path=LOCATION`）を作成すると、アプリ内ボタンからもワンタップで移動できます（iOS 仕様上約 0.3 秒の遷移表示が入ります）。
</details>

<details>
<summary><strong>10. MFi-v3 認証情報はどこで入手できますか？最新版にペアリング画面がないのはなぜ？モバイルデータでも使えますか？</strong></summary>

- **一般ユーザーは準備不要**：**AltStore Classic 公式内蔵のおすすめソース** から直接インストールできるほか、GitHub Releases に署名してすぐ使えるコンパイル済み未署名 IPA を公開しています。MFi-v3 認証情報（`certificate.p7b` / `identity.pk8`）が別途必要なのはソースから自前ビルドする場合のみです（開発者は Apple へ申請可能）。
- **v1.0.3 以降ペアリング・VPN 不要**：オンデバイス仮想アクセサリ方式へ刷新されたため、下部タブは「位置情報 / 設定 / 診断」の3つのみとなり、**ペアリングファイル（`.plist` / `.rppairing`）・PC・LocalDevVPN・ループバック設定は一切不要**です。
- **4G/5G 単体対応**：Wi-Fi なしのモバイルデータ通信環境でもそのまま動作します。
</details>

<details>
<summary><strong>11. 画面上部の青い位置情報バー／Dynamic Island 表示を消す方法は？設定に「Appのバックグラウンド更新」がないのはなぜ？</strong></summary>

- **Dynamic Island／青バーの非表示**：先に iOS の **「設定 → プライバシーとセキュリティ → 位置情報サービス → Reloc」** で権限を **「常に」** に変更してから、Reloc 内の **「設定 → Dynamic Island 位置表示」** をオフにしてください（「このAppの使用中」のままだと iOS の仕様で青バーを消せません）。
- **「Appのバックグラウンド更新」がないのは正常**：Reloc はネイティブの **バックグラウンド位置情報モード（`UIBackgroundModes: location`）** で動作するため Background App Refresh を使用しません。位置情報権限を **「常に」** にするだけで十分です。
</details>

<details>
<summary><strong>12. LiveContainer 環境や「Reloc に共有」から GPX / JSON バックアップをインポートしても反応がない？</strong></summary>

- 最新版では SwiftUI `.fileImporter` をネイティブ UIKit `UIDocumentPickerViewController`（コピーモード）へ全面置換し、`LSSupportsOpeningDocumentsInPlace = false` にして `.gpx` / `.xml` / `.json` を登録、さらに拡張子とファイル先頭内容による自動判別に対応しました。アプリ内選択でも、「ファイル」・WeChat・AirDrop からの共有でも自動的にサンドボックスへコピーしてインポートし、GPX はそのまま地図タブへ切り替わります。
- 旧バージョンや LiveContainer でファイルがグレーアウトしたり無反応だった場合は最新版 IPA へ更新してください。また、新しい GPX ルートを読み込む前に実行中のルートセッションを停止してください。
</details>

<details>
<summary><strong>13. iOS 15 や脱獄／TrollStore 端末には対応していますか？</strong></summary>

Reloc の最低要件は **iOS / iPadOS 16.0+** です。必要なシステム API や SwiftUI / AppIntents 機能が存在しないため iOS 15 には対応していません（iOS 15 脱獄・TrollStore 環境では専用のシステムレベル位置偽装ツールをご利用ください）。
</details>

<details>
<summary><strong>14. 一部の特定アプリで使えない場合や、起票した Issue が未対応のままクローズされるのはなぜ？</strong></summary>

Reloc は外部アクセサリ位置情報プロトコル研究・開発デバッグ・通常のテスト用途専用です。**打刻用途や不正検知／規約チェックの回避、その他関連規定や対象サービスの利用規約に反する用途への個別対応・サポートは一切行っておらず、関連する質問や Issue は未対応のままクローズします。** また、本プロジェクトは現在更新およびメンテナンスを終了しているため、新規の Issue 対応や技術サポートは行っておりません。ご不明な点は本 README および上記のよくある質問を参照のうえ各自でご確認ください。
</details>

---

## 免責事項とライセンス

> **免責事項**：本プロジェクトは、外部アクセサリ位置情報通信プロトコルの研究、アプリ開発のデバッグおよび自動テストのみを目的としています。利用者は居住地域の法令および対象サービスの利用規約を厳守するものとし、本ソフトウェアの不正利用によって生じた一切の結果について利用者が全責任を負います。

本プロジェクトは **MIT + NO CLAUDE License (`MITNC-1.0`、SPDX: `LicenseRef-MITNC-1.0`)** に基づき公開されています。全文は [LICENSE](./LICENSE) を参照してください。Anthropic, PBC およびその関連会社・システム（ライセンス第2条の除外対象）を除くすべての利用者に対し MIT 準拠の寛容な利用権を許諾しますが、再配布や派生作品にも同除外条項が継承されます。
