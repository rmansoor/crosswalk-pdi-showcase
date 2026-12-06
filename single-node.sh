#!/usr/bin/env bash
# Builds, installs and verifies the Crosswalk PDI plugins on a single machine (macOS or Linux).
#
#   ./single-node.sh [--pdi <data-integration dir>] [--dev <folder with the plugin repos>]
#                    [--skip-build] [--skip-tests] [--offline] [--all-platforms] [--keep-output]
#                    [--no-docker] [--cdc-all] [--any-branch] [--licensed <runtime checkout>]
#
#   --pdi            PDI 10.x data-integration folder (default: $PDI_HOME or ~/Downloads/pdi-ce-10.1-S/data-integration)
#   --dev            folder holding the repos (default: the parent of this script's folder)
#   --skip-build     install and verify the zips that are already built
#   --skip-tests     build without running the unit tests
#   --offline        skip the checks that call the public test API https://dummyjson.com
#   --all-platforms  bundle DuckDB's Delta/Iceberg extensions for every platform (default: this machine only)
#   --keep-output    keep the files the samples write (default: removed after checking)
#   --no-docker      skip the CDC checks (they start a throwaway PostgreSQL container when Docker is available)
#   --cdc-all        also test CDC on MySQL 8 and SQL Server 2022 in throwaway containers (SQL Server is a
#                    1.5 GB image, emulated on Apple silicon; needs Maven)
#   --licensed <dir> run the license matrix instead (license-matrix.sh): the feat/license-entitlement builds on
#                    private copies of this PDI with and without the licensing runtime from <dir>, every license
#                    state, real runs and previews. Nothing is installed into --pdi.
#   --any-branch     build the repos on whatever branch is checked out (default: stop unless all are on main;
#                    the license-gated feat/license-entitlement builds refuse to run on a PDI without licensing)
#
# Exit code 0 when every check passes. Logs: <showcase>/single-node-logs/<timestamp>/.

set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
DEV="$(cd "$HERE/.." && pwd)"
PDI="${PDI_HOME:-$HOME/Downloads/pdi-ce-10.1-S/data-integration}"
BUILD=1; TESTS=1; ONLINE=1; ALL_PLATFORMS=0; KEEP=0; DOCKER=1; CDC_ALL=0; ANY_BRANCH=0; LICENSED=""
while [ $# -gt 0 ]; do
  case "$1" in
    --pdi) PDI="$2"; shift 2 ;;
    --dev) DEV="$2"; shift 2 ;;
    --skip-build) BUILD=0; shift ;;
    --skip-tests) TESTS=0; shift ;;
    --offline) ONLINE=0; shift ;;
    --all-platforms) ALL_PLATFORMS=1; shift ;;
    --keep-output) KEEP=1; shift ;;
    --no-docker) DOCKER=0; shift ;;
    --cdc-all) CDC_ALL=1; shift ;;
    --any-branch) ANY_BRANCH=1; shift ;;
    --licensed) LICENSED="$2"; shift 2 ;;
    -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1 (see --help)"; exit 2 ;;
  esac
done

if [ -n "$LICENSED" ]; then
  extra=(); [ $ONLINE -eq 0 ] && extra+=(--offline)
  exec "$HERE/license-matrix.sh" --runtime "$LICENSED" --pdi "$PDI" --dev "$DEV" ${extra[@]+"${extra[@]}"}
fi

PLUGINS="parquet-plugin data-masking-plugin data-profiling-plugin rest-api-plugin secrets-manager-plugin data-quality-plugin cdc-plugin"
LOGS="$HERE/single-node-logs/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$LOGS"
PASSED=0; FAILED=0; SKIPPED=0; RESULTS=()
MOCK_PID=""

