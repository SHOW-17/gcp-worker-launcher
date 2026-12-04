#!/usr/bin/env bash
# 【案・未実行】C1: 計算用の部品を作り、読み返して合否を出す。Cloud Shell で SHOW が流す。何度流しても壊れない。
#   bash compute/setup-compute.sh [PROJECT_ID] [-y] [--check]   （--check は、起動用 SA に想定外の権限が残っていないか見るだけ）
# 既存の Worker VM 用の部品（github-launcher・vm-launcher・vmLauncher）には触れない。別のプール・別の SA・別のロールを作る。
# VM は作らない。秘密鍵はこの画面に出ない（Lightsail で作った鍵の「公開の証明書」lightsail-cert.pem だけを登録する）。
set -uo pipefail

GH_REPO="SHOW-17/gcp-worker-launcher"
OWNER_ID_EXPECTED="220997719"
WORKFLOW_FILE=".github/workflows/compute-job.yml"
POOL="github-compute"
PROVIDER="compute-main"
LAUNCHER="compute-launcher"     # Actions だけが使う（VM を作る・消す）
RUNTIME="compute-runtime"       # VM だけが使う（in/ を読む・out/ に新しく置く）
CLIENT="compute-client"         # Lightsail だけが使う（in/ に新しく置く・out/ を読む・両方消す）
LOCATION="us-central1"
CERT="$(cd "$(dirname "$0")" && pwd)/lightsail-cert.pem"
LAUNCH_PERMS="compute.instances.create,compute.instances.delete,compute.instances.get,compute.instances.setLabels,compute.instances.setMetadata,compute.instances.setServiceAccount,compute.disks.create,compute.disks.delete"   # VM とディスク（条件付き）
COMMON_PERMS="compute.instances.list,compute.subnetworks.use,compute.subnetworks.useExternalIp,compute.zoneOperations.get"   # 名前で絞れない物（条件なし）

say() { printf '\n== %s\n' "$*"; }
die() { printf '\n[中止] %s\n' "$*" >&2; exit 1; }
retry() { local i; for i in 1 2 3 4 5 6; do "$@" >/dev/null && return 0; sleep "${RETRY_SLEEP:-10}"; done; return 1; }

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
[ "$CHECK" -eq 0 ] || exit 0
[ -s "$CERT" ] || die "lightsail-cert.pem が無い（先に Lightsail で make_key.py を流す）"
grep -q 'PRIVATE KEY' "$CERT" && die "lightsail-cert.pem に秘密鍵が入っている。登録しない"
echo "プロジェクト ${PROJECT_ID} に、バケット ${BUCKET}・SA 3 つ・カスタムロール 6 つ・プール ${POOL} を作る"
if [ "$YES" -ne 1 ]; then printf 'よければ Enter、やめるなら Ctrl+C: '; read -r _ </dev/tty || die "確認を読めなかった"; fi

GH_JSON=$(curl -fsS "https://api.github.com/repos/${GH_REPO}") || die "GitHub を読めない"
REPO_ID=$(printf '%s' "$GH_JSON" | jq -r .id)
[ "$(printf '%s' "$GH_JSON" | jq -r .owner.id)" = "$OWNER_ID_EXPECTED" ] || die "持ち主の数値 ID が想定と違う"
case "$REPO_ID" in ''|*[!0-9]*) die "リポの数値 ID が取れない" ;; esac

G() { gcloud --project="$PROJECT_ID" "$@"; }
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
G $W describe "$POOL" --location=global >/dev/null 2>&1 || G $W create "$POOL" --location=global || die "プール"
G $W undelete "$POOL" --location=global >/dev/null 2>&1 || true
verb=create-oidc; G $W providers describe "$PROVIDER" --location=global --workload-identity-pool="$POOL" >/dev/null 2>&1 && verb=update-oidc
G $W providers "$verb" "$PROVIDER" --location=global --workload-identity-pool="$POOL" --issuer-uri="https://token.actions.githubusercontent.com" \
  --attribute-mapping="$MAPPING" --attribute-condition="$CONDITION" || die "プロバイダ"
