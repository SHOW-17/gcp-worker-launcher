#!/usr/bin/env bash
# 【案・未実行】C1: 計算用の部品を作り、読み返して合否を出す。Cloud Shell で SHOW が流す。何度流しても壊れない。
#   bash compute/setup-compute.sh [PROJECT_ID] [-y] [--check]   （--check は、起動用 SA に想定外の権限が残っていないか見るだけ）
# 既存の Worker VM 用の部品（github-launcher・vm-launcher・vmLauncher）には触れない。別のプール・別の SA・別のロールを作る。
# VM は作らない。SA の鍵は作らない・登録しない（組織ポリシー iam.disableServiceAccountKeyUpload を守る）。
# Lightsail は自分の鍵で短命の JWT を署名し、STS で交換して compute-client を借りる。登録するのは公開鍵（lightsail-jwks.json）だけ。
set -uo pipefail

GH_REPO="SHOW-17/gcp-worker-launcher"
OWNER_ID_EXPECTED="220997719"
WORKFLOW_FILE=".github/workflows/compute-job.yml"
POOL="github-compute"
PROVIDER="compute-main"
LAUNCHER="compute-launcher"     # Actions だけが使う（VM を作る・消す）
RUNTIME="compute-runtime"       # VM だけが使う（in/ を読む・out/ に新しく置く）
CLIENT="compute-client"         # Lightsail だけが使う（in/ に新しく置く・out/ を読む・両方消す）
LPOOL="lightsail-compute"       # Lightsail 用のプール（GitHub 用の github-compute とは分ける）
LPROVIDER="lightsail-main"
ISSUER="https://show-17.github.io/gcp-worker-launcher/lightsail"   # JWT の iss。公開鍵は入口に直接登録するので、この URL からは取りに行かない想定（未確認）。要ると分かったら Pages（main の /docs）を有効にすると docs/lightsail/ が配られる
LSUB="hq-lightsail-compute"      # JWT の sub。これ以外は入口で断る
LOCATION="us-central1"
JWKS="$(cd "$(dirname "$0")" && pwd)/lightsail-jwks.json"
LAUNCH_PERMS="compute.instances.create,compute.instances.delete,compute.instances.get,compute.instances.setLabels,compute.instances.setMetadata,compute.instances.setServiceAccount,compute.disks.create,compute.disks.delete"   # VM とディスク（条件付き）
COMMON_PERMS="compute.instances.list,compute.subnetworks.use,compute.subnetworks.useExternalIp,compute.zoneOperations.get"   # 名前で絞れない物（条件なし）

say() { printf '\n== %s\n' "$*"; }
ERRLOG=$(mktemp); trap 'rm -f "$ERRLOG"' EXIT   # この実行の gcloud のエラーだけを残す（組織ポリシーで断られたかを見分ける）
die() {   # 組織ポリシーで断られていたら、そう書く（流し直しても通らない。c1.sh はこの語を見て自動の流し直しをしない）
  local c; c=$(grep -ohE 'constraints/[A-Za-z0-9._]+' "$ERRLOG" 2>/dev/null | head -1)
  if [ -n "$c" ]; then printf '\n[中止] %s — 組織ポリシー（%s）で断られた。流し直しても通らない\n' "$*" "$c" >&2; else printf '\n[中止] %s\n' "$*" >&2; fi
  exit 1
}
E() { local f rc; f=$(mktemp); "$@" 2>"$f"; rc=$?; cat "$f" >&2; cat "$f" >>"$ERRLOG"; rm -f "$f"; return "$rc"; }
retry() { local i; for i in 1 2 3 4 5 6; do E "$@" >/dev/null && return 0; sleep "${RETRY_SLEEP:-10}"; done; return 1; }

