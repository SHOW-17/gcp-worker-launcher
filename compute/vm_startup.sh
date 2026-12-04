#!/usr/bin/env bash
# 【案・未導入】計算用 VM の起動スクリプト（root）。決め打ちの runner を metadata から置いて 1 回だけ走らせ、終わったら片付けて何もしない。
# 電源は切らない: 止まった VM には --max-run-duration（60 分で DELETE）が効かない。VM は compute-job の delete か、作ってから 60 分の期限で消える。
set -uo pipefail
install -d -m 700 /opt/hq
if curl -fsS --max-time 20 -H 'Metadata-Flavor: Google' \
  'http://metadata.google.internal/computeMetadata/v1/instance/attributes/hq-runner' -o /opt/hq/vm_runner.py; then
  timeout --kill-after=30 45m python3 -I /opt/hq/vm_runner.py
fi
# 打ち切られたときに残りうる、流したコードのプロセスを止め、入力の写し・ログ・そのユーザーの書いた物を消す（ディスクは VM と一緒に消える）
pkill -KILL -u hqrunner 2>/dev/null
rm -rf /srv/hq /opt/hq/log.txt /home/hqrunner
find /tmp /var/tmp /dev/shm -xdev -user hqrunner -delete 2>/dev/null
exit 0
