#!/usr/bin/env bash
# Smoke-tests a service package on macOS or Linux the way Flock runs it: unpack (dropping a single
# top-level folder, as Flock does), initialise a data directory, start on 127.0.0.1, talk to it
# with its own client, shut down. With SIGNER_MACOS set, the main binary must carry a valid code
# signature whose authority matches that regex (SIGNER_MACOS in versions.json) (the vendor's, for mirrored packages).
# Usage: scripts/smoke-service.sh <package> <archive>
set -uo pipefail

PKG="${1:?usage: smoke-service.sh <package> <archive>}"
ARCHIVE="${2:?usage: smoke-service.sh <package> <archive>}"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
tmp="$(mktemp -d)"
D="$tmp/pkg"
data="$tmp/data"
mkdir -p "$D" "$data"
failed=0

ok() { echo "✓ $*" | tee -a "$summary"; }
fail() { echo "✗ $*" | tee -a "$summary"; failed=1; }
check() { local name="$1"; shift; if out="$("$@" 2>&1)"; then ok "$name"; else fail "$name: $(tail -5 <<<"$out")"; fi; }
wait_port() {
  for _ in $(seq 1 150); do (echo >"/dev/tcp/127.0.0.1/$1") 2>/dev/null && return 0; sleep 0.2; done
  return 1
}
wait_http() {
  for _ in $(seq 1 150); do curl -fs "$1" >/dev/null && return 0; sleep 0.2; done
  return 1
}
stop() { kill "$1" 2>/dev/null; for _ in $(seq 1 100); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.2; done; kill -9 "$1"; return 1; }

