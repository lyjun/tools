# Read-only: Flux controllers, arx-flux helm release, KS/HR readiness, SUC plans and busybox,
# Flux image pulls, otel collector, HR timeouts / helm revisions, registry mirrors.
# Run as root in the guest (arx-vm check flux). Parameter: SINCE=<RFC3339> (default: 3 hours ago),
# limits journal output to the upgrade window.
set -u
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
K=kubectl; command -v kubectl >/dev/null || K="k3s kubectl"
SINCE=${SINCE:-}; [ -n "$SINCE" ] || SINCE=$(date -u -d '-3 hours' +%FT%TZ)
echo "##### check flux $(hostname) $(date '+%F %T') since=$SINCE"

echo "=== F1. Flux controllers"
$K -n flux-system get deploy -o custom-columns='NAME:.metadata.name,READY:.status.readyReplicas,IMAGE:.spec.template.spec.containers[0].image' 2>&1
$K -n flux-system get pods -o wide 2>&1 | head -20
command -v flux >/dev/null && { echo "--- flux check"; flux check 2>&1 | tail -30; } || echo "flux CLI: not installed"
$K get crd -o custom-columns='NAME:.metadata.name,FLUXVER:.metadata.labels.app\.kubernetes\.io/version' | grep -E 'NAME|toolkit.fluxcd.io'

