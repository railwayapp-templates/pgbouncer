# pgbouncer

PgBouncer image for Railway's composable PgBouncer template, forked from
[edoburu/docker-pgbouncer](https://github.com/edoburu/docker-pgbouncer) (MIT).
PgBouncer itself is compiled from the official source release at
[pgbouncer.github.io](https://pgbouncer.github.io/).

Published as `ghcr.io/railwayapp-templates/pgbouncer` with tags
`<full version>`, `<major.minor>`, `<major>`, and `latest`. Rebuilt weekly on a
fresh alpine base.

## Railway-specific defaults

Three defaults differ from the upstream image:

| Setting | Upstream | Here | Why |
|---|---|---|---|
| `LISTEN_ADDR` | `0.0.0.0` | `*` | Railway's private network is IPv6; `0.0.0.0` only binds IPv4 |
| `AUTH_TYPE` | `md5` | `scram-sha-256` | Railway Postgres uses SCRAM password encryption |
| `CLIENT_TLS_SSLMODE` | `disable` | `allow` | Plaintext clients still work; a client that requests TLS gets it against a freshly generated self-signed cert instead of a hard refusal |

The self-signed cert (`/etc/pgbouncer/tls/{server.crt,server.key}`) is
generated on every boot — this image has no persistent volume, and a
self-signed cert doesn't authenticate server identity either way, so
regenerating it each start is fine for opportunistic encryption. Set
`CLIENT_TLS_SSLMODE` yourself (e.g. `disable`, or `require`/`verify-full`
alongside your own `CLIENT_TLS_CERT_FILE`/`CLIENT_TLS_KEY_FILE`) to opt out
of the generated cert or tighten the requirement.

Everything else matches upstream: configuration is generated from environment
variables on first start (`UPSTREAM_POSTGRESQL_HOST` + `PGPORT`/`PGUSER`/
`PGPASSWORD`/`PGDATABASE`, or `DATABASE_URL`, for the upstream database —
when `UPSTREAM_POSTGRESQL_HOST` is set, `DATABASE_URL` is not parsed and can
stay app-facing — plus `POOL_MODE`,
`MAX_CLIENT_CONN`, `DEFAULT_POOL_SIZE`, `MAX_PREPARED_STATEMENTS`, TLS
settings, and the rest — see `entrypoint.sh`). Mounting your own
`/etc/pgbouncer/pgbouncer.ini` skips generation entirely.

## Statistics over OTLP

When the service's variables carry an OTLP endpoint
(`OTEL_EXPORTER_OTLP_METRICS_ENDPOINT` or `OTEL_EXPORTER_OTLP_ENDPOINT`), the
container also sends PgBouncer's own statistics there, once per export
interval, as OTLP over HTTP (JSON). Railway sets those variables on a service
whose project has custom metrics, which is how the numbers reach RailQL; you
can also point them at your own collector. Without an endpoint nothing runs
and the generated config is unchanged.

`otel-metrics.sh` reads the admin console (`SHOW POOLS`, `SHOW STATS`,
`SHOW DATABASES`, `SHOW CONFIG`) over a Unix socket inside the container, so
the entrypoint sets `unix_socket_dir` to `/var/run/pgbouncer` when the exporter
is on. No password is involved: PgBouncer admits the user `pgbouncer` on that
socket because the caller runs as the same Unix user. Each read is one short
login, which PgBouncer logs like any other (three lines, unless
`LOG_CONNECTIONS=0` and `LOG_DISCONNECTIONS=0`); it is not kept open, so it
never holds up a shutdown that waits for clients to leave.

| Metric | Unit | Attributes | What it is |
|---|---|---|---|
| `pgbouncer.client.connections` | `{connection}` | `database`, `state` (`active`, `waiting`) | Client connections linked to a server connection, or waiting for one |
| `pgbouncer.server.connections` | `{connection}` | `database`, `state` (`active`, `idle`, `used`, `tested`, `login`) | Connections PgBouncer holds to Postgres |
| `pgbouncer.client.max_wait` | `s` | `database` | How long the oldest waiting client has waited |
| `pgbouncer.pool.size` | `{connection}` | `database` | Server connections the pool may open |
| `pgbouncer.client.connections.limit` | `{connection}` | | `max_client_conn` |
| `pgbouncer.transactions` | `{transaction}` | `database` | Transactions pooled |
| `pgbouncer.queries` | `{query}` | `database` | Queries pooled |
| `pgbouncer.network.io` | `By` | `database`, `direction` (`receive`, `transmit`) | Bytes received from and sent to clients |
| `pgbouncer.client.wait_time` | `s` | `database` | Time clients spent waiting for a server connection |
| `pgbouncer.query.time` | `s` | `database` | Time spent in queries |
| `pgbouncer.transaction.time` | `s` | `database` | Time spent in transactions |

The two connection counts are sums that go up and down, so they add up across
databases, states and replicas; the next three are gauges; the rest are
totals. With
`OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE=delta` (what Railway asks
for) a total is the increase since the previous read; otherwise it is a
running total since the exporter started. At most 100 databases are reported.

The variables it honours: the endpoint and `..._HEADERS` (metrics-specific
first, then generic), `OTEL_METRIC_EXPORT_INTERVAL` (milliseconds, default 60
s, minimum 10 s), `OTEL_SERVICE_NAME` (default `pgbouncer`) and
`OTEL_RESOURCE_ATTRIBUTES`. It stays off for `OTEL_SDK_DISABLED=true`, for an
`OTEL_METRICS_EXPORTER` other than `otlp`, and for a protocol other than
`http/protobuf` or `http/json` (it has no gRPC client). The body is JSON under
either name, which Railway and the OpenTelemetry Collector accept on the same
endpoint; a receiver that takes only binary protobuf refuses it, and the
exporter logs that once. With your own mounted
`pgbouncer.ini`, set `unix_socket_dir = /var/run/pgbouncer` in it, or the
exporter logs once that it cannot read the console and sends nothing.

## Updating PgBouncer

Bump `ARG VERSION=` in the `Dockerfile`; the workflow derives all image tags
from it.
