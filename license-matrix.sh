#!/usr/bin/env bash
# End-to-end license matrix for the Crosswalk plugins (CWDI-167, epic CWDI-158).
#
#   ./license-matrix.sh --runtime <pentaho-kettle checkout with the plugin-licensing runtime built>
#                       [--pdi <stock PDI data-integration dir>] [--dev <folder with the plugin repos>]
#                       [--work <scratch dir>] [--offline]
#
# Builds every plugin's feat/license-entitlement branch in temporary git worktrees (your checkouts are not touched),
# makes two private copies of the PDI you name (one with the licensing runtime added, one without = PDI CE) and
# installs the licensed builds there, issues test activations with the runtime's DEVELOPMENT key, then checks:
#   * real runs (Pan/Kitchen) for every license state: run in full when licensed (and warn when the license ends
#     within 30 days), refuse before any output otherwise, refuse on PDI CE;
#   * preview runs (Spoon's preview path, Trans.setPreview): full when licensed, 100 rows when not (also on PDI CE),
#     refused for steps that write files or capture changes.
# Nothing is installed into the PDI you point at. Exit code 0 when every check passes.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
DEV="$(cd "$HERE/.." && pwd)"
PDI="${PDI_HOME:-$HOME/Downloads/pdi-ce-10.1-S/data-integration}"
RUNTIME=""; WORK=""; ONLINE=1
while [ $# -gt 0 ]; do
  case "$1" in
    --runtime) RUNTIME="$2"; shift 2 ;;
    --pdi) PDI="$2"; shift 2 ;;
    --dev) DEV="$2"; shift 2 ;;
    --work) WORK="$2"; shift 2 ;;
    --offline) ONLINE=0; shift ;;
    -h|--help) sed -n '2,17p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1 (see --help)"; exit 2 ;;
  esac
done
[ -n "$RUNTIME" ] || { echo "--runtime <pentaho-kettle checkout> is required (see --help)"; exit 2; }
RT_JAR=$(ls "$RUNTIME"/license/target/kettle-license-*.jar 2>/dev/null | grep -v sources | head -1)
IS_JAR=$(ls "$RUNTIME"/license-issuer/target/kettle-license-issuer-*.jar 2>/dev/null | grep -v sources | head -1)
DEV_KEY="$RUNTIME/license/src/test/resources/org/pentaho/di/license/dev-private-key.der"
for f in "$RT_JAR" "$IS_JAR" "$DEV_KEY" "$PDI/pan.sh"; do
  [ -n "$f" ] && [ -e "$f" ] || { echo "Missing: ${f:-runtime jars (build license and license-issuer in $RUNTIME)}"; exit 2; }
done
WORK="${WORK:-$HERE/license-matrix-work}"
LOGS="$HERE/single-node-logs/license-matrix-$(date +%Y%m%d-%H%M%S)"
rm -rf "$WORK"; mkdir -p "$WORK" "$LOGS"
PLUGINS="parquet-plugin data-masking-plugin data-profiling-plugin rest-api-plugin secrets-manager-plugin data-quality-plugin cdc-plugin"
PASSED=0; FAILED=0; SKIPPED=0; RESULTS=()
green() { printf '\033[32m%s\033[0m' "$1"; }
red() { printf '\033[31m%s\033[0m' "$1"; }
record() {
  case "$1" in
    PASS) PASSED=$((PASSED + 1)); RESULTS+=("$(green PASS)  $2${3:+  ($3)}") ;;
    FAIL) FAILED=$((FAILED + 1)); RESULTS+=("$(red FAIL)  $2${3:+  ($3)}") ;;
    SKIP) SKIPPED=$((SKIPPED + 1)); RESULTS+=("SKIP  $2${3:+  ($3)}") ;;
  esac
  printf '   %s %s%s\n' "$1" "$2" "${3:+  ($3)}"
}
MOCK_PID=""
cleanup() {
  [ -n "$MOCK_PID" ] && kill "$MOCK_PID" 2>/dev/null
  for r in $PLUGINS; do git -C "$DEV/$r" worktree remove --force "$WORK/src/$r" >/dev/null 2>&1; done
}
trap cleanup EXIT
rows() { [ -f "$1" ] && echo $(( $(wc -l < "$1") - 1 )) || echo 0; }

