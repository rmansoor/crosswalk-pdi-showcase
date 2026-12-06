# Crosswalk PDI showcase

Use-case transformations and a job that combine the Crosswalk Data PDI plugins with standard PDI steps. Each is
something a data team actually runs; together they show secret handling, SaaS ingestion, privacy, data quality and
lakehouse analytics in plain PDI, with no external engines or servers.

## One command: build, install and verify everything

`single-node.sh` sets everything up on one machine (macOS or Linux) and checks it works:

```bash
./single-node.sh --pdi ~/pdi/data-integration
```

It builds the seven plugins from their `main` branches (with unit tests), installs them into that PDI's `plugins/`
folder, starts a local mock Vault, runs every plugin sample and this showcase through Pan and Kitchen, checks the
results against known-good values (row counts, an independent hash, credentials that reach the transformation but
never the log) and prints a pass/fail summary. Logs go to `single-node-logs/<timestamp>/`.

| Option | Effect |
|---|---|
| `--pdi <dir>` | PDI 10.x `data-integration` folder (default `$PDI_HOME`, else `~/Downloads/pdi-ce-10.1-S/data-integration`) |
| `--dev <dir>` | folder holding the plugin repos (default: the parent of this repo) |
| `--skip-build` | install and verify the zips already built |
| `--skip-tests` | build without unit tests |
| `--offline` | skip the checks that call the public test API dummyjson.com |
| `--all-platforms` | bundle DuckDB's Delta/Iceberg extensions for every platform (default: this machine only, much smaller) |
| `--keep-output` | keep the files the samples write |
| `--no-docker` | skip the CDC checks (otherwise they start a throwaway PostgreSQL container when Docker is available) |
| `--cdc-all` | also test CDC end to end on MySQL 8 and SQL Server 2022 in throwaway containers (the SQL Server image is about 1.5 GB and emulated on Apple silicon; needs Maven) |

It needs Java 17+, Maven (unless `--skip-build`) and python3. It replaces the seven plugin folders in the PDI you point
it at, so use a test installation.

## License matrix (licensed builds)

`license-matrix.sh` (or `single-node.sh --licensed <runtime>`) checks the license-gated builds end to end with real
activations (CWDI-167, epic CWDI-158):

```bash
./license-matrix.sh --runtime ~/Developer/pdi-entitlements-runtime   # pentaho-kettle with license + license-issuer built
```

It builds every plugin's `feat/license-entitlement` branch in temporary git worktrees (your checkouts stay as they
are), makes two private copies of the PDI (`--pdi`, default as above): one with the plugin-licensing runtime added
and one without it, standing in for PDI CE, installs the licensed builds there, and issues test activations with the
runtime's development key for: no license, core only, another plugin's grant, all seven expired, all seven valid,
and all seven ending in 10 days. Then it checks:

