# Read-only: every image pull with its duration (kubelet "Pulled" events), plus the registry hosts
# containerd contacted. Run as root in the guest (arx-vm check pulls). Events live about an hour,
# so run it soon after the window of interest.
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
K=kubectl; command -v kubectl >/dev/null || K="k3s kubectl"
echo "##### check pulls $(hostname) $(date '+%F %T')"
echo "=== P. image pulls (kubelet Pulled events: time ns/object message)"
$K get events -A --field-selector reason=Pulled --sort-by=.lastTimestamp \
  -o custom-columns='T:.lastTimestamp,NS:.metadata.namespace,OBJ:.involvedObject.name,MSG:.message' --no-headers 2>/dev/null |
  grep -v 'already present' | cut -c1-320
echo "--- pulls that hit the registry vs already present"
$K get events -A --field-selector reason=Pulled --no-headers -o custom-columns='MSG:.message' 2>/dev/null |
  awk '/already present/{p++; next} {n++} END{print "pulled="n+0, "already_present="p+0}'
echo "--- containerd: hosts contacted (count)"
grep -ohE 'host=[a-z0-9.-]+' /var/lib/rancher/k3s/agent/containerd/containerd.log 2>/dev/null | sort | uniq -c | sort -rn | head -15
echo "##### END"