# ---------------------------------------------------------------- build the licensed branches
echo "== Build feat/license-entitlement (worktrees in $WORK/src)"
for r in $PLUGINS; do
  git -C "$DEV/$r" worktree add --detach "$WORK/src/$r" feat/license-entitlement >/dev/null 2>&1 \
    || { record FAIL "worktree $r"; continue; }
  extra=""
  [ "$r" = parquet-plugin ] && [ "$(uname -s)-$(uname -m)" = Darwin-arm64 ] && \
    extra="-Dduckdb.platform.linux_amd64=false -Dduckdb.platform.linux_arm64=false -Dduckdb.platform.windows_amd64=false"
  if ( cd "$WORK/src/$r" && mvn -q -o package -DskipTests $extra ) > "$LOGS/build-$r.log" 2>&1; then
    record PASS "build $r ($(git -C "$WORK/src/$r" log --oneline -1 | cut -c1-7))"
  else record FAIL "build $r" "see $LOGS/build-$r.log"; fi
done

# ---------------------------------------------------------------- two private PDIs
echo "== PDI copies: licensed (runtime added) and CE (no runtime)"
for v in licensed ce; do
  cp -c -R "$PDI" "$WORK/pdi-$v" 2>/dev/null || cp -R "$PDI" "$WORK/pdi-$v"
  for r in $PLUGINS; do
    rm -rf "$WORK/pdi-$v/plugins/$r"
    unzip -q "$WORK/src/$r"/target/"$r"-*.zip -d "$WORK/pdi-$v/plugins" 2>/dev/null
  done
done
rm -f "$WORK"/pdi-ce/lib/kettle-license-*.jar
# the preview harness loads only the Crosswalk plugins (PDI's OSGi-era plugins need Spoon's environment)
for v in licensed ce; do
  mkdir -p "$WORK/harness-plugins-$v"
  for r in $PLUGINS; do ln -s "$WORK/pdi-$v/plugins/$r" "$WORK/harness-plugins-$v/$r"; done
done
cp "$RT_JAR" "$WORK/pdi-licensed/lib/"
mkdir -p "$WORK/kettle-home"

# ---------------------------------------------------------------- test activations
echo "== Test activations (development key, bound to this machine)"
java -cp "$RT_JAR:$IS_JAR" "$HERE/license-e2e/IssueTestLicenses.java" "$DEV_KEY" "$WORK/licenses" > "$LOGS/licenses.log" 2>&1 \
  || { echo "could not issue licenses; see $LOGS/licenses.log"; exit 1; }
mkdir -p "$WORK/licenses/none"   # no license file at all

# ---------------------------------------------------------------- samples (private copies; outputs stay in $WORK)
# same <repo>/samples layout as the source: some samples read ../../parquet-plugin/samples/data
for r in $PLUGINS; do mkdir -p "$WORK/repos/$r" && cp -R "$WORK/src/$r/samples" "$WORK/repos/$r/samples"; done
S_PQ="$WORK/repos/parquet-plugin/samples"; S_MASK="$WORK/repos/data-masking-plugin/samples"
S_PROF="$WORK/repos/data-profiling-plugin/samples"; S_DQ="$WORK/repos/data-quality-plugin/samples"
S_REST="$WORK/repos/rest-api-plugin/samples"; S_SEC="$WORK/repos/secrets-manager-plugin/samples"
S_CDC="$WORK/repos/cdc-plugin/samples"
VAULT_PORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
( cd "$WORK/src/secrets-manager-plugin" && mvn -q -o test-compile >/dev/null 2>&1 \
  && java -cp target/test-classes com.crosswalkdata.di.job.entries.secrets.MockVault "$VAULT_PORT" ) > "$LOGS/mock-vault.log" 2>&1 &
MOCK_PID=$!

tidy() { rm -rf "$S_PQ/out" "$S_PQ/output" "$S_MASK/output" "$S_PROF/output" "$S_DQ/output" "$S_REST/output" "$S_SEC/output" "$S_CDC/output" "$S_CDC/state"; }
pan() { # pan <pdi> <license> <log> <ktr|kjb> [args]
  local pdi=$1 lic=$2 log=$3 file=$4; shift 4
  local tool=pan.sh; [ "${file##*.}" = kjb ] && tool=kitchen.sh
  ( cd "$pdi" && KETTLE_HOME="$WORK/kettle-home" HELIX_LICENSE_FILE="$lic" ./$tool -file="$file" -level=Basic "$@" ) > "$LOGS/$log.log" 2>&1
}

