#!/usr/bin/env bash
# Deploy agent/spark-statsd.py to one or more remote DGX Spark / NVIDIA Linux nodes.
# Usage: ./agent/install-remote.sh spark@spark-1.local spark@spark-2.local
set -euo pipefail

if [ "$#" -lt 1 ]; then
  echo "Usage: $0 <user@host1> [user@host2 ...]" >&2
  exit 1
fi

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORT="${SPARK_STATSD_PORT:-8087}"

for target in "$@"; do
  echo "==> Installing spark-statsd.py on $target (port $PORT)..."
  ssh "$target" 'mkdir -p "$HOME/scripts"'
  scp -q "$DIR/spark-statsd.py" "$target:\$HOME/scripts/spark-statsd.py"
  ssh "$target" "
    chmod +x \"\$HOME/scripts/spark-statsd.py\"
    pkill -f '[p]ython3 .*spark-statsd.py' 2>/dev/null || true
    sleep 0.4
    SPARK_STATSD_PORT='$PORT' python3 -c 'import os, subprocess; subprocess.Popen([\"/usr/bin/python3\", os.path.expanduser(\"~/scripts/spark-statsd.py\")], stdin=subprocess.DEVNULL, stdout=open(\"/tmp/spark-statsd.log\",\"ab\"), stderr=subprocess.STDOUT, start_new_session=True, close_fds=True)'
    (crontab -l 2>/dev/null | grep -v 'spark-statsd.py'; echo \"@reboot sleep 5 && SPARK_STATSD_PORT=$PORT /usr/bin/python3 \$HOME/scripts/spark-statsd.py >/tmp/spark-statsd.log 2>&1 &\") | crontab -
    sleep 0.8
    curl -fsS \"http://127.0.0.1:$PORT/stats\" >/dev/null && echo '    OK: http://127.0.0.1:'$PORT'/stats is live'
  "
done