PROJECT_ID=""; YES=0; CHECK=0
for a in "$@"; do case "$a" in -y|--yes) YES=1 ;; --check) CHECK=1 ;; -*) die "知らないオプション: $a" ;; *) PROJECT_ID="$a" ;; esac; done
[ -n "$PROJECT_ID" ] || PROJECT_ID=$(gcloud config get-value project 2>/dev/null || true)
[ -n "$PROJECT_ID" ] || die "PROJECT_ID を渡す"
PROJECT_NUMBER=$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)' 2>/dev/null) || die "プロジェクトを読めない"
BUCKET="${PROJECT_ID}-compute-io"
# VM とディスクへの操作は、名前が gcp-compute- で始まる物だけ（既存の Worker VM には届かない）
Z="projects/${PROJECT_ID}/zones/us-central1-a"; COND=$(mktemp)
jq -n --arg e "(resource.type == 'compute.googleapis.com/Instance' && resource.name.startsWith('$Z/instances/gcp-compute-')) || (resource.type == 'compute.googleapis.com/Disk' && resource.name.startsWith('$Z/disks/gcp-compute-'))" \
  '{title: "compute-only", expression: $e}' > "$COND" || die "条件"
# 何も書く前に: 起動用 SA の付与が、これから付ける 2 本（の一部）以外なら止める。条件の無い古い付与は、条件付きを足しても残って効くため
gcloud projects get-iam-policy "$PROJECT_ID" --format=json 2>/dev/null | jq -e --slurpfile c "$COND" \
  --arg m "serviceAccount:${LAUNCHER}@${PROJECT_ID}.iam.gserviceaccount.com" --arg r "projects/${PROJECT_ID}/roles/" \
  '(type == "object" and (.bindings | type) == "array") and ([.bindings[] | select(any(.members[]?; . == $m))]
    | all(.[]; (.role == $r + "computeLauncher" and .condition == $c[0]) or (.role == $r + "computeCommon" and .condition == null)))' >/dev/null \
  || die "起動用 SA に直接付いた想定外の権限が残っているか、権限を読めない。何も変えていない"
# 何も書く前に: 入口の発行元を絞る組織ポリシーが、Lightsail の発行元を拒まないか（拒むなら流し直しても通らない）
NOT_ISSUER='map(sub("^is:"; "")) | index($u) == null'
pol=$(gcloud resource-manager org-policies describe iam.workloadIdentityPoolProviders --project="$PROJECT_ID" --effective --format=json 2>/dev/null) \
  || die "組織ポリシー（iam.workloadIdentityPoolProviders）を読めない。何も変えていない"
jq -e --arg u "$ISSUER" "(.listPolicy // {}) as \$l | (\$l.allValues // \"\") != \"DENY\" and (((\$l.allowedValues // []) | length) == 0 or (\$l.allowedValues | $NOT_ISSUER | not)) and ((\$l.deniedValues // []) | $NOT_ISSUER)" <<<"$pol" >/dev/null \
  || die "組織ポリシー iam.workloadIdentityPoolProviders が Lightsail の発行元を許していない（流し直しても通らない）。何も変えていない"
if pol=$(gcloud org-policies describe iam.managed.workloadIdentityPoolProviders --project="$PROJECT_ID" --effective --format=json 2>/dev/null); then
  # 条件付きのルール（タグ等で効く範囲を絞った物）はここでは評価できない。確定で拒むのは条件の無いルールだけ
  jq -e '[.spec.rules[]? | select(.condition != null)] | length > 0' <<<"$pol" >/dev/null 2>&1 \
    && echo "（組織ポリシー iam.managed.workloadIdentityPoolProviders に条件付きのルールがある。条件は未確認のまま進み、入口を作るときに断られたらそこで止まる）"
  jq -e --arg u "$ISSUER" "[.spec.rules[]? | select(.condition == null) | select(.denyAll == true or (((.values.allowedValues // []) | length) > 0 and (.values.allowedValues | $NOT_ISSUER)) or ((.values.deniedValues // []) | $NOT_ISSUER | not))] | length == 0" <<<"$pol" >/dev/null \
    || die "組織ポリシー iam.managed.workloadIdentityPoolProviders が Lightsail の発行元を許していない（流し直しても通らない）。何も変えていない"
