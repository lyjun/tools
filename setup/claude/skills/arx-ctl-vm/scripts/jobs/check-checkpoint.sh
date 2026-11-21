# Read-only post-restore checkpoint. Run as root in the guest (arx-vm checkpoint / check checkpoint).
# Parameters (optional; from the snapshot's meta.txt when run through `arx-vm checkpoint`):
#   EXPECT_VERSION  VERSION from /etc/arx-release at snapshot time (unknown/empty = not compared)
#   EXPECT_REG_SHA  sha256[:16] of registries.yaml at snapshot time ("missing" = it did not exist)
#   TEST_USER       username whose row must still be in the database
# Prints one PASS/FAIL/SKIP line per item and exits 1 when anything failed.
set -u
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
K=kubectl; command -v kubectl >/dev/null || K="k3s kubectl"
EXPECT_VERSION=${EXPECT_VERSION:-}; EXPECT_REG_SHA=${EXPECT_REG_SHA:-}; TEST_USER=${TEST_USER:-}
fails=0
res() { echo "$1 $2"; [ "$1" != FAIL ] || fails=$((fails + 1)); }
echo "##### checkpoint $(hostname) $(date '+%F %T')"

v=$(sed -n 's/^VERSION=//p' /etc/arx-release | tr -d '"')
case $EXPECT_VERSION in
  ''|unknown) res SKIP "version: $v (nothing recorded to compare)" ;;
  "$v") res PASS "version: $v" ;;
  *) res FAIL "version: $v, snapshot had $EXPECT_VERSION" ;;
esac

hr=$($K get hr -A --no-headers 2>&1 | awk '$4!="True"{print $1"/"$2}')
nhr=$($K get hr -A --no-headers 2>/dev/null | grep -c .)
if [ "$nhr" -gt 0 ] && [ -z "$hr" ]; then res PASS "HelmRelease: all $nhr Ready"; else res FAIL "HelmRelease ($nhr): not Ready: $(echo $hr)"; fi
ks=$($K get ks -A --no-headers 2>&1 | awk '$4!="True"{print $1"/"$2}')
nks=$($K get ks -A --no-headers 2>/dev/null | grep -c .)
if [ "$nks" -gt 0 ] && [ -z "$ks" ]; then res PASS "Kustomization: all $nks Ready"; else res FAIL "Kustomization ($nks): not Ready: $(echo $ks)"; fi

R=/etc/rancher/k3s/registries.yaml
rs=$(sha256sum < "$R" 2>/dev/null | cut -c1-16); rs=${rs:-missing}
case $EXPECT_REG_SHA in
  ''|unknown) [ "$rs" != missing ] && res PASS "registries.yaml present (sha16 $rs; nothing recorded to compare)" || res FAIL "registries.yaml missing" ;;
  "$rs") res PASS "registries.yaml sha16 $rs, same as at snapshot" ;;
  *) res FAIL "registries.yaml sha16 $rs, snapshot had $EXPECT_REG_SHA" ;;
esac

cn=$($K get clusters.postgresql.cnpg.io -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name}|{.status.phase}|{.status.readyInstances}|{.status.instances}{"\n"}{end}' 2>&1)
if [ -z "$cn" ]; then res FAIL "CNPG: no cluster"; fi
while IFS='|' read -r name phase ready inst; do
  [ -n "$name" ] || continue
  if [ "$phase" = "Cluster in healthy state" ] && [ "$ready" = "$inst" ]; then res PASS "CNPG $name: $phase, $ready/$inst ready"
  else res FAIL "CNPG $name: phase='$phase' ready=$ready/$inst"; fi
done <<<"$cn"

if [ -z "$TEST_USER" ]; then
  res SKIP "test user: none given (--user <name>)"
else
  case $TEST_USER in *[!a-z0-9._-]*) echo "bad TEST_USER"; exit 2 ;; esac
  read -r NS PRI <<<"$($K get clusters.postgresql.cnpg.io -A -o jsonpath='{range .items[*]}{.metadata.namespace} {.status.currentPrimary}{"\n"}{end}' | head -1)"
  q() { $K -n "$NS" exec "$PRI" -c postgres -- psql -X -At -d arx_db -c "$1" 2>/dev/null; }
  n=0
  for t in $(q "select table_schema||'.'||table_name from information_schema.columns where column_name='username' and table_schema not in ('pg_catalog','information_schema')"); do
    c=$(q "select count(*) from \"${t%%.*}\".\"${t#*.}\" where username='$TEST_USER'")
    case $c in ''|*[!0-9]*) echo "  $t: query failed"; continue ;; esac
    n=$((n + c)); [ "$c" = 0 ] || echo "  $t: $c row(s)"
  done
  [ "$n" -gt 0 ] && res PASS "test user $TEST_USER: $n row(s) in arx_db" || res FAIL "test user $TEST_USER: no row in arx_db"
fi

[ "$fails" = 0 ] && echo "CHECKPOINT PASS" || { echo "CHECKPOINT FAIL ($fails)"; exit 1; }