PRINCIPAL="principalSet://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL}/attribute.repository_id/${REPO_ID}"
retry gcloud --project="$PROJECT_ID" iam service-accounts add-iam-policy-binding "$(sa "$LAUNCHER")" --role=roles/iam.workloadIdentityUser --member="$PRINCIPAL" || die "紐づけ"

say "(6) Lightsail の鍵（公開の証明書だけ登録。既に 1 本あれば登録しない）"
count() { # 行数。読めなければ数に見えない文字を返して失敗する（「0 本」と読まない）
  local out; out=$("$@" 2>/dev/null) || { echo 取得失敗; return 1; }
  if [ -z "$out" ]; then echo 0; else printf '%s\n' "$out" | grep -c .; fi
}
keys() { count gcloud --project="$PROJECT_ID" iam service-accounts keys list --iam-account="$(sa "$1")" --managed-by=user --format='value(name)'; }
have=$(keys "$CLIENT") || die "鍵の一覧を読めない"
if [ "$have" -ge 1 ]; then echo "あるので飛ばす"; else G iam service-accounts keys upload "$CERT" --iam-account="$(sa "$CLIENT")" || die "鍵の登録"; fi

say "読み返し"
fails=0
ck() { if [ "$2" = "$3" ]; then echo "  [合格] $1"; else echo "  [不合格] $1（期待 $3 / 実際 ${2:-無し}）"; fails=$((fails+1)); fi; }
B=$(G storage buckets describe "gs://${BUCKET}" --raw --format=json 2>/dev/null || echo '{}')
ck K1-公開しない "$(jq -r '.iamConfiguration.publicAccessPrevention // ""' <<<"$B")" enforced
ck K1b-個別のACLを使わない "$(jq -r '.iamConfiguration.uniformBucketLevelAccess.enabled // false | tostring' <<<"$B")" true
ck K2-3日で消す "$(jq -r '[.lifecycle.rule[]? | select(.action.type=="Delete") | .condition.age] | join(",")' <<<"$B")" 3
ck K3-soft_delete "$(jq -r '.softDeletePolicy.retentionDurationSeconds // "0"' <<<"$B")" 0
ck K4-保持とバージョン "$(jq -r '(.retentionPolicy != null or (.versioning.enabled // false)) | tostring' <<<"$B")" false
ck K5-Lightsailの鍵1本 "$(keys "$CLIENT")" 1
ck K6-他のSAの鍵0本 "$(keys "$LAUNCHER")$(keys "$RUNTIME")" 00
ck K7-GitHubの条件 "$(G $W providers describe "$PROVIDER" --location=global --workload-identity-pool="$POOL" --format='value(attributeCondition)' 2>/dev/null)" "$CONDITION"
P=$(G storage buckets get-iam-policy "gs://${BUCKET}" --format=json 2>/dev/null || echo '{}')
ck K8-バケットの権限は6本 "$(jq -r '[.bindings[]? | select(any(.members[]; startswith("serviceAccount:compute-"))) | .members[]] | length' <<<"$P")" 6
ck K9-全員公開なし "$(jq -r '[.bindings[]?.members[] | select(. == "allUsers" or . == "allAuthenticatedUsers")] | length' <<<"$P")" 0
for n in "$RUNTIME" "$CLIENT"; do
  ck "K10-${n}にプロジェクトの権限なし" "$(count gcloud projects get-iam-policy "$PROJECT_ID" --flatten='bindings[].members' --filter="bindings.members:serviceAccount:$(sa "$n")" --format='value(bindings.role)')" 0
done

say "予算の通知（通知は課金を止めない。失敗しても画面で作れる）"
ACC=$(gcloud billing projects describe "$PROJECT_ID" --format='value(billingAccountName)' 2>/dev/null | sed 's#.*/##')
echo "  画面: https://console.cloud.google.com/billing/${ACC}/budgets → 予算を作成 → 1,000 円・50%/90%/100%"
echo
[ "$fails" -eq 0 ] && echo "■ 合格。bucket=${BUCKET} project_number=${PROJECT_NUMBER}" || echo "■ 不合格 ${fails} 件。出力を全部 PM に渡す"
[ "$fails" -eq 0 ]