else echo "（組織ポリシー iam.managed.workloadIdentityPoolProviders は読めなかった。未確認のまま進み、入口を作るときに断られたらそこで止まる）"; fi
[ "$CHECK" -eq 0 ] || exit 0
# 公開鍵は 1 本・RSA・秘密の部分（d p q dp dq qi）が無いことを確かめてから使う
jq -e '(.keys | length) == 1 and (.keys[0] | .kty == "RSA" and .alg == "RS256" and (.kid | type) == "string" and (.n | type) == "string" and ([keys[] | select(. == "d" or . == "p" or . == "q" or . == "dp" or . == "dq" or . == "qi" or . == "oth")] | length) == 0)' "$JWKS" >/dev/null 2>&1 \
  && ! grep -q 'PRIVATE KEY' "$JWKS" || die "lightsail-jwks.json が無いか、形が違うか、秘密の部分が入っている。登録しない"
echo "プロジェクト ${PROJECT_ID} に、バケット ${BUCKET}・SA 3 つ・カスタムロール 6 つ・プール ${POOL} と ${LPOOL} を作る"
if [ "$YES" -ne 1 ]; then printf 'よければ Enter、やめるなら Ctrl+C: '; read -r _ </dev/tty || die "確認を読めなかった"; fi

GH_JSON=$(if [ -n "${GH_JSON_FILE:-}" ]; then cat "$GH_JSON_FILE"; else curl -fsS --retry 3 "https://api.github.com/repos/${GH_REPO}"; fi) || die "GitHub を読めない"
REPO_ID=$(printf '%s' "$GH_JSON" | jq -r .id)
[ "$(printf '%s' "$GH_JSON" | jq -r .owner.id)" = "$OWNER_ID_EXPECTED" ] || die "持ち主の数値 ID が想定と違う"
case "$REPO_ID" in ''|*[!0-9]*) die "リポの数値 ID が取れない" ;; esac

G() { E gcloud --project="$PROJECT_ID" "$@"; }
sa() { printf '%s@%s.iam.gserviceaccount.com' "$1" "$PROJECT_ID"; }

say "(1) API"
G services enable iam.googleapis.com iamcredentials.googleapis.com sts.googleapis.com compute.googleapis.com storage.googleapis.com || die "API"

say "(2) バケット（公開しない・3 日で消える・復元用の保管なし）"
G storage buckets describe "gs://${BUCKET}" >/dev/null 2>&1 || \
  G storage buckets create "gs://${BUCKET}" --location="$LOCATION" --uniform-bucket-level-access --public-access-prevention --soft-delete-duration=0 || die "バケット"
LC=$(mktemp); printf '{"rule":[{"action":{"type":"Delete"},"condition":{"age":3}}]}' > "$LC"
G storage buckets update "gs://${BUCKET}" --lifecycle-file="$LC" --clear-soft-delete --no-versioning \
  --uniform-bucket-level-access --public-access-prevention || die "バケットの設定"

say "(3) SA とロール"
for n in "$LAUNCHER" "$RUNTIME" "$CLIENT"; do
  G iam service-accounts describe "$(sa "$n")" >/dev/null 2>&1 || G iam service-accounts create "$n" || die "SA $n"
done
role() { # $1=ID $2=権限（決めた物ちょうどに揃える）
  if G iam roles describe "$1" >/dev/null 2>&1; then
    G iam roles undelete "$1" >/dev/null 2>&1 || true
    G iam roles update "$1" --permissions="$2" --quiet >/dev/null
  else G iam roles create "$1" --title="$1" --stage=GA --permissions="$2" >/dev/null; fi || die "ロール $1"
}
role computeLauncher "$LAUNCH_PERMS"
role computeCommon "$COMMON_PERMS"
role computeRead  "storage.objects.get"
role computeWrite "storage.objects.create"
role computeSweep "storage.objects.delete"
role computeNames "storage.objects.list"   # 無い物を読んだときに 403 でなく 404 を返してもらうため（名前は Job ID だけ）