tar -C "$D" -xzf "$ARCHIVE"
# Flock drops a single top-level folder (mysql-8.4.6-macos15-arm64/, node-v22…/).
entries=("$D"/*)
if [[ ${#entries[@]} -eq 1 && -d "${entries[0]}" ]]; then D="${entries[0]}"; fi
echo "### $PKG: $(basename "$ARCHIVE")" | tee -a "$summary"

if [[ -n "${SIGNER_MACOS:-}" && "$(uname)" == Darwin ]]; then
  case "$PKG" in mysql) main=bin/mysqld ;; mongodb) main=bin/mongod ;; node) main=bin/node ;; *) main="" ;; esac
  if codesign --verify --strict "$D/$main" 2>/dev/null \
     && authority="$(codesign -dvv "$D/$main" 2>&1 | sed -n 's/^Authority=//p' | head -1)" \
     && grep -Eq "$SIGNER_MACOS" <<<"$authority"; then
    ok "code signature: $authority"
  else
    fail "code signature of $main: $(codesign -dvv "$D/$main" 2>&1 | grep -E 'Authority|not signed' | head -2)"
  fi
fi

case "$PKG" in
  postgres)
    check "initdb" "$D/bin/initdb" -D "$data" -U postgres --auth=trust -E UTF8 --locale=C
    "$D/bin/postgres" -D "$data" -p 54329 -c listen_addresses=127.0.0.1 -k "$tmp" >"$tmp/log" 2>&1 &
    pid=$!
    wait_port 54329 || fail "postgres did not start: $(tail -5 "$tmp/log")"
    psql=("$D/bin/psql" -h 127.0.0.1 -p 54329 -U postgres -v ON_ERROR_STOP=1 -At)
    check "query: $("${psql[@]}" -c 'select version()' 2>&1)" "${psql[@]}" -c 'select 1'
    check "contrib extensions (pgcrypto, uuid-ossp, pg_trgm, hstore, citext)" "${psql[@]}" \
      -c 'create extension pgcrypto; create extension "uuid-ossp"; create extension pg_trgm; create extension hstore; create extension citext' \
      -c "select digest('flock', 'sha256'), uuid_generate_v4(), gen_random_uuid(), similarity('flock', 'block'), 'a=>1'::hstore, 'A'::citext = 'a'"
    # Extensions build against the package with its own pg_config (PGXS), into a folder of their
    # own, and load from there through symlinks, the way Flock links them. utils/pg_locale.h
    # includes ICU's <unicode/ucol.h>, which the package has to ship.
    mkdir -p "$tmp/hello" "$tmp/custom"
    printf '#include "postgres.h"\n#include "fmgr.h"\n#include "utils/pg_locale.h"\nPG_MODULE_MAGIC;\nPG_FUNCTION_INFO_V1(hello);\nDatum hello(PG_FUNCTION_ARGS) { PG_RETURN_INT32(42); }\n' >"$tmp/hello/hello.c"
    printf "default_version = '1.0'\nmodule_pathname = '\$libdir/hello'\nrelocatable = true\n" >"$tmp/hello/hello.control"
    printf "CREATE FUNCTION hello() RETURNS int AS 'MODULE_PATHNAME' LANGUAGE C;\n" >"$tmp/hello/hello--1.0.sql"
    printf 'MODULES = hello\nEXTENSION = hello\nDATA = hello--1.0.sql\nPGXS := $(shell $(PG_CONFIG) --pgxs)\ninclude $(PGXS)\n' >"$tmp/hello/Makefile"
    check "PGXS build" bash -c "make -C '$tmp/hello' PG_CONFIG='$D/bin/pg_config' && make -C '$tmp/hello' install PG_CONFIG='$D/bin/pg_config' pkglibdir='$tmp/custom/lib' datadir='$tmp/custom'"
    lib="$("$D/bin/pg_config" --pkglibdir)" share="$("$D/bin/pg_config" --sharedir)"
    for f in "$tmp"/custom/lib/* "$tmp"/custom/extension/*; do
      [[ "$f" == */lib/* ]] && ln -s "$f" "$lib/" || ln -s "$f" "$share/extension/"
    done
    hello() { [[ "$("${psql[@]}" -c 'create extension hello' -c 'select hello()' | tail -1)" == 42 ]]; }
    check "extension built with PGXS" hello
    # ICU: a non-deterministic collation (what a MySQL *_ci collation becomes), compared through it.
    icu() { [[ "$("${psql[@]}" -c "create collation unicode_ci (provider = icu, locale = 'und-u-ks-level2', deterministic = false)" -c "select 'Flock' = 'FLOCK' collate unicode_ci" | tail -1)" == t ]]; }
    check "ICU collation (case-insensitive compare)" icu
    check "createdb" "$D/bin/createdb" -h 127.0.0.1 -p 54329 -U postgres flock
    check "pg_dump | pg_restore" bash -c "'$D/bin/pg_dump' -h 127.0.0.1 -p 54329 -U postgres -Fc postgres >'$tmp/dump' && '$D/bin/pg_restore' -l '$tmp/dump' >/dev/null"
    check "pg_ctl stop" "$D/bin/pg_ctl" stop -D "$data" -m fast
    ;;

  mariadb | mysql)
    if [[ "$PKG" == mariadb ]]; then
      check "install-db" "$D/scripts/mariadb-install-db" --no-defaults --basedir="$D" --datadir="$data" \
        --auth-root-authentication-method=normal --skip-test-db
      server="$D/bin/mariadbd"; client="$D/bin/mariadb"; admin="$D/bin/mariadb-admin"; extra=()
    else
      check "initialize" "$D/bin/mysqld" --no-defaults --initialize-insecure --basedir="$D" --datadir="$data"
      server="$D/bin/mysqld"; client="$D/bin/mysql"; admin="$D/bin/mysqladmin"; extra=(--mysqlx=OFF)
    fi
    "$server" --no-defaults --basedir="$D" --datadir="$data" --port=33069 --bind-address=127.0.0.1 \
      --socket="$tmp/sql.sock" ${extra[@]+"${extra[@]}"} >"$tmp/log" 2>&1 &
    pid=$!
    wait_port 33069 || fail "server did not start: $(tail -5 "$tmp/log")"
    sql=("$client" --no-defaults -h127.0.0.1 -P33069 -uroot)
    check "query: $("${sql[@]}" -N -e 'select version()' 2>/dev/null)" "${sql[@]}" \
      -e 'create database flock; create table flock.t (id int primary key, v json) engine=innodb; insert into flock.t values (1, json_object("a", 1)); select * from flock.t'
    check "shutdown" "$admin" --no-defaults -h127.0.0.1 -P33069 -uroot shutdown
    wait "$pid"
    ;;

  mongodb)
    check "mongod --version" "$D/bin/mongod" --version
    "$D/bin/mongod" --dbpath "$data" --port 27029 --bind_ip 127.0.0.1 --nounixsocket >"$tmp/log" 2>&1 &
    pid=$!
    if wait_port 27029; then ok "mongod accepts connections"; else fail "mongod did not start: $(tail -5 "$tmp/log")"; fi
    check "stop" stop "$pid"
    ;;

  redis | valkey)
    "$D/$PKG-server" --port 63799 --bind 127.0.0.1 --dir "$data" --daemonize no --appendonly yes >"$tmp/log" 2>&1 &
    pid=$!
    wait_port 63799 || fail "$PKG-server did not start: $(tail -5 "$tmp/log")"
    cli=("$D/$PKG-cli" -p 63799)
    check "version: $("$D/$PKG-server" --version)" test "$("${cli[@]}" PING)" = PONG
    check "SET/GET" bash -c "'$D/$PKG-cli' -p 63799 SET flock works >/dev/null && test \"\$('$D/$PKG-cli' -p 63799 GET flock)\" = works"
    check "BGSAVE" "${cli[@]}" BGSAVE
    sleep 1
    check "SHUTDOWN" bash -c "'$D/$PKG-cli' -p 63799 SHUTDOWN; true"
    wait "$pid"
    ;;

  rabbitmq)
    # Everything a node writes goes where the environment says: its data, logs, the plugins that
    # are on, and the cookie in HOME. epmd (Erlang's port mapper, which outlives the node) gets a
    # port of its own, so it never meets another Erlang's on 4369.
    # From a folder with a space in its name, as Flock's on macOS has ("Application Support").
    mkdir -p "$tmp/home" "$tmp/logs" "$tmp/with space"
    mv "$D" "$tmp/with space/pkg" && D="$tmp/with space/pkg"
    data="$tmp/with space/data"
    printf 'listeners.tcp.default = 127.0.0.1:56729\nmanagement.tcp.ip = 127.0.0.1\nmanagement.tcp.port = 15679\n' >"$tmp/rabbitmq.conf"
    export HOME="$tmp/home" RABBITMQ_NODENAME=flock-smoke@localhost RABBITMQ_DIST_PORT=25679 \
      RABBITMQ_MNESIA_BASE="$data" RABBITMQ_LOG_BASE="$tmp/logs" RABBITMQ_CONFIG_FILE="$tmp/rabbitmq.conf" \
      RABBITMQ_ENABLED_PLUGINS_FILE="$tmp/enabled_plugins" ERL_EPMD_ADDRESS=127.0.0.1 ERL_EPMD_PORT=43699
    check "its own Erlang: $(env -i "$D/erlang/bin/erl" -noshell -eval 'io:format("OTP ~s", [erlang:system_info(otp_release)]), halt().' 2>&1)" \
      bash -c '[[ "$(env -i HOME="$HOME" ERL_EPMD_ADDRESS=127.0.0.1 ERL_EPMD_PORT=43699 PATH=/usr/bin:/bin "$1/bin/rabbitmqctl" version 2>/dev/null)" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]' _ "$D"
    check "enable the management plugin" "$D/bin/rabbitmq-plugins" enable --offline rabbitmq_management
    "$D/bin/rabbitmq-server" >"$tmp/log" 2>&1 &
    pid=$!
    wait_port 56729 || fail "rabbitmq-server did not start: $(tail -5 "$tmp/log")"
    check "await startup" "$D/bin/rabbitmqctl" await_startup --timeout 60
    check "status: RabbitMQ $("$D/bin/rabbitmqctl" version 2>/dev/null)" "$D/bin/rabbitmqctl" status
    # AMQP 0-9-1, which PHP's clients speak: the server answers the protocol header with
    # Connection.Start, which begins with what it can do.
    check "AMQP 0-9-1 handshake" bash -c 'exec 3<>/dev/tcp/127.0.0.1/56729 && printf "AMQP\0\0\11\1" >&3 && head -c 100 <&3 | grep -aq capabilities'
    # Through the management API, as guest (which may only log in from this machine): a durable
    # queue, and a delayed message the way Laravel's queue drivers do it (a queue whose messages
    # expire into the real one).
    api() { curl -fsS -u guest:guest -H 'Content-Type: application/json' "${@:2}" "http://127.0.0.1:15679/api/$1"; }
    wait_http http://127.0.0.1:15679/ || fail "the management plugin does not listen: $(tail -5 "$tmp/log")"
    check "declare a durable queue" api queues/%2F/flock -X PUT -d '{"durable":true}'
    check "declare a quorum queue" api queues/%2F/flock.quorum -X PUT -d '{"durable":true,"arguments":{"x-queue-type":"quorum"}}'
    check "declare a delay queue" api queues/%2F/flock.delay -X PUT \
      -d '{"durable":true,"arguments":{"x-dead-letter-exchange":"","x-dead-letter-routing-key":"flock","x-message-ttl":500}}'
    publish() { api exchanges/%2F/amq.default/publish -X POST -d "{\"properties\":{\"delivery_mode\":2},\"routing_key\":\"$1\",\"payload\":\"$2\",\"payload_encoding\":\"string\"}" | grep -q '"routed":true'; }
    get() { api "queues/%2F/$1/get" -X POST -d '{"count":1,"ackmode":"ack_requeue_false","encoding":"auto"}' | grep -q "\"payload\":\"$2\""; }
    check "publish and get" bash -c "$(declare -f api publish get); publish flock works && get flock works"
    check "a delayed message arrives" bash -c "$(declare -f api publish get); publish flock.delay later && sleep 2 && get flock later"
    check "stop" "$D/bin/rabbitmqctl" stop
    wait "$pid"
    # epmd only goes once the node's name is gone from it.
    check "stop epmd" bash -c 'for _ in $(seq 1 50); do "$1" -kill >/dev/null 2>&1; "$1" -names >/dev/null 2>&1 || exit 0; sleep 0.2; done; exit 1' _ "$D/erlang/bin/epmd"
    ;;

  meilisearch)
    "$D/meilisearch" --db-path "$data/data.ms" --http-addr 127.0.0.1:7709 --env development --no-analytics >"$tmp/log" 2>&1 &
    pid=$!
    if wait_http http://127.0.0.1:7709/health; then ok "health: $(curl -s http://127.0.0.1:7709/version)"; else fail "meilisearch did not start: $(tail -5 "$tmp/log")"; fi
    check "index a document" curl -fs -X POST http://127.0.0.1:7709/indexes/flock/documents -H 'Content-Type: application/json' -d '[{"id":1,"name":"flock"}]'
    check "stop" stop "$pid"
    ;;

  typesense)
    "$D/typesense-server" --data-dir "$data" --api-key=flock --api-address=127.0.0.1 --api-port=8199 \
      --peering-address=127.0.0.1 --peering-port=8198 --enable-cors >"$tmp/log" 2>&1 &
    pid=$!
    for _ in $(seq 1 150); do curl -fs http://127.0.0.1:8199/health | grep -q '"ok":true' && break; sleep 0.2; done
    if curl -fs http://127.0.0.1:8199/health | grep -q '"ok":true'; then ok "health"; else fail "typesense did not become healthy: $(tail -5 "$tmp/log")"; fi
    check "create a collection" curl -fs -X POST http://127.0.0.1:8199/collections -H 'X-TYPESENSE-API-KEY: flock' \
      -d '{"name":"flock","fields":[{"name":"name","type":"string"}]}'
    check "stop" stop "$pid"
    ;;

  rustfs)
    # Upstream's macOS build links Homebrew's liblzma by absolute path; Flock falls back to /usr/lib.
    DYLD_FALLBACK_LIBRARY_PATH=/usr/lib "$D/rustfs" server --address 127.0.0.1:9109 \
      --access-key rustfsadmin --secret-key rustfsadmin "$data" >"$tmp/log" 2>&1 &
    pid=$!
    if wait_port 9109; then ok "rustfs listens: HTTP $(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:9109/)"; else fail "rustfs did not start: $(tail -5 "$tmp/log")"; fi
    check "stop" stop "$pid"
    ;;

  cloudflared)
    # Flock needs --allowed-mail (protected quick tunnels): without it a share would be unprotected.
    check "$("$D/cloudflared" --version 2>&1 | head -1)" "$D/cloudflared" --version
    check "has --allowed-mail" bash -c '"$1" tunnel --help 2>&1 | grep -q -- --allowed-mail' _ "$D/cloudflared"
    ;;

  node)
    check "node $("$D/bin/node" --version)" "$D/bin/node" -e 'require("crypto").createHash("sha256").update("x").digest("hex")'
    # npm starts with #!/usr/bin/env node: the package's node has to come first on PATH.
    check "npm $(PATH="$D/bin:$PATH" "$D/bin/npm" --version 2>&1)" env PATH="$D/bin:$PATH" "$D/bin/npm" --version
    ;;

  rust)
    # With the package's bin first on PATH, as Flock's shims run it: cargo finds clippy and rustfmt
    # there. Building links with the system's C compiler, which Flock asks for.
    export PATH="$D/bin:$PATH" CARGO_HOME="$tmp/cargo" CARGO_TARGET_DIR="$tmp/target"
    check "$(rustc --version 2>&1)" rustc --version
    check "$(cargo --version 2>&1)" cargo --version
    check "its own standard library" bash -c '[[ "$(rustc --print sysroot)" -ef "$1" ]]' _ "$D"
    check "cargo new" cargo new --quiet --vcs none "$tmp/hello"
    check "builds and runs a program" bash -c 'cd "$1" && [[ "$(cargo run --quiet)" == "Hello, world!" ]]' _ "$tmp/hello"
    check "$(cargo clippy --version 2>&1)" bash -c 'cd "$1" && cargo clippy --quiet' _ "$tmp/hello"
    check "$(cargo fmt --version 2>&1)" bash -c 'cd "$1" && cargo fmt --check' _ "$tmp/hello"
    ;;

  go)
    # With the package's bin first on PATH and no GOROOT, as Flock's shims run it; never another
    # toolchain, which Go would download when asked for a newer one.
    export PATH="$D/bin:$PATH" GOTOOLCHAIN=local GOPATH="$tmp/gopath" GOCACHE="$tmp/gocache" GOFLAGS=-modcacherw
    unset GOROOT
    check "$(go version 2>&1)" go version
    check "its own standard library" bash -c '[[ "$(go env GOROOT)" -ef "$1" ]]' _ "$D"
    mkdir "$tmp/hello"
    printf 'module hello\n' >"$tmp/hello/go.mod"
    printf 'package main\n\nimport (\n\t"crypto/sha256"\n\t"fmt"\n)\n\nfunc main() {\n\tfmt.Println(len(sha256.Sum256([]byte("flock"))))\n}\n' >"$tmp/hello/main.go"
    check "builds and runs a program" bash -c 'cd "$1" && [[ "$(go run .)" == 32 ]]' _ "$tmp/hello"
    check "gofmt" bash -c 'cd "$1" && [[ -z "$(gofmt -l .)" ]]' _ "$tmp/hello"
    ;;

  laravel-cli)
    check "$("$D/laravel" --version 2>&1 | head -1)" bash -c '"$1" --version | grep -q "^Laravel CLI "' _ "$D/laravel"
    check "creates Laravel for Rust apps" bash -c '"$1" new --help | grep -q -- --rust' _ "$D/laravel"
    check "creates Laravel for Go apps" bash -c '"$1" new --help | grep -q -- --go' _ "$D/laravel"
    ;;

  *) fail "no smoke test for $PKG" ;;
esac

exit $failed
