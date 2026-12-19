#!/usr/bin/env bash
# Forward a cluster Service to localhost, e.g. the Vault API and UI.
#   scripts/forward.sh vault vault 8200            # namespace, service, local port [service port]
#   scripts/forward.sh vault vault 8200 --stop
#   scripts/forward.sh --list
#
# KUBE_ACCESS=exec (default): no kubectl on the Mac and no API server involved. socat listens on
#   127.0.0.1:<port> and, per connection, runs `container exec` into the control-plane node, which
#   connects to the Service's ClusterIP (kube-proxy routes it from the node). Same pattern as the
#   API tunnel in vks-mac-localdev, pointed at a Service instead of the API server.
# KUBE_ACCESS=tunnel|direct: plain `kubectl port-forward` in the background, as vksctl ui does.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/lib/kube-access.sh"
RUN_DIR="${RUN_DIR:-$HOME/.vso-poc/run}"; mkdir -p "$RUN_DIR"

if [ "${1:-}" = --list ]; then
  for f in "$RUN_DIR"/fwd-*.pid; do [ -f "$f" ] || continue
    kill -0 "$(cat "$f")" 2>/dev/null && echo "running: $(basename "$f" .pid | sed 's/^fwd-//')" || rm -f "$f"; done
  exit 0
fi
NS="$1" SVC="$2" LPORT="$3"; shift 3
SPORT="$LPORT"; STOP=0
for a in "$@"; do case "$a" in --stop) STOP=1 ;; *) SPORT="$a" ;; esac; done
ID="$NS-$SVC-$LPORT"; PIDF="$RUN_DIR/fwd-$ID.pid"

if [ "$STOP" = 1 ]; then
  [ -f "$PIDF" ] && kill "$(cat "$PIDF")" 2>/dev/null || true
  rm -f "$PIDF" "$RUN_DIR/fwd-$ID.sh"; echo "Stopped forward $ID"; exit 0
fi
if [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null; then echo "Already forwarding $ID on 127.0.0.1:$LPORT"; exit 0; fi

if [ "$KUBE_ACCESS" = exec ]; then
  command -v socat >/dev/null || { echo "socat is needed: brew install socat" >&2; exit 1; }
  IP="$(kubectl -n "$NS" get svc "$SVC" -o jsonpath='{.spec.clusterIP}')"
  [[ "$IP" =~ ^[0-9.]+$ ]] || { echo "No ClusterIP for $NS/$SVC (headless services are not supported)" >&2; exit 1; }
  cat > "$RUN_DIR/fwd-$ID.sh" <<SH
#!/bin/bash
exec container exec -i '$KUBE_NODE' bash -c 'command -v socat >/dev/null && exec socat - TCP:$IP:$SPORT; exec 3<>/dev/tcp/$IP/$SPORT; cat <&3 & cat >&3; kill \$! 2>/dev/null'
SH
  chmod 700 "$RUN_DIR/fwd-$ID.sh"
  nohup socat "TCP-LISTEN:$LPORT,bind=127.0.0.1,fork,reuseaddr" "EXEC:$RUN_DIR/fwd-$ID.sh" >"$RUN_DIR/fwd-$ID.log" 2>&1 &
  echo $! > "$PIDF"
  note="through container exec to $IP:$SPORT"
else
  nohup kubectl -n "$NS" port-forward "svc/$SVC" "$LPORT:$SPORT" >"$RUN_DIR/fwd-$ID.log" 2>&1 &
  echo $! > "$PIDF"
  note="through kubectl port-forward"
fi
sleep 1
kill -0 "$(cat "$PIDF")" 2>/dev/null || { echo "Forward did not start; see $RUN_DIR/fwd-$ID.log (port $LPORT in use?)" >&2; exit 1; }
echo "Forwarding $NS/$SVC to 127.0.0.1:$LPORT $note (stop: $0 $NS $SVC $LPORT --stop)"