say "(4) 権限（場所ごと）"
bind() { # $1=SA $2=ロール $3=in|out|both
  local base="projects/_/buckets/${BUCKET}/objects/" expr
  case "$3" in both) expr="resource.name.startsWith('${base}in/') || resource.name.startsWith('${base}out/')" ;; *) expr="resource.name.startsWith('${base}$3/')" ;; esac
  retry gcloud --project="$PROJECT_ID" storage buckets add-iam-policy-binding "gs://${BUCKET}" --member="serviceAccount:$(sa "$1")" \
    --role="projects/${PROJECT_ID}/roles/$2" --condition="title=$2-$3,expression=${expr}" || die "権限 $1 $2"
}
bind "$RUNTIME" computeRead in
bind "$RUNTIME" computeWrite out
bind "$CLIENT" computeWrite in
bind "$CLIENT" computeRead out
bind "$CLIENT" computeSweep both
retry gcloud --project="$PROJECT_ID" storage buckets add-iam-policy-binding "gs://${BUCKET}" --member="serviceAccount:$(sa "$CLIENT")" \
  --role="projects/${PROJECT_ID}/roles/computeNames" --condition=None || die "権限 一覧"
retry gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:$(sa "$LAUNCHER")" \
  --role="projects/${PROJECT_ID}/roles/computeLauncher" --condition-from-file="$COND" || die "権限 起動"
retry gcloud projects add-iam-policy-binding "$PROJECT_ID" --member="serviceAccount:$(sa "$LAUNCHER")" \
  --role="projects/${PROJECT_ID}/roles/computeCommon" --condition=None || die "権限 一覧など"
retry gcloud --project="$PROJECT_ID" iam service-accounts add-iam-policy-binding "$(sa "$RUNTIME")" \
  --member="serviceAccount:$(sa "$LAUNCHER")" --role=roles/iam.serviceAccountUser || die "権限 actAs"

say "(5) GitHub（起動用リポの main の compute-job.yml だけ）"
MAPPING="google.subject=assertion.sub,attribute.repository_id=assertion.repository_id"
CONDITION="assertion.repository_owner_id=='${OWNER_ID_EXPECTED}' && assertion.repository_id=='${REPO_ID}' && assertion.repository=='${GH_REPO}' && assertion.ref=='refs/heads/main' && assertion.event_name=='workflow_dispatch' && assertion.workflow_ref=='${GH_REPO}/${WORKFLOW_FILE}@refs/heads/main'"
W="iam workload-identity-pools"
# 入口が既にあれば update-oidc（流し直しで「既にある」にしない）。消した直後（30 日は同じ名前で作れない）なら戻してから update-oidc
prov() {
  local st; verb=create-oidc
  st=$(G $W providers describe "$2" --location=global --workload-identity-pool="$1" --format='value(state)' 2>/dev/null) || return 0
  verb=update-oidc
  [ "$st" != DELETED ] || G $W providers undelete "$2" --location=global --workload-identity-pool="$1" >/dev/null || die "入口 $2 を戻せない"
}
G $W describe "$POOL" --location=global >/dev/null 2>&1 || G $W create "$POOL" --location=global || die "プール"
G $W undelete "$POOL" --location=global >/dev/null 2>&1 || true
prov "$POOL" "$PROVIDER"
G $W providers "$verb" "$PROVIDER" --location=global --workload-identity-pool="$POOL" --issuer-uri="https://token.actions.githubusercontent.com" \
  --attribute-mapping="$MAPPING" --attribute-condition="$CONDITION" || die "プロバイダ"
PRINCIPAL="principalSet://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL}/attribute.repository_id/${REPO_ID}"
retry gcloud --project="$PROJECT_ID" iam service-accounts add-iam-policy-binding "$(sa "$LAUNCHER")" --role=roles/iam.workloadIdentityUser --member="$PRINCIPAL" || die "紐づけ"

say "(6) Lightsail の入口（公開鍵だけを入口に登録。SA の鍵は作らない）"
G $W describe "$LPOOL" --location=global >/dev/null 2>&1 || G $W create "$LPOOL" --location=global || die "プール（Lightsail）"
G $W undelete "$LPOOL" --location=global >/dev/null 2>&1 || true
prov "$LPOOL" "$LPROVIDER"
G $W providers "$verb" "$LPROVIDER" --location=global --workload-identity-pool="$LPOOL" --issuer-uri="$ISSUER" --jwk-json-path="$JWKS" \
  --attribute-mapping="google.subject=assertion.sub" --attribute-condition="assertion.sub=='${LSUB}'" || die "入口（Lightsail）"
