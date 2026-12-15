# gcp-worker-launcher

GCP Worker の VM を作る・消すだけの workflow。秘密は置いていません。

- GitHub Actions から鍵なし（Workload Identity Federation / OIDC）で Google Cloud に入り、VM を 1 台作る・消すだけ
- VM の設定は workflow に直書き。`worker-vm.yml` の入力は `create` / `delete` の 2 択だけ（`compute-job.yml` は形を確かめた入力だけ受け付ける）
- `main` は Ruleset で保護（直接 push・force push・削除を拒否）

## ファイル

| ファイル | 中身 |
|---|---|
| `setup-gcp.sh` | Cloud Shell で 1 回流す。GCP 側の部品（WI プール・プロバイダ・起動専用 SA・カスタムロール）を作り、読み返して合否を表示する。何度流しても壊れない。VM は作らない |
| `teardown-gcp.sh` | 仕組みをやめるときに部品を全部消す（`DELETE` と打つまで何もしない） |

## 使い方（Cloud Shell）

```bash
[ -d ~/gcp-worker-launcher ] || git clone -q https://github.com/SHOW-17/gcp-worker-launcher.git ~/gcp-worker-launcher; cd ~/gcp-worker-launcher && git fetch -q origin && git checkout -q origin/main && bash setup-gcp.sh
```

プロジェクト ID は引数で渡せる（`bash setup-gcp.sh <PROJECT_ID>`）。省くと `gcloud config get-value project` を使う。

## 計算用（`compute/`・`compute-job.yml`）

Worker VM とは別のプール・SA・ロールを使う、計算だけの VM の workflow と準備。秘密は置いていません（`lightsail-jwks.json` と `docs/lightsail/` は公開鍵と、その発行元の公開情報）。

| ファイル | 中身 |
|---|---|
| `compute/c1.sh` | Cloud Shell の 1 行から呼ぶ。下見 → 予算の通知 → `setup-compute.sh` → 読み返し。質問はしない。VM は作らない |
| `compute/setup-compute.sh` | 計算用の部品を作り、読み返す |
| `compute/vm_startup.sh`・`vm_runner.py` | 計算用 VM の中で動く物。種類は `pytest`・`shots`・`run`。cmd.json に `"repo": true` の写し（自社リポ）は、Node 24 を nodejs.org の公式の tar.xz から SHASUMS256.txt と照合して入れ、決め打ちの手順（npm ci → npm run <script>・build → serve → 撮影・pytest）だけを流す。流すユーザーには依存の取得のため外向き通信を許すが、metadata（169.254.0.0/16・fd20:ce::254・fe80::/10）は塞ぐ。それ以外の写しは今までどおり 127.0.0.1 だけ |
| `compute/lightsail-jwks.json` | 計算用の部品を使う側（Lightsail）の公開鍵 1 本。Workload Identity の入口に直接登録する（サービスアカウントの鍵は作らない） |
| `docs/lightsail/`・`docs/.nojekyll` | 同じ公開鍵の発行元の情報（`.well-known/openid-configuration`・`jwks.json`）。GitHub Pages（main の `/docs`）を有効にしたときだけ配られる。今は無効 |

予算は**通知だけ**で、課金を止める機能ではありません。同じ予算があれば作りません。予算は、このプロジェクトに付いている請求先にだけ、このプロジェクトだけを対象に作ります（請求先がいくつあっても選びません）。プロジェクトが想定と違うとき・付いている請求先が無い／閉じている／見えない／円でない／課金が無効／途中で変わったときは止まります。
