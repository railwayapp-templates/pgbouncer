#!/bin/sh
# PgBouncer's own statistics over OTLP, sent from inside the container.
#
# On when the service's variables carry an OTLP endpoint (Railway sets them on
# a service whose project has custom metrics; a user can point them at their
# own collector), off otherwise: the same rule as the exporter in Railway's
# Postgres image. Once per export interval it reads the admin console over the
# local socket and posts one batch as OTLP/HTTP JSON:
#
#   SHOW POOLS      client and server connections by state, the longest wait
#   SHOW STATS      transactions, queries, bytes and time spent, as the
#                   increase since the previous read
#   SHOW DATABASES  each database's pool size
#   SHOW CONFIG     max_client_conn
#
# The console needs no password here: PgBouncer lets the user `pgbouncer` in
# over the Unix socket when the caller runs as the same Unix user it does.
#
#   otel-metrics.sh            run the loop (returns at once when off)
#   otel-metrics.sh --enabled  exit 0 when the variables turn the exporter on

PREFIX="otel-metrics"
# A read faster than this buys nothing.
MIN_INTERVAL=10
# Each database is one point per series. Bounded so a pooler in front of
# thousands of databases cannot use up the service's ingest allowance.
MAX_DATABASES=100

# First non-blank value among the metrics-specific and the generic variable.
per_signal() {
  eval "_v=\${OTEL_EXPORTER_OTLP_METRICS_$1:-}"
  [ -n "$(printf %s "$_v" | tr -d '[:space:]')" ] || eval "_v=\${OTEL_EXPORTER_OTLP_$1:-}"
  printf %s "$_v" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

lower() { printf %s "$1" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]'; }

# 0 when the variables name an OTLP endpoint this exporter can post to (HTTP)
# and do not switch metrics off.
enabled() {
  [ -n "$(per_signal ENDPOINT)" ] || return 1
  [ "$(lower "${OTEL_SDK_DISABLED:-}")" != "true" ] || return 1
  case "$(lower "${OTEL_METRICS_EXPORTER:-}")" in "" | otlp) ;; *) return 1 ;; esac
  case "$(lower "$(per_signal PROTOCOL)")" in "" | http/protobuf | http/json) ;; *) return 1 ;; esac
  return 0
}

if [ "${1:-}" = "--enabled" ]; then
  enabled
  exit $?
fi
enabled || exit 0

# The metrics endpoint is used as given; the generic one gets the signal path.
URL="$(printf %s "${OTEL_EXPORTER_OTLP_METRICS_ENDPOINT:-}" | tr -d '[:space:]')"
[ -n "$URL" ] || URL="$(per_signal ENDPOINT | sed 's:/*$::')/v1/metrics"

INTERVAL=60
case "${OTEL_METRIC_EXPORT_INTERVAL:-}" in
  "" | *[!0-9]*) ;;
  *) INTERVAL=$((OTEL_METRIC_EXPORT_INTERVAL / 1000)) ;;
esac
[ "$INTERVAL" -ge "$MIN_INTERVAL" ] || INTERVAL=$MIN_INTERVAL

# The specification's default is cumulative; Railway asks for delta.
DELTA=0
case "$(lower "${OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE:-}")" in delta | lowmemory) DELTA=1 ;; esac

SOCKET_DIR="${UNIX_SOCKET_DIR:-/var/run/pgbouncer}"
PORT="${LISTEN_PORT:-5432}"
SEP="$(printf '\037')"
WORK="$(mktemp -d)" || exit 0
STARTED="$(date +%s)"

