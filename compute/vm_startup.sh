#!/usr/bin/env bash
# 【案・未導入】計算用 VM の起動スクリプト（root）。決め打ちの runner を metadata から置いて 1 回だけ走らせ、終わったら電源を切る。
set -uo pipefail
trap 'shutdown -h now' EXIT
install -d -m 700 /opt/hq
curl -fsS --max-time 20 -H 'Metadata-Flavor: Google' \
  'http://metadata.google.internal/computeMetadata/v1/instance/attributes/hq-runner' -o /opt/hq/vm_runner.py || exit 1
timeout --kill-after=30 45m python3 -I /opt/hq/vm_runner.py