| | Licensed | Not licensed (none, core only, other plugin, expired) | PDI CE (no runtime) |
|---|---|---|---|
| Real runs (Pan/Kitchen) | run in full; renewal warning in the last 30 days | refused before any output | refused |
| Preview (Spoon's preview path) | full | 100 rows | 100 rows |
| Preview of Parquet Output / CDC Input | (not checked) | refused | refused |

Nothing is installed into the PDI you point at. Last run: 91/91 checks on PDI CE 10.1 (2026-12-06).

## Prerequisites

PDI 9.4+ (tested on PDI CE 10.1) with these plugins in `data-integration/plugins/`:

| Plugin | Provides |
|---|---|
| [parquet-plugin](../parquet-plugin) | DuckDB Parquet Input/Output (Parquet, Delta Lake, Iceberg), DuckDB SQL with a visual query builder ([user guide](../parquet-plugin/docs/duckdb-sql.md)) |
| [data-masking-plugin](../data-masking-plugin) | Data Masking |
| [data-profiling-plugin](../data-profiling-plugin) | Data Profiling |
| [rest-api-plugin](../rest-api-plugin) | REST API Input |
| [secrets-manager-plugin](../secrets-manager-plugin) | Load Secrets (job entry) |
| [data-quality-plugin](../data-quality-plugin) | Data Quality Rules, Schema Drift Guard |
| [cdc-plugin](../cdc-plugin) | CDC Input (PostgreSQL, MySQL, SQL Server; embedded Debezium) |

`data/` holds the sample retail data (orders as partitioned Parquet, customers as an Apache Iceberg table, products as
a Delta Lake table with two versions). Scenario 1 reads the public test API `https://dummyjson.com`. Outputs go to
`output/`.

## Scenarios

### 1. Onboard customers from a SaaS API — `01-onboard-customers-from-saas-api.ktr`

A partner shares customer records through a REST API; analytics may use them only with personal data protected.

| Step | Plugin / standard | Does |
|---|---|---|
| Read users from SaaS API | **REST API Input** | All 208 users, following offset pagination; nested JSON (`address.city`, `bank.cardNumber`) mapped to typed fields. The plaintext `password` field is never read. |
| Mask personal data | **Data Masking** | SSN → keyed hash `person_key` (joinable across loads), e-mail/phone/card/IBAN partially masked, names reduced to an initial, birth date generalized to the year, street removed, IP redacted. Key: `${MASKING_KEY}`. |
| Age band / Gender code / Load timestamp / Curated columns | Number Range, Value Mapper, Get System Info, Select Values | Enrichment and the curated column set. |
| Write curated customers | **Parquet Output** | Typed, ZSTD-compressed Parquet with explicit column types. |
| Profile the feed → CSV | **Data Profiling**, Text File Output | Completeness, distinct values, top values and patterns of what was loaded. |

```bash
./pan.sh -file=<repo>/01-onboard-customers-from-saas-api.ktr -param:MASKING_KEY=<secret>
```

### 2. Lakehouse sales performance — `02-lakehouse-sales-performance.ktr`

Finance wants month-over-month revenue by country and category, with an alert for declining segments, straight from
the lakehouse.

| Step | Plugin / standard | Does |
|---|---|---|
| Read customers (Iceberg) | **DuckDB Parquet Input**, table format ICEBERG | Reads the Iceberg table offline (bundled DuckDB extensions), even after the table folder moved. |
| Month-over-month revenue | **DuckDB SQL** | One query joins those customers with the order history (partitioned Parquet) and the product catalog (Delta Lake, latest version) and computes growth with `LAG()`. |
| Classify trend → report / alerts | Number Range, Filter Rows, Text File Output, Write to Log | Declining (< −10%), Stable, Growing; full report, plus declining segments to an alert file and the log. |

```bash
./pan.sh -file=<repo>/02-lakehouse-sales-performance.ktr
```

### 3. Orchestration with secrets — `run-showcase.kjb`

**Load Secrets** reads the masking key from HashiCorp Vault (`kv/showcase`, key `masking_key`) into `MASKING_KEY`,
then runs scenario 1 (passing the key) and scenario 2. Any failure is logged and aborts the job. Nothing secret is
stored in these files; switch the entry to AWS Secrets Manager or Azure Key Vault without touching the
transformations.

```bash
./kitchen.sh -file=<repo>/run-showcase.kjb -param:VAULT_ADDR=https://vault:8200 -param:VAULT_TOKEN=<token>
```

To try it locally without Vault, start the mock from the secrets plugin's test classes
(`java -cp target/test-classes com.crosswalkdata.di.job.entries.secrets.MockVault 8200`, token `dev-token`).

## Verified

Run on PDI CE 10.1 and checked against the same logic in SQL / Python:

* Scenario 1: 208 users, 208 distinct `person_key`s equal to an independent HMAC-SHA256 of the SSN; every card and
  phone shows only its last 4 digits, every IP is redacted, every birth date generalized; no raw personal data in the
  outputs or the profile report.
* Scenario 2: all 40 country × category segments match a direct SQL calculation exactly; the 10 declining segments
  reach the alert file and the log.
* Job: with a valid Vault token everything runs and the key never appears in the log; with an invalid token the job
  fails at Load Secrets, logs, aborts and writes nothing.

Licensed plugin builds (the `feat/license-entitlement` branches) refuse to run on a PDI without the plugin-licensing
runtime, as designed; use the `main` builds on stock PDI.