# `k=v,k2=v2`, values percent-encoded, as the specification writes headers.
decode() { printf '%b' "$(printf %s "$1" | sed 's/\\/\\\\/g; s/%\([0-9a-fA-F][0-9a-fA-F]\)/\\x\1/g')"; }
set -- -q -T 10 -O - --header "Content-Type: application/json"
OLD_IFS="$IFS"
IFS=,
for pair in $(per_signal HEADERS); do
  name="$(printf %s "${pair%%=*}" | tr -d '[:space:]')"
  [ -n "$name" ] && [ "$name" != "$pair" ] || continue
  set -- "$@" --header "$name: $(decode "${pair#*=}")"
done
IFS="$OLD_IFS"

echo "$PREFIX: sending PgBouncer statistics to $URL every ${INTERVAL}s"

# Says a state once, not once per interval.
LAST=""
say() {
  [ "$1" = "$LAST" ] || echo "$PREFIX: $1"
  LAST="$1"
}

read_console() {
  PGCONNECT_TIMEOUT=5 psql -X -h "$SOCKET_DIR" -p "$PORT" -U pgbouncer -d pgbouncer \
    -A -F "$SEP" -P footer=off \
    -c "SHOW POOLS" -c "SHOW STATS" -c "SHOW DATABASES" -c "SHOW CONFIG" 2>"$WORK/error"
}

# Turns the four results into one OTLP request. Each result starts with its
# column names, so a column is found by name, whatever its position in this
# PgBouncer version. Reads the previous totals from `prev` and writes the
# current ones to `next`.
build() {
  awk -F "$SEP" -v now="$1" -v delta="$DELTA" -v started="$STARTED" \
    -v prev="$WORK/totals" -v next_file="$WORK/totals.next" \
    -v max="$MAX_DATABASES" -v service="${OTEL_SERVICE_NAME:-pgbouncer}" \
    -v resource="${OTEL_RESOURCE_ATTRIBUTES:-}" '
function esc(s) {
  gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); gsub(/[\001-\037]/, " ", s)
  return s
}
function attr(k, v) { return "{\"key\":\"" esc(k) "\",\"value\":{\"stringValue\":\"" esc(v) "\"}}" }
function nanos(seconds) { return sprintf("%.0f", seconds) "000000000" }
# One data point; `extra` is a second attribute or empty.
function point(db, extra, value, is_int, since,   a) {
  a = (db == "" ? "" : attr("database", db))
  if (extra != "") a = a (a == "" ? "" : ",") extra
  return "{" (since == "" ? "" : "\"startTimeUnixNano\":\"" nanos(since) "\",") \
    "\"timeUnixNano\":\"" nanos(now) "\"," \
    (is_int ? "\"asInt\":\"" sprintf("%.0f", value) "\"" : "\"asDouble\":" sprintf("%.6f", value)) \
    ",\"attributes\":[" a "]}"
}
function add(name, p) { points[name] = points[name] (points[name] == "" ? "" : ",") p }
function known(db) {
  if (db == "pgbouncer") return 0
  if (db in seen) return 1
  if (count >= max) return 0
  seen[db] = 1; order[++count] = db
  return 1
}
BEGIN {
  while ((getline line < prev) > 0) {
    n = split(line, f, FS)
    if (n == 2 && f[1] == "at") prev_at = f[2]
    else if (n == 3) before[f[1] FS f[2]] = f[3]
  }
  close(prev)
  split("cl_active cl_waiting", client_cols, " "); split("active waiting", client_states, " ")
  split("sv_active sv_idle sv_used sv_tested sv_login", server_cols, " ")
  split("active idle used tested login", server_states, " ")
  split("total_xact_count total_query_count total_received total_sent total_wait_time total_query_time total_xact_time", total_cols, " ")
}
# A header line: remember which result follows and where its columns are.
$1 == "database" && $2 == "user" { kind = "pools"; cols() ; next }
$1 == "database" && $2 ~ /^total_/ { kind = "stats"; cols(); next }
$1 == "name" && $2 == "host" { kind = "databases"; cols(); next }
$1 == "key" && $2 == "value" { kind = "config"; cols(); next }
function cols(   i) { delete col; for (i = 1; i <= NF; i++) col[$i] = i }
function v(name) { return (name in col) ? $(col[name]) + 0 : 0 }

kind == "pools" && known($1) {
  for (i = 1; i <= 2; i++) clients[$1 FS client_states[i]] += v(client_cols[i])
  for (i = 1; i <= 5; i++) servers[$1 FS server_states[i]] += v(server_cols[i])
  wait = v("maxwait") + v("maxwait_us") / 1000000
  if (wait > longest[$1]) longest[$1] = wait
}
kind == "stats" && known($1) { for (i = 1; i <= 7; i++) total[$1 FS total_cols[i]] = v(total_cols[i]) }
kind == "databases" && $1 != "pgbouncer" { pool_size[$1] = v("pool_size") }
kind == "config" && $1 == "max_client_conn" { max_clients = $2 + 0 }

# The increase of a total since the previous read, or the total itself when
# the request asks for running totals. Empty on the first read: there is no
# previous total to compare with.
function grown(db, c,   key, was) {
  key = db FS c
  print key FS sprintf("%.0f", total[key]) > next_file
  if (!delta) return total[key]
  if (!(key in before)) return prev_at == "" ? "" : total[key]
  was = before[key] + 0
  return total[key] >= was ? total[key] - was : total[key]
}
function counter(name, db, c, extra, scale,   g) {
  g = grown(db, c)
  if (g == "") return
  add(name, point(db, extra, g / scale, scale == 1, delta ? prev_at : started))
}
END {
  print "at" FS now > next_file
  for (n = 1; n <= count; n++) {
    db = order[n]
    for (i = 1; i <= 2; i++)
      add("pgbouncer.client.connections", point(db, attr("state", client_states[i]), clients[db FS client_states[i]], 1, started))
    for (i = 1; i <= 5; i++)
      add("pgbouncer.server.connections", point(db, attr("state", server_states[i]), servers[db FS server_states[i]], 1, started))
    add("pgbouncer.client.max_wait", point(db, "", longest[db] + 0, 0))
    if (db in pool_size) add("pgbouncer.pool.size", point(db, "", pool_size[db], 1))
    if (!((db FS "total_xact_count") in total)) continue
    counter("pgbouncer.transactions", db, "total_xact_count", "", 1)
    counter("pgbouncer.queries", db, "total_query_count", "", 1)
    counter("pgbouncer.network.io", db, "total_received", attr("direction", "receive"), 1)
    counter("pgbouncer.network.io", db, "total_sent", attr("direction", "transmit"), 1)
    counter("pgbouncer.client.wait_time", db, "total_wait_time", "", 1000000)
    counter("pgbouncer.query.time", db, "total_query_time", "", 1000000)
    counter("pgbouncer.transaction.time", db, "total_xact_time", "", 1000000)
  }
  if (max_clients > 0) add("pgbouncer.client.connections.limit", point("", "", max_clients, 1))

  # Counts that add up across databases, states and replicas leave as sums that
  # go up and down (always running values: a delta of those is not a thing a
  # receiver stores). Limits and the longest wait are gauges.
  split("pgbouncer.client.connections pgbouncer.server.connections", levels, " ")
  split("pgbouncer.client.max_wait pgbouncer.pool.size pgbouncer.client.connections.limit", gauges, " ")
  split("s {connection} {connection}", gauge_units, " ")
  split("pgbouncer.transactions pgbouncer.queries pgbouncer.network.io pgbouncer.client.wait_time pgbouncer.query.time pgbouncer.transaction.time", sums, " ")
  split("{transaction} {query} By s s s", sum_units, " ")
  out = ""
  for (i = 1; i <= 2; i++) if (points[levels[i]] != "")
    out = out (out == "" ? "" : ",") "{\"name\":\"" levels[i] "\",\"unit\":\"{connection}\",\"sum\":{\"aggregationTemporality\":2,\"isMonotonic\":false,\"dataPoints\":[" points[levels[i]] "]}}"
  for (i = 1; i <= 3; i++) if (points[gauges[i]] != "")
    out = out (out == "" ? "" : ",") "{\"name\":\"" gauges[i] "\",\"unit\":\"" gauge_units[i] "\",\"gauge\":{\"dataPoints\":[" points[gauges[i]] "]}}"
  for (i = 1; i <= 6; i++) if (points[sums[i]] != "")
    out = out (out == "" ? "" : ",") "{\"name\":\"" sums[i] "\",\"unit\":\"" sum_units[i] "\",\"sum\":{\"aggregationTemporality\":" (delta ? 1 : 2) ",\"isMonotonic\":true,\"dataPoints\":[" points[sums[i]] "]}}"
  if (out == "") exit 3

  res = attr("service.name", service)
  n = split(resource, pairs, ",")
  for (i = 1; i <= n; i++) {
    eq = index(pairs[i], "=")
    if (eq > 1 && substr(pairs[i], 1, eq - 1) != "service.name") res = res "," attr(substr(pairs[i], 1, eq - 1), substr(pairs[i], eq + 1))
  }
  printf "{\"resourceMetrics\":[{\"resource\":{\"attributes\":[%s]},\"scopeMetrics\":[{\"scope\":{\"name\":\"pgbouncer-otel-metrics\"},\"metrics\":[%s]}]}]}\n", res, out
}'
}

# The first read waits one interval: PgBouncer is still starting.
while sleep "$INTERVAL"; do
  if ! read_console >"$WORK/read"; then
    say "could not read the admin console at $SOCKET_DIR ($(head -n 1 "$WORK/error")); retrying every interval"
    continue
  fi
  build "$(date +%s)" <"$WORK/read" >"$WORK/request"
  built=$?
  # The totals just read are the next comparison whether or not the batch
  # arrives: a batch that is lost must not be sent again inside the next one.
  [ -f "$WORK/totals.next" ] && mv "$WORK/totals.next" "$WORK/totals"
  if [ "$built" -eq 3 ]; then
    say "no pool yet, nothing to send"
    continue
  elif [ "$built" -ne 0 ]; then
    say "could not build the request; retrying every interval"
    continue
  fi
  if ! answer="$(wget "$@" --post-file "$WORK/request" "$URL" 2>"$WORK/error")"; then
    say "export failed ($(head -n 1 "$WORK/error")); retrying every interval"
    continue
  fi
  case "$answer" in
    *rejectedDataPoints*) say "the receiver refused some points: $answer" ;;
    *) say "exporting" ;;
  esac
done
