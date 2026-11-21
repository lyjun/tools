# Read-only baseline before / after an upgrade: versions, HR/KS/pods, workload and unit images,
# k3s config and restarts, core recovery/migration log, atlas revisions, image revisions,
# registries.yaml. Run as root in the guest (arx-vm check baseline).
# Parameters (all optional):
#   SINCE=<RFC3339>          start of the upgrade window (default: 3 hours ago)
#   WANT_MIGRATIONS="<v> …"  expected atlas revisions (core db/migrations); compared when given
#   LOKI_REGEX=<regex>       also query Loki for core log lines matching it since SINCE
set -u
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
K=kubectl; command -v kubectl >/dev/null || K="k3s kubectl"
SINCE=${SINCE:-}; [ -n "$SINCE" ] || SINCE=$(date -u -d '-3 hours' +%FT%TZ)
WANT_MIGRATIONS=${WANT_MIGRATIONS:-}; LOKI_REGEX=${LOKI_REGEX:-}
echo "##### check baseline $(hostname) $(date '+%F %T') since=$SINCE"

echo "=== 0. versions and readiness"
grep -E '^(VERSION|BUILD_DATE)=' /etc/arx-release
$K -n arx-system get cm arx-metadata upgrade-state -o go-template='{{range .items}}{{.metadata.name}}: {{range $k,$v := .data}}{{$k}}={{$v}} {{end}}{{"\n"}}{{end}}' | cut -c1-300
echo "OS: $(grep -hE '^(ARX_OS_VERSION|VERSION_ID|PRETTY_NAME)=' /etc/os-release /etc/arx-release 2>/dev/null | tr '\n' ' ')"
echo "--- HelmRelease (ns/name ready chart):"; $K get hr -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name} {.status.conditions[?(@.type=="Ready")].status} {.status.history[0].chartVersion}{"\n"}{end}'
echo "--- Kustomization not Ready:"; $K get ks -A --no-headers | awk '$4!="True"'
echo "--- pods not Running/Completed:"; $K get pods -A --no-headers | grep -vE ' Running | Completed ' | head -30
echo "--- arx-system workload images:"
for k in deploy ds sts; do $K -n arx-system get $k -o jsonpath='{range .items[*]}{range .spec.template.spec.containers[*]}{.image}{"\n"}{end}{end}'; done | sort -u
echo "--- systemd unit images:"; grep -ohE 'registry[^ ]+:[A-Za-z0-9._-]+' /etc/systemd/system/arx-*.service 2>/dev/null | sort -u
echo "--- k3s: $(k3s --version | head -1)"