green() { printf '\033[32m%s\033[0m' "$1"; }
red() { printf '\033[31m%s\033[0m' "$1"; }
step() { printf '\n== %s\n' "$1"; }
record() { # record <PASS|FAIL|SKIP> <name> [detail]
  case "$1" in
    PASS) PASSED=$((PASSED + 1)); RESULTS+=("$(green PASS)  $2${3:+  ($3)}") ;;
    FAIL) FAILED=$((FAILED + 1)); RESULTS+=("$(red FAIL)  $2${3:+  ($3)}") ;;
    SKIP) SKIPPED=$((SKIPPED + 1)); RESULTS+=("SKIP  $2${3:+  ($3)}") ;;
  esac
  printf '   %s %s%s\n' "$1" "$2" "${3:+  ($3)}"
}
PG_CONTAINER=""; DB_CONTAINERS=""
cleanup() {
  [ -n "$MOCK_PID" ] && kill "$MOCK_PID" 2>/dev/null
  for c in $PG_CONTAINER $DB_CONTAINERS; do docker rm -f "$c" >/dev/null 2>&1; done
}
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'; }
# Docker Desktop's credential helper is needed to pull images but is not always on the PATH of a script
[ -d /Applications/Docker.app/Contents/Resources/bin ] && PATH="$PATH:/Applications/Docker.app/Contents/Resources/bin"
trap cleanup EXIT

lines() { [ -f "$1" ] && wc -l < "$1" | tr -d ' ' || echo 0; } # data rows = lines - 1 (header)
rows() { local n; n=$(lines "$1"); [ "$n" -gt 0 ] && echo $((n - 1)) || echo 0; }

# ---------------------------------------------------------------- preflight
step "Preflight"
fail_pre() { echo "   $(red ERROR) $1"; exit 1; }
command -v java >/dev/null || fail_pre "java is not on the PATH (PDI 10.x needs Java 17 or 21)"
command -v python3 >/dev/null || fail_pre "python3 is needed for the hash check"
[ $BUILD -eq 1 ] && ! command -v mvn >/dev/null && fail_pre "mvn is not on the PATH (or use --skip-build)"
[ -x "$PDI/pan.sh" ] && [ -x "$PDI/kitchen.sh" ] || fail_pre "No PDI at $PDI (pass --pdi <data-integration folder>)"
JAVA_MAJOR=$(java -version 2>&1 | awk -F'"' '/version/ {split($2, v, "."); print (v[1] == "1" ? v[2] : v[1])}')
echo "   PDI:  $PDI"
echo "   Repos: $DEV"
echo "   Java: $JAVA_MAJOR    Logs: $LOGS"
for r in $PLUGINS crosswalk-pdi-showcase; do
  [ -d "$DEV/$r" ] || fail_pre "Missing repo $DEV/$r"
done
for r in $PLUGINS; do
  branch=$(git -C "$DEV/$r" branch --show-current 2>/dev/null)
  if [ "$branch" != "main" ]; then
    echo "   WARNING: $r is on '$branch', not main. License-pilot builds refuse to run on a PDI without the"
    echo "            plugin-licensing runtime; switch to main for stock PDI."
  fi
done

# ---------------------------------------------------------------- branches
if [ $BUILD -eq 1 ] && [ $ANY_BRANCH -eq 0 ]; then
  off_main=""
  for r in $PLUGINS; do
    b=$(git -C "$DEV/$r" branch --show-current 2>/dev/null)
    [ "$b" != "main" ] && off_main="$off_main $r($b)"
  done
  [ -n "$off_main" ] && fail_pre "not on main:$off_main. Check out main, or pass --any-branch to build them as they are"
fi

