#!/usr/bin/env bash
# Votes about five times per second, each time as a new voter, until Ctrl+C or for DURATION seconds.
# Every request is one line in the log: start time, HTTP code (000 = no answer), seconds taken.
#   DURATION=60 ./tests/voter-loop.sh run.log
set -uo pipefail

LOG=${1:-voter.log}
HOST=${HOST:-vote.localtest.me}
PORT=${PORT:-443}
IP=${IP:-127.0.0.1}
DURATION=${DURATION:-0}
: > "$LOG"

summary() {
  awk '
    { t = $1; ok = ($2 == 200) }
    ok  { good++; last = t }
    !ok { bad++; codes[$2]++; if (!first) first = t; lastbad = t }
    $3 > slow { slow = $3 }
    END {
      printf "requests %d, ok %d, failed %d", NR, good, bad
      for (c in codes) printf " (%s: %d)", c, codes[c]
      printf ", slowest %.2fs\n", slow
      if (bad) printf "first failure to last failure: %.1fs\n", lastbad - first
    }' "$LOG"
}
trap 'summary; exit 0' INT TERM

end=$((SECONDS + DURATION))
while [ "$DURATION" -eq 0 ] || [ "$SECONDS" -lt "$end" ]; do
  start=$(date +%s.%N)
  # -k because the local certificate is self-signed.
  result=$(curl -sk -m 5 -o /dev/null -w '%{http_code} %{time_total}' \
    --resolve "$HOST:$PORT:$IP" -d "vote=$([ $((RANDOM % 2)) = 0 ] && echo a || echo b)" "https://$HOST:$PORT/")
  echo "$start $result" >> "$LOG"
  sleep 0.15
done
summary