echo "=== F2. arx-flux helm release"
command -v helm >/dev/null && helm -n flux-system history arx-flux --max 10 2>&1 || {
  echo "helm CLI: not installed; release secrets:"
  $K get secret -A -l owner=helm,name=arx-flux -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,STATUS:.metadata.labels.status,VER:.metadata.labels.version,CREATED:.metadata.creationTimestamp'
}
$K get hr -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,READY:.status.conditions[?(@.type=="Ready")].status,CHART:.status.history[0].chartVersion,MSG:.status.conditions[?(@.type=="Ready")].message' | grep -iE 'NAME|flux'
echo "--- hook / bootstrap Jobs (all namespaces)"
$K get jobs -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,DEADLINE:.spec.activeDeadlineSeconds,START:.status.startTime,DONE:.status.completionTime,OK:.status.succeeded,FAIL:.status.failed' 2>&1 | grep -iE 'NAME|flux|bootstrap|upgrade|apply'
for j in $($K get jobs -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' | grep -iE 'flux|bootstrap'); do
  echo "--- job $j images:"; $K -n "${j%/*}" get job "${j#*/}" -o jsonpath='{range .spec.template.spec.initContainers[*]}{.image}{"\n"}{end}{range .spec.template.spec.containers[*]}{.image}{"\n"}{end}'
done

echo "=== F3. Kustomization / HelmRelease readiness"
$K get ks -A --no-headers 2>&1 | awk '{print $1"/"$2, $4}' | sort | awk '{c[$2]++} $2!="True"{print "NOT READY:", $0} END{for(k in c) print "ks ready="k, c[k]}'
$K get hr -A --no-headers 2>&1 | awk '{print $1"/"$2, $4}' | awk '{c[$2]++} $2!="True"{print "NOT READY:", $0} END{for(k in c) print "hr ready="k, c[k]}'
$K get gitrepo,ocirepo,helmrepo,helmchart -A --no-headers 2>/dev/null | awk '$4!="True" && $3!="True"' | head

echo "=== F4. SUC plans / busybox"
$K get plans.upgrade.cattle.io -A -o custom-columns='NS:.metadata.namespace,NAME:.metadata.name,IMAGE:.spec.upgrade.image,PREPARE:.spec.prepare.image,LATEST:.status.latestVersion' 2>&1
$K get deploy -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{" "}{range .spec.template.spec.containers[*]}{.image}{" "}{end}{range .spec.template.spec.containers[*].env[*]}{.name}={.value}{" "}{end}{"\n"}{end}' | grep -iE 'system-upgrade' | tr ' ' '\n' | grep -iE 'image|busybox|kubectl|system-upgrade'
echo "--- busybox images on the node"
k3s crictl images 2>/dev/null | grep -iE 'busybox|IMAGE'
k3s crictl images -o json 2>/dev/null | python3 -c '
import json,sys
for i in json.load(sys.stdin)["images"]:
    tags=" ".join(i.get("repoTags") or [])
    if "busybox" in tags: print(tags, (i.get("repoDigests") or ["-"])[0])'
ls -l /var/lib/rancher/k3s/agent/images/ 2>/dev/null
echo "--- SUC jobs / pods"
$K -n system-upgrade get jobs,pods -o wide 2>/dev/null | head -20
for p in $($K get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' | grep -iE 'apply-|system-upgrade'); do
  echo "$p: $($K -n "${p%/*}" get pod "${p#*/}" -o jsonpath='{range .status.initContainerStatuses[*]}{.image}@{.imageID} {end}{range .status.containerStatuses[*]}{.image}@{.imageID} {end}')"
done
echo "--- containerd pulls of busybox / docker.io since $SINCE"
journalctl -u k3s --since "$(date -d "$SINCE" '+%F %T')" --no-pager -o short-iso 2>/dev/null | grep -iE 'busybox|docker\.io|registry-1' | grep -iE 'pull|PullImage|fetch' | cut -c1-260 | tail -20
grep -hiE 'busybox|docker\.io' /var/lib/rancher/k3s/agent/containerd/containerd.log 2>/dev/null | grep -iE 'pull|fetch|resolv' | cut -c1-260 | tail -20

echo "=== F5. Flux image pull times (events + containerd log)"
$K get events -A --sort-by=.lastTimestamp -o custom-columns='T:.lastTimestamp,NS:.metadata.namespace,OBJ:.involvedObject.name,REASON:.reason,MSG:.message' 2>/dev/null | grep -iE 'Pull' | grep -iE 'flux|controller|busybox|kubectl|helm' | cut -c1-300 | tail -30
grep -hE 'PullImage .*(fluxcd|flux|busybox)|Pulled image .*(fluxcd|flux|busybox)' /var/lib/rancher/k3s/agent/containerd/containerd.log 2>/dev/null | cut -c1-300 | tail -30

echo "=== F6. otel collector / queue purge"
$K get pods -A 2>/dev/null | grep -iE 'otel|opentelemetry'
for p in $($K get pods -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}{"\n"}{end}' | grep -iE 'otel|opentelemetry'); do
  echo "--- $p"; $K -n "${p%/*}" logs "${p#*/}" --all-containers --tail=400 2>/dev/null | grep -iE 'purg|queue|persistent|storage|error|fail' | cut -c1-300 | tail -15
done
$K get jobs,cronjobs -A 2>/dev/null | grep -iE 'otel|purge|queue'

echo "=== F7. HelmRelease spec.timeout and helm revisions"
$K get hr -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name} timeout={.spec.timeout} chart={.status.history[0].chartVersion} digest={.status.history[0].configDigest}{"\n"}{end}' | cut -c1-200
# Latest helm revision per release, from the release secrets (owner=helm).
$K get secret -A -l owner=helm -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.labels.name} {.metadata.labels.version} {.metadata.labels.status} {.metadata.creationTimestamp}{"\n"}{end}' |
  sort -k1,1 -k2,2n | awk '{last[$1]=$0} END{for(k in last) print "helmrev", last[k]}' | sort

echo "=== F8. registry mirrors (where docker.io pulls go)"
ls /var/lib/rancher/k3s/agent/etc/containerd/certs.d/ 2>/dev/null
for f in /var/lib/rancher/k3s/agent/etc/containerd/certs.d/*/hosts.toml; do
  [ -f "$f" ] || continue; echo "--- $f"; grep -vE 'password|token|auth' "$f" | head -12
done
ls -l /etc/rancher/k3s/registries.yaml 2>&1
sed -E 's/((password|username|token|auth|identitytoken)[^:]*:).*/\1 <masked>/I' /etc/rancher/k3s/registries.yaml 2>/dev/null | head -40
echo "##### END"