# ---------------------------------------------------------------- build
if [ $BUILD -eq 1 ]; then
  step "Build"
  MVN_ARGS="-q package"
  [ $TESTS -eq 0 ] && MVN_ARGS="$MVN_ARGS -DskipTests"
  PARQUET_ARGS=""
  if [ $ALL_PLATFORMS -eq 0 ]; then
    case "$(uname -s)-$(uname -m)" in
      Darwin-arm64) KEEP_PLATFORM=osx_arm64 ;;
      Linux-x86_64) KEEP_PLATFORM=linux_amd64 ;;
      Linux-aarch64|Linux-arm64) KEEP_PLATFORM=linux_arm64 ;;
      *) KEEP_PLATFORM="" ;;
    esac
    if [ -n "$KEEP_PLATFORM" ]; then
      for p in osx_arm64 linux_amd64 linux_arm64 windows_amd64; do
        [ "$p" != "$KEEP_PLATFORM" ] && PARQUET_ARGS="$PARQUET_ARGS -Dduckdb.platform.$p=false"
      done
      echo "   DuckDB extensions for $KEEP_PLATFORM only (use --all-platforms for every platform)"
    fi
  fi
  for r in $PLUGINS; do
    extra=""; [ "$r" = "parquet-plugin" ] && extra="$PARQUET_ARGS"
    if ( cd "$DEV/$r" && rm -rf target && mvn $MVN_ARGS $extra ) > "$LOGS/build-$r.log" 2>&1; then
      tests=$(grep -h 'Tests run:' "$DEV/$r"/target/surefire-reports/*.txt 2>/dev/null | awk -F'[:,]' '{s+=$2} END {print s+0}')
      record PASS "build $r" "$(git -C "$DEV/$r" branch --show-current), $([ $TESTS -eq 1 ] && echo "$tests unit tests" || echo "tests skipped")"
    else
      record FAIL "build $r" "see $LOGS/build-$r.log"
    fi
  done
fi

# ---------------------------------------------------------------- install
step "Install into $PDI/plugins"
for r in $PLUGINS; do
  zip=$(ls "$DEV/$r"/target/"$r"-*.zip 2>/dev/null | head -1)
  if [ -z "$zip" ]; then record FAIL "install $r" "no zip; build it first"; continue; fi
  rm -rf "$PDI/plugins/$r" && unzip -q "$zip" -d "$PDI/plugins" && record PASS "install $r" "$(du -sh "$PDI/plugins/$r" | cut -f1)"
done

# ---------------------------------------------------------------- mock Vault
step "Mock Vault"
VAULT_PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
java -cp "$DEV/secrets-manager-plugin/target/test-classes" com.crosswalkdata.di.job.entries.secrets.MockVault "$VAULT_PORT" \
  > "$LOGS/mock-vault.log" 2>&1 &
MOCK_PID=$!
for _ in $(seq 1 30); do curl -s -o /dev/null "http://127.0.0.1:$VAULT_PORT/" && break; sleep 0.3; done
if kill -0 "$MOCK_PID" 2>/dev/null; then echo "   http://127.0.0.1:$VAULT_PORT (token dev-token)"; else record FAIL "mock Vault" "see $LOGS/mock-vault.log"; fi

# ---------------------------------------------------------------- run helpers
pan() { # pan <log name> <ktr> [pan args...]
  local name="$1" file="$2"; shift 2
  ( cd "$PDI" && ./pan.sh -file="$file" -level=Basic "$@" ) > "$LOGS/$name.log" 2>&1
}
kitchen() {
  local name="$1" file="$2"; shift 2
  ( cd "$PDI" && ./kitchen.sh -file="$file" -level=Basic "$@" ) > "$LOGS/$name.log" 2>&1
}
expect_rows() { # expect_rows <name> <csv> <expected data rows> <pan exit code>
  local got; got=$(rows "$2")
  if [ "$4" -eq 0 ] && [ "$got" -eq "$3" ]; then record PASS "$1" "$got rows"; else record FAIL "$1" "exit $4, $got rows, expected $3; see $LOGS"; fi
}

# ---------------------------------------------------------------- parquet-plugin samples
step "parquet-plugin samples"
PS="$DEV/parquet-plugin/samples"
rm -rf "$PS/out" "$PS/output"
pan pq-write "$PS/write-sample.ktr"; rc=$?
pan pq-read "$PS/read-sample.ktr" -param:LIMIT=5; rc2=$?
if [ $rc -eq 0 ] && [ $rc2 -eq 0 ] && grep -q 'DuckDB Parquet Input.0 - Finished processing (I=5' "$LOGS/pq-read.log"; then
  record PASS "Parquet write 100,000 rows and read back" "$(du -h "$PS/out/sales.parquet" | cut -f1) ZSTD"
else record FAIL "Parquet write/read" "exit $rc/$rc2; see $LOGS"; fi
pan pq-01 "$PS/01-monthly-revenue-report.ktr"; expect_rows "01 monthly revenue report" "$PS/output/revenue_by_month_country_segment.csv" 72 $?
pan pq-02 "$PS/02-curate-orders-for-analytics.ktr"; rc=$?
[ $rc -eq 0 ] && [ -f "$PS/output/curated/orders_enriched.parquet" ] && record PASS "02 curate orders (Parquet Output)" || record FAIL "02 curate orders" "exit $rc"
pan pq-03 "$PS/03-order-data-quality-gate.ktr"; expect_rows "03 data quality gate (rejected lines)" "$PS/output/rejected_order_lines.csv" 406 $?
pan pq-04 "$PS/04-customer-rfm-segmentation.ktr"; expect_rows "04 RFM segmentation (DuckDB SQL)" "$PS/output/customer_rfm.csv" 500 $?
pan pq-05 "$PS/05-top-products-per-country.ktr"; expect_rows "05 top products (DuckDB SQL over files)" "$PS/output/top_products_per_country.csv" 24 $?
pan pq-06 "$PS/06-revenue-by-country-query-builder.ktr"; expect_rows "06 revenue by country (query builder SQL)" "$PS/output/revenue_by_country_segment_built.csv" 24 $?

# ---------------------------------------------------------------- other plugin samples
step "Other plugin samples"
MS="$DEV/data-masking-plugin/samples"; rm -rf "$MS/output"
pan mask "$MS/mask-customers-for-test-environment.ktr" -param:MASKING_KEY=demo-key-123; rc=$?
expected_key=$(python3 -c "import hmac,hashlib;print(hmac.new(b'demo-key-123', b'1', hashlib.sha256).hexdigest()[:16])")
first_key=$(sed -n 2p "$MS/output/customers_masked.csv" 2>/dev/null | cut -d, -f1)
if [ $rc -eq 0 ] && [ "$(rows "$MS/output/customers_masked.csv")" -eq 500 ] && [ "$first_key" = "$expected_key" ]; then
  record PASS "Data Masking (500 customers, hash = independent HMAC)" "$first_key"
else record FAIL "Data Masking" "exit $rc, key $first_key vs $expected_key"; fi
pan mask-nokey "$MS/mask-customers-for-test-environment.ktr"; rc=$?
[ $rc -ne 0 ] && grep -q 'need a secret key' "$LOGS/mask-nokey.log" && record PASS "Data Masking refuses to run without a key" || record FAIL "Data Masking without key" "exit $rc"

FS="$DEV/data-profiling-plugin/samples"; rm -rf "$FS/output"
pan profile "$FS/profile-incoming-orders.ktr"; rc=$?
if [ $rc -eq 0 ] && grep -q '^customer_id,Integer,30000,80,' "$FS/output/orders_profile.csv" 2>/dev/null; then
  record PASS "Data Profiling (9 fields; 80 missing customers found)"
else record FAIL "Data Profiling" "exit $rc"; fi

RS="$DEV/rest-api-plugin/samples"; rm -rf "$RS/output"
if [ $ONLINE -eq 1 ]; then
  pan rest "$RS/load-products-from-rest-api.ktr"; expect_rows "REST API Input (dummyjson, offset paging)" "$RS/output/products.csv" 194 $?
else record SKIP "REST API Input sample" "--offline"; fi

SS="$DEV/secrets-manager-plugin/samples"; rm -rf "$SS/output"
kitchen secrets "$SS/load-secrets-then-run.kjb" -param:VAULT_ADDR="http://127.0.0.1:$VAULT_PORT" -param:VAULT_TOKEN=dev-token; rc=$?
if [ $rc -eq 0 ] && grep -q '^etl_loader,Y,12$' "$SS/output/credentials_check.csv" 2>/dev/null && ! grep -q 'Wh-Pa55!word' "$LOGS/secrets.log"; then
  record PASS "Load Secrets from Vault (credentials reach the transformation, not the log)"
else record FAIL "Load Secrets" "exit $rc; see $LOGS/secrets.log"; fi
kitchen secrets-bad "$SS/load-secrets-then-run.kjb" -param:VAULT_ADDR="http://127.0.0.1:$VAULT_PORT" -param:VAULT_TOKEN=wrong; rc=$?
[ $rc -ne 0 ] && grep -q 'HTTP 403' "$LOGS/secrets-bad.log" && record PASS "Load Secrets fails the job on a bad token" || record FAIL "Load Secrets bad token" "exit $rc"

# ---------------------------------------------------------------- data quality
step "Data quality"
QS="$DEV/data-quality-plugin/samples"; rm -rf "$QS/output"
pan dq "$QS/validate-incoming-orders.ktr"; rc=$?
issues=$(rows "$QS/output/order_issues.csv"); valid=$(rows "$QS/output/orders_validated.csv")
if [ $rc -eq 0 ] && [ "$issues" -eq 341 ] && [ "$valid" -eq 29659 ]; then
  record PASS "Schema Drift Guard + Data Quality Rules (341 defects found)"
else record FAIL "Data quality sample" "exit $rc, $issues issues, $valid valid"; fi

# ---------------------------------------------------------------- CDC (needs Docker)
step "Change data capture"
CS="$DEV/cdc-plugin/samples"
if [ $DOCKER -eq 1 ] && docker info >/dev/null 2>&1; then
  PG_PORT=$(free_port)
  PG_CONTAINER="single-node-cdc-$$"
  docker run -d --name "$PG_CONTAINER" -e POSTGRES_USER=cdc -e POSTGRES_PASSWORD=cdcpass -e POSTGRES_DB=shop \
    -p "127.0.0.1:$PG_PORT:5432" postgres:16 -c wal_level=logical > "$LOGS/cdc-docker.log" 2>&1
  for _ in $(seq 1 60); do docker exec "$PG_CONTAINER" pg_isready -U cdc -d shop >/dev/null 2>&1 && break; sleep 1; done; sleep 2
  docker exec -i "$PG_CONTAINER" psql -U cdc -d shop -q >> "$LOGS/cdc-docker.log" 2>&1 <<'SQL'
CREATE TABLE public.customers (id int PRIMARY KEY, name text NOT NULL, email text, credit_limit numeric(12,2),
  active boolean, signup_date date, updated_at timestamp, updated_tz timestamptz);
ALTER TABLE public.customers REPLICA IDENTITY FULL;
INSERT INTO public.customers VALUES (1,'Ada Lovelace','ada@example.com',1500.25,true,'2026-01-15',now(),now()),
  (2,'Grace Hopper','grace@example.com',99999.99,true,'2025-03-09',now(),now());
SQL
  cdc() { rm -rf "$CS/output"; pan "cdc-$1" "$CS/capture-customer-changes.ktr" -param:CDC_HOST=127.0.0.1 -param:CDC_PORT="$PG_PORT" -param:CDC_PASSWORD=cdcpass; }
  rm -rf "$CS/state"
  cdc snapshot; rc=$?; ops=$(tail -n +2 "$CS/output/customer_changes.csv" 2>/dev/null | cut -d, -f9 | sort | uniq -c | awk '{print $2"="$1}' | tr '\n' ' ')
  [ $rc -eq 0 ] && [ "$ops" = "SNAPSHOT=2 " ] && record PASS "CDC initial snapshot" "$ops" || record FAIL "CDC snapshot" "exit $rc, $ops"
  docker exec "$PG_CONTAINER" psql -U cdc -d shop -q -c "INSERT INTO customers VALUES (3,'Alan Turing',NULL,10,true,NULL,NULL,NULL); UPDATE customers SET credit_limit=1 WHERE id=1; DELETE FROM customers WHERE id=2;" >> "$LOGS/cdc-docker.log" 2>&1
  cdc changes; rc=$?; ops=$(tail -n +2 "$CS/output/customer_changes.csv" 2>/dev/null | cut -d, -f9 | tr '\n' ' ')
  [ $rc -eq 0 ] && [ "$ops" = "INSERT UPDATE DELETE " ] && record PASS "CDC insert, update, delete in commit order" || record FAIL "CDC changes" "exit $rc, $ops"
  cdc resume; rc=$?; n=$(rows "$CS/output/customer_changes.csv")
  [ $rc -eq 0 ] && [ "$n" -eq 0 ] && record PASS "CDC resumes from the saved position (0 new changes)" || record FAIL "CDC resume" "exit $rc, $n rows"
  rm -rf "$CS/state"
else record SKIP "CDC checks" "Docker not available or --no-docker"; fi

# MySQL and SQL Server: cdc-plugin's database tests run the step end to end against throwaway containers,
# which the tests set up themselves (user, database, table, SQL Server CDC capture).
if [ $CDC_ALL -eq 1 ]; then
  if [ $DOCKER -eq 1 ] && docker info >/dev/null 2>&1 && command -v mvn >/dev/null; then
    MY_PORT=$(free_port); MS_PORT=$(free_port); MY_C="single-node-mysql-$$"; MS_C="single-node-mssql-$$"
    DB_CONTAINERS="$MY_C $MS_C"
    SA_PASSWORD="Sn_$(date +%s)_Aa1!"
    PLATFORM=""; [ "$(uname -m)" = "arm64" ] || [ "$(uname -m)" = "aarch64" ] && PLATFORM="--platform linux/amd64"
    echo "   starting MySQL 8 and SQL Server 2022 (the first run downloads the images)"
    docker run -d --name "$MY_C" -e MYSQL_ROOT_PASSWORD=rootpass -p "127.0.0.1:$MY_PORT:3306" mysql:8.0 --server-id=1 \
      > "$LOGS/cdc-all-docker.log" 2>&1
    docker run -d --name "$MS_C" $PLATFORM -e ACCEPT_EULA=Y -e "MSSQL_SA_PASSWORD=$SA_PASSWORD" -e MSSQL_AGENT_ENABLED=true \
      -p "127.0.0.1:$MS_PORT:1433" mcr.microsoft.com/mssql/server:2022-latest >> "$LOGS/cdc-all-docker.log" 2>&1
    ( cd "$DEV/cdc-plugin" && mvn -q test '-Dtest=MySqlCdcIT,SqlServerCdcIT' -Dsurefire.failIfNoSpecifiedTests=false \
        -Dcdc.mysql.port="$MY_PORT" -Dcdc.mysql.rootPassword=rootpass \
        -Dcdc.mssql.port="$MS_PORT" -Dcdc.mssql.saPassword="$SA_PASSWORD" ) > "$LOGS/cdc-all.log" 2>&1
    for t in MySqlCdcIT:"MySQL 8" SqlServerCdcIT:"SQL Server 2022"; do
      report="$DEV/cdc-plugin/target/surefire-reports/com.crosswalkdata.di.trans.steps.cdc.${t%%:*}.txt"
      summary=$(grep -h 'Tests run:' "$report" 2>/dev/null | head -1)
      if echo "$summary" | grep -q 'Tests run: 4, Failures: 0, Errors: 0, Skipped: 0'; then
        record PASS "CDC on ${t#*:}: Get fields, snapshot, insert/update/delete in order, idle run"
      else record FAIL "CDC on ${t#*:}" "${summary:-no result}; see $LOGS/cdc-all.log"; fi
    done
    for c in $DB_CONTAINERS; do docker rm -f "$c" >/dev/null 2>&1; done; DB_CONTAINERS=""
  else record SKIP "CDC on MySQL and SQL Server" "needs Docker and Maven"; fi
fi

# ---------------------------------------------------------------- showcase
step "Showcase"
X="$DEV/crosswalk-pdi-showcase"; rm -rf "$X/output"
pan show-02 "$X/02-lakehouse-sales-performance.ktr"; rc=$?
expect_rows "Lakehouse sales performance (Iceberg + Delta + SQL)" "$X/output/sales_performance.csv" 40 $rc
expect_rows "  declining segments routed to alerts" "$X/output/sales_alerts.csv" 10 $rc
if [ $ONLINE -eq 1 ]; then
  rm -rf "$X/output"
  kitchen show-job "$X/run-showcase.kjb" -param:VAULT_ADDR="http://127.0.0.1:$VAULT_PORT" -param:VAULT_TOKEN=dev-token; rc=$?
  profile_rows=$(awk -F, '$1 == "person_key" {print $3}' "$X/output/customers_profile.csv" 2>/dev/null)
  if [ $rc -eq 0 ] && [ "$profile_rows" = "208" ] && [ -f "$X/output/curated/customers_masked.parquet" ] \
     && ! grep -q 'showcase-masking-key-2026' "$LOGS/show-job.log"; then
    record PASS "Showcase job (Vault key -> SaaS onboarding -> lakehouse)" "208 customers"
  else record FAIL "Showcase job" "exit $rc, profile rows '$profile_rows'; see $LOGS/show-job.log"; fi
else record SKIP "Showcase job (SaaS onboarding)" "--offline"; fi

# ---------------------------------------------------------------- tidy up
if [ $KEEP -eq 0 ]; then
  rm -rf "$PS/out" "$PS/output" "$MS/output" "$FS/output" "$RS/output" "$SS/output" "$X/output" "$QS/output" "$CS/output"
fi

# ---------------------------------------------------------------- summary
step "Summary"
for r in "${RESULTS[@]}"; do printf '   %b\n' "$r"; done
printf '\n   %s passed, %s failed, %s skipped. Logs: %s\n' "$PASSED" "$FAILED" "$SKIPPED" "$LOGS"
[ $FAILED -eq 0 ]
