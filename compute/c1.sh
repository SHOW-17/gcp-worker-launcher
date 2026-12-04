#!/usr/bin/env bash
# C1 の 1 行から呼ばれる。下見 → 予算の通知 → setup-compute.sh → 読み返しを非公開のバケットに置く。
# 質問はしない。何度流してもよい。VM は作らない。予算は通知だけで、課金を止める機能ではない。
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
PROJECT_ID="hq-worker"; PROJECT_NUMBER="176582849341"   # workflow に公開済みの値。違えば何もしない
BUDGET="compute-monthly-1000jpy"; YEN=1000
BUCKET="${PROJECT_ID}-compute-io"
BAPI="billingbudgets.googleapis.com"; CAPI="cloudbilling.googleapis.com"
export CLOUDSDK_CORE_PROJECT="$PROJECT_ID" CLOUDSDK_CORE_DISABLE_PROMPTS=1 CLOUDSDK_CORE_DISABLE_FILE_LOGGING=1 CLOUDSDK_CORE_SHOULD_PROMPT_TO_ENABLE_API=false
WAIT="${RETRY_SLEEP:-10}"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
ALLOW_CAPI=0   # 1 にすると、請求先を読むための API（Cloud Billing）だけは請求先の確認より前に有効にしてよい（持ち主の了承後だけ）
REPO_ID="1473837824"   # 起動用リポの数値 ID（公開値）

say() { printf '\n== %s\n' "$*"; }
scrub() { sed -u -E 's/[0-9A-Fa-f]{6}-[0-9A-Fa-f]{6}-[0-9A-Fa-f]{6}/[請求先]/g; s/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+/[アカウント]/g'; }   # 請求先の番号とメールを画面に出さない
die() { printf '\n[中止] %s\n' "$*" >&2; exit 1; }
retry() { local i; for i in 1 2 3 4 5 6; do "$@" && return 0; sleep "$WAIT"; done; return 1; }

for c in gcloud jq curl flock; do command -v "$c" >/dev/null || die "$c が無い"; done
exec 9>"${HOME}/.compute-c1.lock"; flock -n 9 || die "別の実行が動いている"
# 入口に登録する公開鍵（Lightsail の鍵から作った JWKS）。秘密の部分が入っていたら何もしない
jq -e '(.keys | length) == 1 and ([.keys[0] | keys[] | select(. == "d" or . == "p" or . == "q" or . == "dp" or . == "dq" or . == "qi" or . == "oth")] | length) == 0' "$HERE/lightsail-jwks.json" >/dev/null 2>&1 \
  && ! grep -q 'PRIVATE KEY' "$HERE/lightsail-jwks.json" || die "公開鍵（lightsail-jwks.json）が無いか壊れている"
[ -s "$HERE/setup-compute.sh" ] || die "setup-compute.sh が無い"
curl -fsS --retry 3 "https://api.github.com/repos/SHOW-17/gcp-worker-launcher" >"$TMP/gh" 2>/dev/null; jq -e --arg i "$REPO_ID" '(.id | tostring) == $i and .owner.id == 220997719' "$TMP/gh" >/dev/null 2>&1 || die "GitHub を読めないか、リポが想定と違う（時間を置いて同じ 1 行を流し直してよい）"

say "下見（プロジェクト）"
p=$(gcloud projects describe "$PROJECT_ID" --format=json 2>"$TMP/err") || { scrub <"$TMP/err" >&2; die "プロジェクトを読めない（ログイン中のアカウントか、認可を確かめる）"; }
jq -e --arg i "$PROJECT_ID" --arg n "$PROJECT_NUMBER" '.projectId == $i and .projectNumber == $n and .lifecycleState == "ACTIVE"' <<<"$p" >/dev/null || die "プロジェクトが想定と違う"
echo "OK"

say "下見（起動用 SA に古い権限が残っていないか）"
bash "$HERE/setup-compute.sh" "$PROJECT_ID" --check </dev/null 2>"$TMP/err" || { scrub <"$TMP/err" >&2; die "計算用の部品の下見が通らない（何も変えていない）"; }
echo "OK"

