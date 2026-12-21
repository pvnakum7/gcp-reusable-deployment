# New Relic post-deployment health gate (optional)

The deploy workflow can verify a deployment with New Relic (`deploy/health_gate.py`, code in
`cdp/core/newrelic.py`) and roll it back when it is unhealthy. It is optional: rows of
`config/deploy-targets.csv` without `newrelic_app_name` (or with `health_gate=off`) skip it.

## 6.1 Keys

| Key | Format | Used by | Where |
|---|---|---|---|
| **User key** | `NRAK-…` | NerdGraph queries (CI gate) | GitHub secret `NEW_RELIC_API_KEY` (environment secret) |
| **License / ingest key** | 40 chars, ends with `NRAL` | the APM agent inside the app | GCP Secret Manager `newrelic-license-key`, referenced by `secret_env` |

Create the user key: New Relic → profile → **API keys** → *Create a key* → type **User**. It inherits the
user's permissions, so use a dedicated read-only user (role *Read only*) with access to the accounts
that hold your applications. Find the **account id** under *Administration → Access management → Accounts*.

Region: US accounts use `https://api.newrelic.com/graphql`, EU accounts
`https://api.eu.newrelic.com/graphql`. Set the GitHub variable `NEW_RELIC_REGION=EU` for EU.

## 6.2 What is queried

One NerdGraph request per check:

```graphql
query CdpHealth($accountId: Int!, $search: String!, $nrql: Nrql!, $synthetics: Nrql!, $withSynthetics: Boolean!) {
  actor {
    entitySearch(query: $search) {            # domain = 'APM' AND type = 'APPLICATION' AND name = '<app>'
      results { entities { guid name reporting alertSeverity
        ... on ApmApplicationEntityOutline { apmSummary { apdexScore errorRate responseTimeAverage throughput } } } }
    }
    account(id: $accountId) {
      telemetry: nrql(query: $nrql) { results }
      synthetics: nrql(query: $synthetics) @include(if: $withSynthetics) { results }
    }
  }
}
```

NRQL, telemetry window `NEW_RELIC_WINDOW_MINUTES` (default 5 in CI):

```sql
SELECT count(*) AS throughput, average(duration) * 1000 AS avg_ms,
       percentage(count(*), WHERE error IS true) AS error_rate, latest(timestamp) AS last_seen
FROM Transaction WHERE appName = '<newrelic_app_name>' SINCE 10 minutes ago
```

Availability, when `newrelic_synthetic_monitor` is set:

```sql
SELECT percentage(count(*), WHERE result = 'SUCCESS') AS availability, count(*) AS checks
FROM SyntheticCheck WHERE monitorName = '<monitor>' SINCE 30 minutes ago
```

Without a monitor, availability is derived as `100 − error_rate`. App and monitor names are validated
against a safe character set before they are put into NRQL (no injection).

You can paste these queries into the New Relic query builder to see exactly what the gate sees.

## 6.3 Evaluation

| Result | When |
|---|---|
| `NOT_REPORTING` | no APM entity with that name, the entity is not reporting, or throughput < `health_min_throughput` |
| `UNHEALTHY` | error rate > `health_max_error_rate`, availability < `health_min_availability`, or a CRITICAL alert is open |
| `DEGRADED` | average response time > `health_max_response_ms`, or a WARNING alert is open |
| `HEALTHY` | all thresholds met |
| `UNKNOWN` | API key missing, account id missing, API unreachable or error |
| `SKIPPED` | no `newrelic_app_name`, or `health_gate=off` |

Gate (`health_gate` column):

| Gate | Passes on |
|---|---|
| `strict` | HEALTHY |
| `standard` | HEALTHY, DEGRADED |
| `off` | anything (smoke test still runs if `smoke_path` is set) |

The CI gate waits `health_wait_seconds` after the deploy, then checks up to `CDP_HEALTH_ATTEMPTS` (5)
times every `CDP_HEALTH_INTERVAL` (30 s) until it passes. A deployment that never passes is rolled back
(`auto_rollback=true`). **The gate fails closed**: `UNKNOWN` (for example a missing key) does not pass.

Low-traffic non-production services: set `health_min_throughput=0`, otherwise they report
`NOT_REPORTING` when nobody calls them. Add a synthetic monitor or a smoke test for a real signal.

## 6.4 Deployment status

The health result is attached to the deployment record and decides the final status (`SUCCEEDED`, or
`ROLLED_BACK` / `FAILED`). It is included in the deployment e-mail.

## 6.6 Troubleshooting

| Symptom | Fix |
|---|---|
| `NerdGraph HTTP 401/403` | wrong key type (license key instead of User key) or EU account queried on the US endpoint |
| `NOT_REPORTING: no APM application named ...` | `newrelic_app_name` must match the APM app name exactly (case-sensitive); the agent must have sent data |
| `throughput 0 below minimum 1` | no traffic in the window; lower `health_min_throughput` or add a synthetic monitor / smoke test |
| Error rate looks wrong | older agents may not set `error` on Transaction events; check `SELECT count(*) FROM Transaction FACET error` |
| Gate always `UNKNOWN` in CI | `NEW_RELIC_API_KEY` missing for that GitHub Environment (environment secrets override passed secrets) |