# Real runs: name | file | args | output that proves it ran | expected rows (or "file")
REAL=(
  "Parquet Output|$S_PQ/write-sample.ktr||$S_PQ/out/sales.parquet|file"
  "Parquet Input + DuckDB SQL|$S_PQ/04-customer-rfm-segmentation.ktr||$S_PQ/output/customer_rfm.csv|500"
  "Data Masking|$S_MASK/mask-customers-for-test-environment.ktr|-param:MASKING_KEY=demo-key-123|$S_MASK/output/customers_masked.csv|500"
  "Data Profiling|$S_PROF/profile-incoming-orders.ktr||$S_PROF/output/orders_profile.csv|file"
  "Data Quality + Schema Drift|$S_DQ/validate-incoming-orders.ktr||$S_DQ/output/order_issues.csv|341"
  "Load Secrets (job)|$S_SEC/load-secrets-then-run.kjb|-param:VAULT_ADDR=http://127.0.0.1:$VAULT_PORT -param:VAULT_TOKEN=dev-token|$S_SEC/output/credentials_check.csv|file"
)
[ $ONLINE -eq 1 ] && REAL+=("REST API Input|$S_REST/load-products-from-rest-api.ktr||$S_REST/output/products.csv|194")

real_run() { # real_run <state> <pdi> <expect: allow|warn|deny|nort>
  local state=$1 pdi=$2 expect=$3 entry
  for entry in "${REAL[@]}"; do
    IFS='|' read -r name file args proof want <<< "$entry"
    tidy
    local log="real-$(basename "$pdi")-$state-$(echo "$name" | tr -c 'A-Za-z0-9' '-')"
    # shellcheck disable=SC2086
    pan "$pdi" "$WORK/licenses/$state/license" "$log" "$file" $args; local rc=$?
    local got="none"; [ -f "$proof" ] && got=$([ "$want" = file ] && echo file || rows "$proof")
    local label="real  $(printf '%-9s %-12s' "$(basename "$pdi" | sed 's/pdi-//')" "$state") $name"
    case $expect in
      allow|warn)
        if [ $rc -eq 0 ] && [ "$got" = "$want" ]; then
          if [ $expect = warn ] && ! grep -q 'license.*ends on' "$LOGS/$log.log"; then
            record FAIL "$label" "ran, but no renewal warning in the log"
          else record PASS "$label" "ran in full${expect:+$([ $expect = warn ] && echo ', renewal warning logged')}"; fi
        else record FAIL "$label" "exit $rc, output $got (want $want); $LOGS/$log.log"; fi ;;
      deny)
        if [ $rc -ne 0 ] && [ "$got" = none ] && grep -q 'cannot run' "$LOGS/$log.log"; then
          record PASS "$label" "refused before any output"
        else record FAIL "$label" "exit $rc, output $got; $LOGS/$log.log"; fi ;;
      nort)
        if [ $rc -ne 0 ] && [ "$got" = none ] && grep -q 'does not include plugin licensing' "$LOGS/$log.log"; then
          record PASS "$label" "refused: PDI without the licensing runtime"
        else record FAIL "$label" "exit $rc, output $got; $LOGS/$log.log"; fi ;;
    esac
  done
  # CDC: the license is checked before any database is contacted, so refusals need no database
  if [ "$expect" = deny ] || [ "$expect" = nort ]; then
    tidy
    local log="real-$(basename "$pdi")-$state-cdc"
    pan "$pdi" "$WORK/licenses/$state/license" "$log" "$S_CDC/capture-customer-changes.ktr" \
      -param:CDC_HOST=127.0.0.1 -param:CDC_PORT=1 -param:CDC_PASSWORD=x; local rc=$?
    local want='cannot run'; [ "$expect" = nort ] && want='does not include plugin licensing'
    if [ $rc -ne 0 ] && grep -q "$want" "$LOGS/$log.log" && ! grep -q 'Starting change data capture' "$LOGS/$log.log"; then
      record PASS "real  $(printf '%-9s %-12s' "$(basename "$pdi" | sed 's/pdi-//')" "$state") CDC Input" "refused before connecting"
    else record FAIL "real  $state CDC Input" "exit $rc; $LOGS/$log.log"; fi
  fi
}

# Preview runs through Spoon's preview path
javac -nowarn -d "$WORK/harness" -cp "$PDI/classes:$PDI/lib/*" "$HERE/license-e2e/PreviewRun.java" > "$LOGS/harness.log" 2>&1 \
  || { echo "could not compile the preview harness; see $LOGS/harness.log"; exit 1; }
OPENS=(); for p in java.base/java.lang java.base/java.lang.reflect java.base/java.io java.base/java.net java.base/java.nio \
  java.base/java.math java.base/java.security java.base/java.util java.base/sun.nio.ch java.base/sun.net.www.protocol.jar \
  java.base/sun.net.www.protocol.file java.base/sun.reflect.misc java.management/javax.management; do OPENS+=("--add-opens=$p=ALL-UNNAMED"); done
