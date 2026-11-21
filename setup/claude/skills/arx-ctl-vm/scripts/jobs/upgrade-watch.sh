# Background recorder for a trial upgrade. Run as root in the guest (arx-vm upgrade-watch).
# Parameters: ACTION=start|stop|summary TAG=<name> MINUTES=<n> INTERVAL=<s>
# start: every INTERVAL s for up to MINUTES min, append Jobs, flux-system / system-upgrade pods,
# SUC plans, arx-flux helm release secrets, HelmReleases not Ready, CNPG cluster + pods and the
# core/manager pods to /var/tmp/arx-watch-<TAG>.log, so hook Jobs deleted afterwards stay on record.
# Read-only towards the cluster; the only files written are the recorder and its log in /var/tmp.
# Not /root: the OS slot switch during an upgrade wipes /root, taking the log with it.
set -u
TAG=${TAG:-upgrade}; MINUTES=${MINUTES:-90}; INTERVAL=${INTERVAL:-5}
S=/var/tmp/arx-watch-$TAG.sh; L=/var/tmp/arx-watch-$TAG.log
running() { pgrep -f "bash $S" >/dev/null; }

case ${ACTION:?} in
start)
  cat > "$S" <<'EOF'
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
while [ "$(date +%s)" -lt "$END_AT" ]; do
  echo "@@ $(date '+%F %T')"
  kubectl get jobs -A --no-headers -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,DEADLINE:.spec.activeDeadlineSeconds,START:.status.startTime,DONE:.status.completionTime,OK:.status.succeeded,FAIL:.status.failed,ACTIVE:.status.active' 2>&1 | sed 's/^/job /'
  kubectl get pods -n flux-system --no-headers -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,IMAGE:.spec.containers[0].image' 2>&1 | sed 's/^/flux /'
  kubectl get pods -n system-upgrade --no-headers -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,INIT:.spec.initContainers[*].image,IMAGE:.spec.containers[*].image' 2>&1 | sed 's/^/suc /'
  kubectl get plans.upgrade.cattle.io -A --no-headers -o custom-columns='NAME:.metadata.name,IMAGE:.spec.upgrade.image,PREPARE:.spec.prepare.image' 2>&1 | sed 's/^/plan /'
  kubectl get secret -n flux-system -l owner=helm,name=arx-flux --no-headers -o custom-columns='NAME:.metadata.name,STATUS:.metadata.labels.status,CREATED:.metadata.creationTimestamp' 2>&1 | sed 's/^/helm /'
  kubectl get hr -A --no-headers 2>&1 | awk '$4!="True"' | sed 's/^/hrnotready /'
  kubectl get clusters.postgresql.cnpg.io -A --no-headers -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,READY:.status.readyInstances,IMAGE:.spec.imageName,RCOND:.status.conditions[?(@.type=="Ready")].status' 2>&1 | sed 's/^/cnpg /'
  kubectl get pods -A --no-headers -l cnpg.io/cluster -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image' 2>&1 | sed 's/^/pgpod /'
  kubectl -n arx-system get pods --no-headers -o custom-columns='NAME:.metadata.name,PHASE:.status.phase,READY:.status.containerStatuses[0].ready,IMAGE:.spec.containers[0].image' 2>&1 | grep -E '^(arx-)?(core|manager)' | sed 's/^/arx /'
  sleep "$INTERVAL"
done
EOF
  pkill -f "bash $S" 2>/dev/null
  echo "@@@ start $(date '+%F %T') tag=$TAG minutes=$MINUTES interval=$INTERVAL" >> "$L"
  END_AT=$(( $(date +%s) + MINUTES * 60 )) INTERVAL=$INTERVAL nohup setsid bash "$S" >> "$L" 2>&1 < /dev/null &
  sleep $(( INTERVAL + 1 ))
  echo "recorder pid $(pgrep -f "bash $S" | tr '\n' ' ')log $L"; tail -12 "$L" | cut -c1-240 ;;
stop)
  if running; then pkill -f "bash $S"; echo "stopped recorder $S"; else echo "recorder $S not running"; fi
  ls -l "$L" 2>/dev/null ;;
summary)
  [ -f "$L" ] || { echo "no log $L"; exit 1; }
  echo "=== watcher log summary ($L), recorder $(running && echo running || echo stopped)"
  ls -l "$L"
  echo "--- first/last sample"; grep -m1 '^@@ ' "$L"; grep '^@@ ' "$L" | tail -1
  for p in job helm flux suc plan hrnotready cnpg pgpod arx; do
    echo "--- $p (first .. last time per distinct line)"
    awk -v p="$p" '/^@@ /{t=$2" "$3} $1==p{k=$0; if(!(k in f)){f[k]=t; o[++n]=k} l[k]=t} END{for(i=1;i<=n;i++) print f[o[i]]" .. "l[o[i]]"  "o[i]}' "$L" | cut -c1-260 | tail -60
  done ;;
*) echo "ACTION must be start, stop or summary"; exit 2 ;;
esac
