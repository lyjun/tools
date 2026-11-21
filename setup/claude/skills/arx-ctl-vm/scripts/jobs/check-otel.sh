# Read-only: otel collector init containers (queue purge) and why pods in Error ended.
# Run as root in the guest (arx-vm check otel).
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
K=kubectl; command -v kubectl >/dev/null || K="k3s kubectl"
echo "##### check otel $(hostname) $(date '+%F %T')"
for p in $($K -n monitoring get pods -o name | grep -E 'opentelemetry-kube-stack-(export|daemon)-collector'); do
  echo "--- $p init containers"
  $K -n monitoring get "$p" -o jsonpath='{range .spec.initContainers[*]}{.name} {.image} {.command} {.args}{"\n"}{end}' | cut -c1-400
  $K -n monitoring get "$p" -o jsonpath='{range .status.initContainerStatuses[*]}{.name} {.imageID} exit={.state.terminated.exitCode} {.state.terminated.startedAt}..{.state.terminated.finishedAt}{"\n"}{end}'
  for c in $($K -n monitoring get "$p" -o jsonpath='{.spec.initContainers[*].name}'); do
    echo "[log $c]"; $K -n monitoring logs "$p" -c "$c" --tail=30 2>&1 | cut -c1-250
  done
  $K -n monitoring get "$p" -o jsonpath='{range .spec.volumes[*]}{.name} {.hostPath.path}{.persistentVolumeClaim.claimName}{"\n"}{end}' | grep -iE 'queue|storage|buffer'
done
$K get jobs,cronjobs -A 2>/dev/null | grep -iE 'otel|purge|queue'
echo "--- Error pods (created / finished / reason)"
$K get pods -A --no-headers | awk '$4=="Error"{print $1, $2}' | while read -r ns p; do
  echo "$ns/$p created=$($K -n "$ns" get pod "$p" -o jsonpath='{.metadata.creationTimestamp}') finished=$($K -n "$ns" get pod "$p" -o jsonpath='{.status.containerStatuses[0].state.terminated.finishedAt} {.status.containerStatuses[0].state.terminated.reason}')"
done
echo "##### END"