echo; echo "=== 1. /etc/rancher/k3s/config.yaml"
ls -l --time-style=full-iso /etc/rancher/k3s/config.yaml
cat /etc/rancher/k3s/config.yaml
ls /etc/rancher/k3s/config.yaml.d/ 2>/dev/null && head -50 /etc/rancher/k3s/config.yaml.d/* 2>/dev/null
for key in disable tls-san node-label node-taint kubelet-arg; do
  grep -qE "^\"?$key\"?:" /etc/rancher/k3s/config.yaml && echo "key $key: present" || echo "key $key: MISSING"
done

echo; echo "=== 2. k3s restarts / node / boots"
systemctl show k3s -p ActiveState -p SubState -p ActiveEnterTimestamp -p NRestarts
journalctl -u k3s --since "$(date -d "$SINCE" '+%F %T')" --no-pager -o short-iso | grep -E 'Started k3s|Stopping k3s|Stopped k3s|Running kube-apiserver' | tail -10
$K get nodes -o wide
journalctl --list-boots --no-pager 2>/dev/null | tail -3
ls /var/lib/rancher/k3s/server/manifests/ 2>/dev/null | tr '\n' ' '; echo

echo; echo "=== 3. core recovery / migration log (current pods)"
for p in $($K -n arx-system get pods -o name | grep -E 'arx-platform-core|/core-'); do
  echo "--- $p (started $($K -n arx-system get "$p" -o jsonpath='{.status.startTime}'), image $($K -n arx-system get "$p" -o jsonpath='{.spec.containers[0].image}'))"
  $K -n arx-system logs "$p" --all-containers --tail=-1 2>/dev/null | grep -iE 'Resumed and completed|recover|K3SConfig|k3s config|INVALID_ARGUMENT|migrat|atlas' | cut -c1-400 | tail -40
done

if [ -n "$LOKI_REGEX" ]; then
  echo; echo "=== 4. Loki: core log lines matching the given regex since $SINCE"
  q="{k8s_namespace_name=\"arx-system\", service_name=~\".*core.*\"} |~ \"$LOKI_REGEX\""
  start=$(date -d "$SINCE" +%s)000000000; end=$(date +%s)000000000
  $K get --raw "/api/v1/namespaces/monitoring/services/http:loki-gateway:80/proxy/loki/api/v1/query_range?query=$(python3 -c 'import sys,urllib.parse;print(urllib.parse.quote(sys.argv[1]))' "$q")&start=$start&end=$end&limit=200&direction=forward" 2>&1 |
    python3 -c '
import json,sys
try: d=json.load(sys.stdin)
except Exception as e: print("loki query failed:", e); sys.exit(0)
rows=[]
for s in d.get("data",{}).get("result",[]):
    pod=s["stream"].get("k8s_pod_name","?")
    for ts,line in s["values"]: rows.append((ts,pod,line))
for ts,pod,line in sorted(rows): print(pod, line[:400])
print("rows:", len(rows))'
fi

echo; echo "=== 5. atlas schema revisions"
$K get clusters.postgresql.cnpg.io -A 2>/dev/null
$K get pods -A -l cnpg.io/instanceRole=primary -o custom-columns=NS:.metadata.namespace,NAME:.metadata.name --no-headers 2>/dev/null | while read -r ns pod; do
  for db in $($K -n "$ns" exec "$pod" -c postgres -- psql -U postgres -Atc "select datname from pg_database where not datistemplate" 2>/dev/null); do
    has=$($K -n "$ns" exec "$pod" -c postgres -- psql -U postgres -d "$db" -Atc "select to_regclass('atlas_schema_revisions.atlas_schema_revisions') is not null" 2>/dev/null)
    [ "$has" = t ] || continue
    echo "--- $ns/$pod db=$db atlas_schema_revisions:"
    $K -n "$ns" exec "$pod" -c postgres -- psql -U postgres -d "$db" -Atc "select version, type, applied, total, executed_at, coalesce(error,'') from atlas_schema_revisions.atlas_schema_revisions order by version" 2>&1
    [ -n "$WANT_MIGRATIONS" ] || continue
    got=$($K -n "$ns" exec "$pod" -c postgres -- psql -U postgres -d "$db" -Atc "select version from atlas_schema_revisions.atlas_schema_revisions where applied = total and coalesce(error,'') = '' and version <> '.atlas_cloud_identifiers' order by version" 2>/dev/null | tr '\n' ' ')
    # shellcheck disable=SC2086
    [ "$(echo $got)" = "$(echo $WANT_MIGRATIONS)" ] && echo "atlas revisions match WANT_MIGRATIONS: YES" || echo "atlas revisions match WANT_MIGRATIONS: NO (got: $got)"
  done
done

echo; echo "=== 6. image revisions (ardge images)"
for img in $(k3s crictl images -o json | python3 -c '
import json,sys
for i in json.load(sys.stdin)["images"]:
    for t in i.get("repoTags") or []:
        if "ardge" in t: print(t)' | sort -u); do
  rev=$(k3s crictl inspecti -o json "$img" 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin); info=d.get("info",{}); cfg=(info.get("imageSpec") or {}).get("config",{})
st=d.get("status",{})
print((cfg.get("Labels") or {}).get("org.opencontainers.image.revision","-"), (st.get("repoDigests") or ["-"])[0].split("@")[-1][:19])' 2>/dev/null)
  echo "crictl $img $rev"
done
nerdctl --namespace default images --format '{{.Repository}}:{{.Tag}} {{.Digest}}' 2>/dev/null | grep ardge | while read -r ref dg; do
  rev=$(nerdctl image inspect "$ref" --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' 2>/dev/null)
  echo "nerdctl $ref $rev ${dg:0:19}"
done

echo; echo "=== 7. registries.yaml (credentials masked)"
ls -l --time-style=full-iso /etc/rancher/k3s/registries.yaml 2>&1
echo "sha16=$(sha256sum < /etc/rancher/k3s/registries.yaml 2>/dev/null | cut -c1-16)"
sed -E 's/((password|username|token|auth|identitytoken)[^:]*:).*/\1 <masked>/I' /etc/rancher/k3s/registries.yaml 2>/dev/null
echo "##### END"
