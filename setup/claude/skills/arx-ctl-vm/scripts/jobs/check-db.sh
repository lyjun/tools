# Read-only: registries.yaml (credentials masked), CNPG clusters, row count of every table in
# DB (default arx_db), and the rows of TEST_USER in every table with a username column.
# Run as root in the guest (arx-vm check db [--user <name>]).
set -u
export KUBECONFIG=/etc/rancher/k3s/k3s.yaml
K=kubectl; command -v kubectl >/dev/null || K="k3s kubectl"
DB=${DB:-arx_db}; TEST_USER=${TEST_USER:-}
echo "##### check db $(hostname) $(date '+%F %T')"
grep -E '^VERSION=' /etc/arx-release

echo "=== R. /etc/rancher/k3s/registries.yaml"
ls -l --time-style=full-iso /etc/rancher/k3s/registries.yaml 2>&1
echo "sha16=$(sha256sum < /etc/rancher/k3s/registries.yaml 2>/dev/null | cut -c1-16)"
sed -E 's/((password|username|token|auth|identitytoken)[^:]*:).*/\1 <masked>/I' /etc/rancher/k3s/registries.yaml 2>/dev/null

echo "=== C. CNPG clusters"
$K get clusters.postgresql.cnpg.io -A -o jsonpath='{range .items[*]}{.metadata.namespace}/{.metadata.name} phase={.status.phase} ready={.status.readyInstances}/{.status.instances} primary={.status.currentPrimary} image={.spec.imageName}{"\n"}{range .status.conditions[*]}  {.type}={.status} {.lastTransitionTime} {.reason}{"\n"}{end}{end}'

# The first cluster's primary holds $DB.
read -r NS CL PRI <<<"$($K get clusters.postgresql.cnpg.io -A -o jsonpath='{range .items[*]}{.metadata.namespace} {.metadata.name} {.status.currentPrimary}{"\n"}{end}' | head -1)"
[ -n "${PRI:-}" ] || { echo "no CNPG primary found"; exit 1; }
q() { $K -n "$NS" exec "$PRI" -c postgres -- psql -X -At -d "$DB" -c "$1" 2>&1; }
echo "=== D. $DB on $NS/$PRI (cluster $CL)"
q "select now(), pg_postmaster_start_time(), pg_database_size('$DB')"
echo "--- row count per table (schema.table count)"
q "select table_schema||'.'||table_name from information_schema.tables where table_type='BASE TABLE' and table_schema not in ('pg_catalog','information_schema') order by 1" |
  while read -r t; do
    [ -n "$t" ] || continue
    echo "$t $(q "select count(*) from \"${t%%.*}\".\"${t#*.}\"")"
  done
if [ -n "$TEST_USER" ]; then
  case $TEST_USER in *[!a-z0-9._-]*) echo "bad TEST_USER"; exit 2 ;; esac
  echo "--- tables with a username column holding $TEST_USER (secrets masked)"
  q "select table_schema||'.'||table_name from information_schema.columns where column_name='username' and table_schema not in ('pg_catalog','information_schema')" |
    while read -r t; do
      [ -n "$t" ] || continue
      echo "[$t]"
      q "select row_to_json(x) from \"${t%%.*}\".\"${t#*.}\" x where username='$TEST_USER'" |
        sed -E 's/"(password[^"]*|hash[^"]*|secret[^"]*)":"[^"]*"/"\1":"<masked>"/Ig' | cut -c1-600
    done
fi
echo "##### END"