preview() { # preview <pdi> <state> <log> <ktr> <step> [NAME=value]
  local pdi=$1 state=$2 log=$3 ktr=$4 step=$5; shift 5
  ( cd "$WORK/harness" && KETTLE_HOME="$WORK/kettle-home" HELIX_LICENSE_FILE="$WORK/licenses/$state/license" \
    java "${OPENS[@]}" -Djava.locale.providers=COMPAT,SPI -DKETTLE_PLUGIN_BASE_FOLDERS="$WORK/harness-plugins-${pdi##*/pdi-}" \
    -cp "$pdi/classes:$pdi/lib/*:$WORK/harness" PreviewRun "$ktr" "$step" "$@" ) > "$LOGS/$log.log" 2>&1
  grep -m1 '^PREVIEW' "$LOGS/$log.log"
}
# name | ktr | step | params | licensed rows | how to read a capped result ("rows" or "profile")
PREV=(
  "Parquet Input|$S_PQ/04-customer-rfm-segmentation.ktr|Read customers||500|rows"
  "DuckDB SQL|$S_PQ/04-customer-rfm-segmentation.ktr|RFM scoring (SQL)||500|rows"
  "Data Masking|$S_MASK/mask-customers-for-test-environment.ktr|Mask personal data|MASKING_KEY=demo-key-123|500|rows"
  "Data Quality Rules|$S_DQ/validate-incoming-orders.ktr|Check quality rules||30000|rows"
  "Schema Drift Guard|$S_DQ/validate-incoming-orders.ktr|Check schema contract||30000|rows"
  "Data Profiling|$S_PROF/profile-incoming-orders.ktr|Profile every field||30000|profile"
)
preview_run() { # preview_run <state> <pdi> <expect: full|capped>
  local state=$1 pdi=$2 expect=$3 entry
  local who; who=$(printf '%-9s %-12s' "$(basename "$pdi" | sed 's/pdi-//')" "$state")
  for entry in "${PREV[@]}"; do
    IFS='|' read -r name ktr step params full how <<< "$entry"
    tidy
    local out; out=$(preview "$pdi" "$state" "prev-$(basename "$pdi")-$state-$(echo "$name" | tr -c 'A-Za-z0-9' '-')" "$ktr" "$step" $params)
    local n; n=$(echo "$out" | sed -n 's/^PREVIEW rows=\([0-9]*\).*/\1/p')
    [ "$how" = profile ] && n=$(echo "$out" | sed -n 's/^PREVIEW rows=[0-9]* first=[^,]*,[^,]*,\([0-9]*\),.*/\1/p') # rows profiled
    local want=$full; [ "$expect" = capped ] && want=100
    if [ "$n" = "$want" ]; then record PASS "prev  $who $name" "$n rows$([ "$expect" = capped ] && echo ' (capped)')"
    else record FAIL "prev  $who $name" "got '${out:-nothing}', want $want rows"; fi
  done
  # side-effect steps: no capped preview without a license
  if [ "$expect" = capped ]; then
    tidy
    local out; out=$(preview "$pdi" "$state" "prev-$(basename "$pdi")-$state-parquet-output" "$S_PQ/write-sample.ktr" "DuckDB Parquet Output")
    if echo "$out" | grep -q 'refused' && [ ! -e "$S_PQ/out/sales.parquet" ]; then record PASS "prev  $who Parquet Output" "refused, no file"
    else record FAIL "prev  $who Parquet Output" "got '${out:-nothing}'"; fi
    out=$(preview "$pdi" "$state" "prev-$(basename "$pdi")-$state-cdc" "$S_CDC/capture-customer-changes.ktr" "Read customer changes" CDC_HOST=127.0.0.1 CDC_PORT=1 CDC_PASSWORD=x)
    if echo "$out" | grep -q 'refused'; then record PASS "prev  $who CDC Input" "refused before connecting"
    else record FAIL "prev  $who CDC Input" "got '${out:-nothing}'"; fi
  fi
}

L="$WORK/pdi-licensed"; C="$WORK/pdi-ce"
echo "== Real runs (Pan / Kitchen)"
real_run valid "$L" allow
real_run expiring "$L" warn
for s in none core-only other-plugin expired; do real_run $s "$L" deny; done
real_run valid "$C" nort
echo "== Preview runs (Spoon's preview path)"
preview_run valid "$L" full
for s in none expired; do preview_run $s "$L" capped; done
preview_run valid "$C" capped

echo
echo "== Summary"
for r in "${RESULTS[@]}"; do printf '   %b\n' "$r"; done
printf '\n   %s passed, %s failed, %s skipped. Logs: %s\n' "$PASSED" "$FAILED" "$SKIPPED" "$LOGS"
[ $FAILED -eq 0 ]