LPRINCIPAL="principal://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${LPOOL}/subject/${LSUB}"
retry gcloud --project="$PROJECT_ID" iam service-accounts add-iam-policy-binding "$(sa "$CLIENT")" --role=roles/iam.workloadIdentityUser --member="$LPRINCIPAL" || die "紐づけ（Lightsail）"

say "読み返し"
count() { # 行数。読めなければ数に見えない文字を返して失敗する（「0 本」と読まない）
  local out; out=$("$@" 2>/dev/null) || { echo 取得失敗; return 1; }
  if [ -z "$out" ]; then echo 0; else printf '%s\n' "$out" | grep -c .; fi
}
keys() { count gcloud --project="$PROJECT_ID" iam service-accounts keys list --iam-account="$(sa "$1")" --managed-by=user --format='value(name)'; }
fails=0
ck() { if [ "$2" = "$3" ]; then echo "  [合格] $1"; else echo "  [不合格] $1（期待 $3 / 実際 ${2:-無し}）"; fails=$((fails+1)); fi; }
B=$(G storage buckets describe "gs://${BUCKET}" --raw --format=json 2>/dev/null || echo '{}')
ck K1-公開しない "$(jq -r '.iamConfiguration.publicAccessPrevention // ""' <<<"$B")" enforced
ck K1b-個別のACLを使わない "$(jq -r '.iamConfiguration.uniformBucketLevelAccess.enabled // false | tostring' <<<"$B")" true
ck K2-3日で消す "$(jq -r '[.lifecycle.rule[]? | select(.action.type=="Delete") | .condition.age] | join(",")' <<<"$B")" 3
ck K3-soft_delete "$(jq -r '.softDeletePolicy.retentionDurationSeconds // "0"' <<<"$B")" 0
ck K4-保持とバージョン "$(jq -r '(.retentionPolicy != null or (.versioning.enabled // false)) | tostring' <<<"$B")" false
ck K5-送る用SAの鍵0本 "$(keys "$CLIENT")" 0
LP=$(G $W providers describe "$LPROVIDER" --location=global --workload-identity-pool="$LPOOL" --format=json 2>/dev/null || echo '{}')
ck K5b-Lightsailの入口 "$(jq -r --slurpfile k "$JWKS" '[.state, .oidc.issuerUri, .attributeCondition, ((.oidc.jwksJson // "{}") | fromjson | .keys | map({kid, n, e})) == ($k[0].keys | map({kid, n, e}))] | map(tostring) | join("|")' <<<"$LP" 2>/dev/null)" "ACTIVE|${ISSUER}|assertion.sub=='${LSUB}'|true"
ck K6-他のSAの鍵0本 "$(keys "$LAUNCHER")$(keys "$RUNTIME")" 00
ck K7-GitHubの条件 "$(G $W providers describe "$PROVIDER" --location=global --workload-identity-pool="$POOL" --format='value(attributeCondition)' 2>/dev/null)" "$CONDITION"
P=$(G storage buckets get-iam-policy "gs://${BUCKET}" --format=json 2>/dev/null || echo '{}')
ck K8-バケットの権限は6本 "$(jq -r '[.bindings[]? | select(any(.members[]; startswith("serviceAccount:compute-"))) | .members[]] | length' <<<"$P")" 6
ck K9-全員公開なし "$(jq -r '[.bindings[]?.members[] | select(. == "allUsers" or . == "allAuthenticatedUsers")] | length' <<<"$P")" 0
for n in "$RUNTIME" "$CLIENT"; do
  ck "K10-${n}にプロジェクトの権限なし" "$(count gcloud projects get-iam-policy "$PROJECT_ID" --flatten='bindings[].members' --filter="bindings.members:serviceAccount:$(sa "$n")" --format='value(bindings.role)')" 0
done

echo
[ "$fails" -eq 0 ] && echo "■ 合格。bucket=${BUCKET} project_number=${PROJECT_NUMBER}" || echo "■ 不合格 ${fails} 件。出力を全部 PM に渡す"
[ "$fails" -eq 0 ]