say "下見（請求先。番号は画面にも記録にも出さない）"
info() { gcloud billing projects describe "$PROJECT_ID" --format=json 2>"$TMP/err"; }
accounts() { gcloud billing accounts list --format=json >"$TMP/accs" 2>"$TMP/err"; }
if ! b=$(info); then
  on=$(gcloud services list --enabled --format='value(config.name)' 2>/dev/null) || die "有効な API の一覧を読めない"
  if grep -qxF "$CAPI" <<<"$on"; then retry info >/dev/null || die "請求先を読めない"
  else
  [ "$ALLOW_CAPI" = 1 ] || die "請求先を読む API が無効。何も変えていない"
  gcloud services enable "$CAPI" >/dev/null 2>"$TMP/err" || { scrub <"$TMP/err" >&2; die "請求先を読む API を有効にできない"; }
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do info >/dev/null && break; sleep "$WAIT"; done
  fi
  b=$(info) || die "請求先を読めない"
fi
ACC=$(jq -er 'if type == "object" then (.billingAccountName // "") else error end' <<<"${b:-null}" 2>/dev/null) || die "請求先を読めない（返事の形が想定と違う）。何も変えていない"
[ -n "$ACC" ] || die "請求先: このプロジェクトに付いていない（空）。何も変えていない"
[[ "$ACC" =~ ^billingAccounts/[0-9A-F]{6}-[0-9A-F]{6}-[0-9A-F]{6}$ ]] || die "請求先: 返事の形が想定と違う。何も変えていない"
A="${ACC#billingAccounts/}"
retry accounts || { scrub <"$TMP/err" >&2; die "請求先の一覧を読めない。何も変えていない"; }
# 請求先がいくつあっても選ばない。プロジェクトに今付いている物だけを、一覧の中のその 1 件で確かめる
one=$(jq -ce --arg a "$ACC" 'if type == "array" then [.[] | select(.name == $a)] else error end' "$TMP/accs" 2>/dev/null) || die "請求先の一覧を判定できない。何も変えていない"
case "$(jq length <<<"$one")" in 1) ;; 0) die "請求先: 付いている物が一覧に見えない（ログイン中のアカウントに権限が無い）。何も変えていない" ;; *) die "請求先: 一覧に同じ物が重なっている。何も変えていない" ;; esac
jq -e '.[0].open == true' <<<"$one" >/dev/null || die "請求先: 付いている物が閉じている。何も変えていない"
jq -e '.billingEnabled == true' <<<"$b" >/dev/null || die "請求先: 付いているが、このプロジェクトの課金が無効（billingEnabled が偽）。何も変えていない"
jq -e '.[0].currencyCode == "JPY"' <<<"$one" >/dev/null || die "請求先: 付いている物の通貨が円でない。何も変えていない"
now() { local x; x=$(info) && jq -e --arg a "$ACC" 'type == "object" and .billingAccountName == $a and .billingEnabled == true' <<<"$x" >/dev/null 2>&1; }
still() { retry now; }   # 下見で決めた請求先のままか（読めないときも「そのまま」とみなさない）
echo "OK（付いている請求先をそのまま使う。開いている・円・課金が有効）"

say "予算の通知（月 ${YEN} 円・50%/90%/100%。通知だけで、課金は止めない）"
# ここからは変更する
gcloud services enable "$CAPI" "$BAPI" >/dev/null 2>"$TMP/err" || { scrub <"$TMP/err" >&2; die "予算の API を有効にできない"; }
list() { gcloud billing budgets list --billing-project="$PROJECT_ID" --billing-account="$A" --format=json >"$TMP/budgets" 2>"$TMP/err" && jq -e 'type == "array"' "$TMP/budgets" >/dev/null; }
retry list || retry list || { scrub <"$TMP/err" >&2; die "予算の一覧を読めない（0 件とはみなさない）"; }
# 同じ中身か: このプロジェクトだけ・月 1,000 円・クレジットを引く前の額・通知が切られていない・しきい値 3 つ
SAME='def same: ((.budgetFilter.projects // []) as $p | ($p | length) == 1 and ($p[0] == "projects/\($n)" or $p[0] == "projects/\($i)"))
  and (((.budgetFilter.services // []) | length) == 0) and (((.budgetFilter.subaccounts // []) | length) == 0)
  and (((.budgetFilter.resourceAncestors // []) | length) == 0) and (((.budgetFilter.labels // {}) | length) == 0)
  and (.budgetFilter.calendarPeriod // "MONTH") == "MONTH" and (.budgetFilter.customPeriod == null)
  and .budgetFilter.creditTypesTreatment == "EXCLUDE_ALL_CREDITS"
  and ((.amount.specifiedAmount.units // "") | tostring) == $y and ((.amount.specifiedAmount.nanos // 0) == 0) and .amount.specifiedAmount.currencyCode == "JPY"
  and ([.thresholdRules[]? | select((.spendBasis // "CURRENT_SPEND") == "CURRENT_SPEND") | .thresholdPercent] | sort) == [0.5,0.9,1]
  and (.notificationsRule.disableDefaultIamRecipients // false) == false and (.spendCap == null);'
Q() { jq --arg i "$PROJECT_ID" --arg n "$PROJECT_NUMBER" --arg y "$YEN" --arg d "$BUDGET" "$SAME $1" "$TMP/budgets" 2>/dev/null; }
TRIED="${HOME}/.compute-c1.budget-tried"   # 作成を試みて結果が分からないままの印
NEAR='[.[] | select((same | not) and (.displayName == $d or ((.budgetFilter.projects // []) as $p | ($p | length) == 1 and ($p[0] == "projects/\($n)" or $p[0] == "projects/\($i)"))))] | length'
good=$(Q '[.[] | select(same)] | length') && near=$(Q "$NEAR") || die "予算の一覧を判定できない"
[[ "$good" =~ ^[0-9]+$ && "$near" =~ ^[0-9]+$ ]] || die "予算の一覧を判定できない"
[ "$good" -le 1 ] && [ "$near" -eq 0 ] || die "このプロジェクトの予算が複数あるか、中身が違う（上書きも追加もしない）"
if [ "$good" -ge 1 ]; then echo "同じ予算がもうあるので作らない"; rm -f "$HOME/.compute-c1.budget-tried"
elif [ -e "$TRIED" ]; then
  die "前回の作成の結果がまだ分からない（予算の一覧に出ない）。重複を避けて、自動では作らない"
else
  still || die "請求先が下見のときと変わったか、読み直せない（予算は作らない）"
  : >"$TRIED" || die "印を置けない"
  # 作成は 1 回だけ。返事が失われても作り直さず、一覧で確かめる
  gcloud billing budgets create --billing-project="$PROJECT_ID" --billing-account="$A" --display-name="$BUDGET" --budget-amount="${YEN}JPY" \
    --filter-projects="projects/${PROJECT_ID}" --calendar-period=month --credit-types-treatment=exclude-all-credits \
    --threshold-rule=percent=0.5 --threshold-rule=percent=0.9 --threshold-rule=percent=1.0 >/dev/null 2>"$TMP/create" || { echo "（作成の返事が失敗。一覧で確かめる）"; grep -qE "PERMISSION_DENIED|INVALID_ARGUMENT|RESOURCE_EXHAUSTED|UNAUTHENTICATED|does not have permission|unrecognized arguments" "$TMP/create" && rm -f "$HOME/.compute-c1.budget-tried"; }
  made() { list && good=$(Q '[.[] | select(same and .displayName == $d)] | length') && [ "$good" -eq 1 ]; }
  retry made || { scrub <"$TMP/create" >&2; die "予算を確かめられない（ここまでで止める。流し直すと一覧を見直し、出ていれば続き、結果が分からないままなら作らずに止まる）"; }
  rm -f "$HOME/.compute-c1.budget-tried"; echo "作った"
fi
still || die "請求先が下見のときと変わったか、読み直せない（部品は作らない。作った予算の通知は前の請求先に残る）"
budget=ok

old_worker() {   # 既存の Worker VM の部品の検査 R1〜R6（読むだけ。setup-gcp.sh の読み返しと同じ条件）
  local w="gcloud iam workload-identity-pools" sa="vm-launcher@${PROJECT_ID}.iam.gserviceaccount.com" role="projects/${PROJECT_ID}/roles/vmLauncher"
  local pr="principalSet://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/github-launcher/attribute.repository_id/${REPO_ID}"
  local cond="assertion.repository_owner_id=='220997719' && assertion.repository_id=='${REPO_ID}' && assertion.repository=='SHOW-17/gcp-worker-launcher' && assertion.ref=='refs/heads/main' && assertion.event_name=='workflow_dispatch' && assertion.workflow_ref=='SHOW-17/gcp-worker-launcher/.github/workflows/worker-vm.yml@refs/heads/main'"
  local want="compute.disks.create compute.disks.delete compute.instances.create compute.instances.delete compute.instances.get compute.instances.list compute.instances.setLabels compute.subnetworks.use compute.subnetworks.useExternalIp compute.zoneOperations.get"
  local j k
  t() { if [ "$2" = "$3" ]; then echo "$1 ok"; else echo "$1 NG"; fi; }
  t R1 "$($w describe github-launcher --location=global --format='value(state)' 2>/dev/null)" ACTIVE
  j=$($w providers describe launcher-main --location=global --workload-identity-pool=github-launcher --format=json 2>/dev/null || echo '{}')
  t R2 "$(jq -r '[.state, .oidc.issuerUri, .attributeCondition] | join("|")' <<<"$j")" "ACTIVE|https://token.actions.githubusercontent.com|${cond}"
  j=$(gcloud iam roles describe vmLauncher --project="$PROJECT_ID" --format=json 2>/dev/null || echo '{}')
  t R3 "$(jq -r --arg w "$want" '(.stage == "GA") and (.deleted != true) and ((($w | split(" ")) - (.includedPermissions // [])) | length == 0) | tostring' <<<"$j")" true
  if k=$(gcloud projects get-iam-policy "$PROJECT_ID" --flatten='bindings[].members' --filter="bindings.members:serviceAccount:${sa}" --format='value(bindings.role)' 2>/dev/null); then t R4 "$(sort -u <<<"$k")" "$role"; else echo "R4 NG"; fi
  j=$(gcloud iam service-accounts get-iam-policy "$sa" --format=json 2>/dev/null || echo '{}')
  t R5 "$(jq -r '[(.bindings // [])[] | .role as $r | .members[] | $r + " " + .] | unique | join("|")' <<<"$j")" "roles/iam.workloadIdentityUser ${pr}"
  if k=$(gcloud iam service-accounts keys list --iam-account="$sa" --managed-by=user --format='value(name)' 2>/dev/null); then t R6 "$k" ""; else echo "R6 NG"; fi
}
say "既存の Worker VM の検査（前）"; before=$(old_worker); echo "$before"
[ "$(grep -c ' ok$' <<<"$before")" -eq 6 ] || die "既存の部品が今の時点で合格しない（計算用の部品は作らない）"

say "計算用の部品"
setup() { GH_JSON_FILE="$TMP/gh" bash "$HERE/setup-compute.sh" "$PROJECT_ID" -y 2>&1 </dev/null | tee "$TMP/setup" | sed -u -e '/PM に渡す/d' | scrub; return "${PIPESTATUS[0]}"; }
setup; rc=$?
# 組織ポリシーで断られたときは、流し直しても通らないので繰り返さない
if [ "$rc" -ne 0 ] && ! grep -q '流し直しても通らない' "$TMP/setup" && still; then echo "（反映待ちかもしれないので、少し置いて 1 回だけ流し直す）"; sleep $((WAIT * 5)); setup; rc=$?; fi
say "既存の Worker VM の検査（後）"; after=$(old_worker); echo "$after"

still || { budget=moved; echo "（請求先が途中で変わったか、読み直せない。予算は不合格として記録する）"; }

say "読み返しを非公開のバケットに置く"
G() { local o; if o=$(gcloud "$@" --format=json 2>/dev/null) && jq -e 'type == "object"' <<<"$o" >/dev/null 2>&1; then printf '%s' "$o"; else echo null; fi; }
bk=$(G storage buckets describe "gs://${BUCKET}" --raw); iam=$(G storage buckets get-iam-policy "gs://${BUCKET}")
pv=$(G iam workload-identity-pools providers describe compute-main --location=global --workload-identity-pool=github-compute)
lp=$(G iam workload-identity-pools providers describe lightsail-main --location=global --workload-identity-pool=lightsail-compute)
LSUB="principal://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/lightsail-compute/subject/hq-lightsail-compute"
arr() { local o; if o=$("$@" 2>/dev/null); then jq -Rsc 'split("\n") | map(select(. != ""))' <<<"$o"; else echo null; fi; }   # 読めなければ null（空とみなさない）
keys() { arr gcloud iam service-accounts keys list --iam-account="$1@${PROJECT_ID}.iam.gserviceaccount.com" --managed-by=user --format='value(name.basename())'; }
prole() { arr gcloud projects get-iam-policy "$PROJECT_ID" --flatten='bindings[].members' --filter="bindings.members:serviceAccount:$1@${PROJECT_ID}.iam.gserviceaccount.com" --format='value(bindings.role)'; }
role() { G iam roles describe "$1" --project="$PROJECT_ID" | jq -c 'if . == null then null else {stage, deleted: (.deleted == true), perms: ((.includedPermissions // []) | sort)} end'; }
sa_iam() { G iam service-accounts get-iam-policy "$1@${PROJECT_ID}.iam.gserviceaccount.com" | jq -c --arg l "serviceAccount:compute-launcher@${PROJECT_ID}.iam.gserviceaccount.com" --arg w "principalSet://iam.googleapis.com/projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/github-compute/attribute.repository_id/${REPO_ID}" --arg s "$LSUB" \
  'if . == null then null else [.bindings[]? | .role as $r | .condition.expression as $c | .members[] | {role: $r, condition: $c, member: (if . == $l then "launcher" elif . == $w then "github" elif . == $s then "lightsail" else "other" end)}] end'; }   # 決めた相手以外は other とだけ残す
provs() { arr gcloud iam workload-identity-pools providers list --location=global --workload-identity-pool="$1" --format='value(name.basename())'; }   # 別の入口が足されていないか
lrole() { G projects get-iam-policy "$PROJECT_ID" | jq -c --arg m "serviceAccount:compute-launcher@${PROJECT_ID}.iam.gserviceaccount.com" 'if . == null then null else [.bindings[]? | select(any(.members[]; . == $m)) | {role, condition: .condition.expression}] end'; }   # 記録するのは launcher の行だけ
settled() { [[ "$(lrole | jq length)" == 2 && "$(sa_iam compute-launcher)" == '[{'* && "$(sa_iam compute-runtime)" == '[{'* ]]; }
retry settled || echo "（付けた権限がまだ読み返しに出ない。そのまま記録する）"
jq -n --arg at "$(date -u +%FT%TZ)" --argjson rc "$rc" --arg pid "$PROJECT_ID" --arg budget "$budget" --arg before "$before" --arg after "$after" \
  --arg lines "$(grep -E '^  \[(合格|不合格)\] K' "$TMP/setup" | scrub || true)" \
  --argjson bk "${bk:-null}" --argjson iam "${iam:-null}" --argjson pv "${pv:-null}" --argjson lp "${lp:-null}" --argjson lps "$(provs lightsail-compute)" \
  --argjson kc "$(keys compute-client)" --argjson kl "$(keys compute-launcher)" --argjson kr "$(keys compute-runtime)" \
  --argjson pc "$(prole compute-client)" --argjson pr "$(prole compute-runtime)" --argjson pl "$(lrole)" \
  --argjson r1 "$(role computeLauncher)" --argjson r6 "$(role computeCommon)" --argjson r2 "$(role computeRead)" --argjson r3 "$(role computeWrite)" --argjson r4 "$(role computeSweep)" --argjson r5 "$(role computeNames)" \
  --argjson ps "$(provs github-compute)" --argjson sl "$(sa_iam compute-launcher)" --argjson sr "$(sa_iam compute-runtime)" --argjson sc "$(sa_iam compute-client)" \
  '{v: 1, at: $at, project: $pid, setup_rc: $rc, budget: $budget, worker_before: $before, worker_after: $after, setup_lines: $lines,
    bucket: ($bk | {pap: .iamConfiguration.publicAccessPrevention, ubla: .iamConfiguration.uniformBucketLevelAccess.enabled, lifecycle: .lifecycle, soft: .softDeletePolicy.retentionDurationSeconds, retention: .retentionPolicy, versioning: .versioning.enabled}),
    iam: [$iam.bindings[]? | .role as $role | .condition.expression as $c | .members[] | {role: $role, condition: $c, member: (if . == "allUsers" or . == "allAuthenticatedUsers" or test("^serviceAccount:compute-(client|runtime|launcher)@") then . elif ((. == "projectOwner:\($pid)" or . == "projectEditor:\($pid)" or . == "projectViewer:\($pid)") and ($role | startswith("roles/storage.legacy"))) then "default" else "other" end)}], iam_read: ($iam != null),
    provider: ($pv | {state, disabled, audiences: .oidc.allowedAudiences, attributeCondition, issuer: .oidc.issuerUri, mapping: .attributeMapping}), providers: $ps,
    lightsail: ($lp | if . == null then null else {state, disabled, issuer: .oidc.issuerUri, mapping: .attributeMapping, attributeCondition, audiences: .oidc.allowedAudiences,
      jwks: ((.oidc.jwksJson // "{}") | try (fromjson | [.keys[]? | {kid, kty, alg, n, e}]) catch null)} end), lightsail_providers: $lps, keys: {client: $kc, launcher: $kl, runtime: $kr}, project_roles: {client: $pc, runtime: $pr, launcher: $pl},
    roles: {computeLauncher: $r1, computeCommon: $r6, computeRead: $r2, computeWrite: $r3, computeSweep: $r4, computeNames: $r5}, sa_iam: {launcher: $sl, runtime: $sr, client: $sc}}' >"$TMP/report.json"; made_report=$?
DEST="gs://${BUCKET}/out/c1-readback/$(jq -r '.at | gsub("[-:]"; "")' "$TMP/report.json" 2>/dev/null).json"
sent=0; [ "$made_report" -eq 0 ] && retry gcloud storage cp "$TMP/report.json" "$DEST" >/dev/null 2>&1 && sent=1

echo
if [ "$rc" -eq 0 ] && [ "$budget" = ok ] && [ "$(grep -c ' ok$' <<<"$after")" -eq 6 ] && [ "$sent" -eq 1 ]; then echo "■ 終わり。画面は閉じてよい（貼り戻しは要らない。合否は AI が読み返す）"; exit 0; fi
why=$(grep -h '^\[中止\]' "$TMP/setup" 2>/dev/null | tail -1 | scrub); [ -n "$why" ] && echo "■ 計算用の部品: ${why}"
[ "$sent" -eq 1 ] && echo "■ 一部が不合格。記録は置いたので、貼り戻しは要らない" || echo "■ 記録を置けなかった。同じ 1 行をもう一度流す"
exit 1
