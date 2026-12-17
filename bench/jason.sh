#!/usr/bin/env bash
# The Jason workload of coverage-research's bench/contention/jason_load.exs
# (README 9.6 item 2), with Jason as the project, so `mix cover` instruments
# its modules: 18 processes each decode and re-encode a 213 KB JSON document
# 50 times, all at once. Compares plain `mix test` with `mix cover` with two
# checkouts of Cover (a base, for example main, and this one), each with the
# default counts and with `counts: false`.
#
# Prepares Jason 1.4.5 (copied from hex_solver's deps) in $WORK_DIR/jason
# and $WORK_DIR/jason_counts_false with this checkout of Cover, and in
# $BASE_WORK_DIR/... with the checkout at $BASE_COVER_PATH. Each round runs
# every mode once, each run measures REPS times. Every build is compiled
# before the first round.
#
#   BASE_COVER_PATH=... BASE_WORK_DIR=... WORK_DIR=... ROUNDS=3 REPS=3 \
#     bench/jason.sh > results.csv
#
# Output rows: mode, round, rep, processes, microseconds, 1-minute load
# average before the run.
set -euo pipefail

: "${WORK_DIR:?}" "${BASE_WORK_DIR:?}" "${BASE_COVER_PATH:?}"
ROUNDS="${ROUNDS:-3}"
REPS="${REPS:-3}"
HERE="$(cd "$(dirname "$0")" && pwd)"
COVER_PATH="$(cd "$HERE/.." && pwd)"
HEX_SOLVER="${HEX_SOLVER:-/Users/ericmj/code/hex_solver}"
export MIX_ENV=test
export JASON_DOCUMENT="$HEX_SOLVER/test/fixtures/registry.json"

load() { sysctl -n vm.loadavg | awk '{print $2}'; }

setup() {
  local dir="$1" cover="$2" counts="$3"

  if [ ! -d "$dir" ]; then
    mkdir -p "$(dirname "$dir")"
    cp -R "$HEX_SOLVER/deps/jason" "$dir"
    mkdir -p "$dir/test"
    cp "$HERE/jason_load_test.exs" "$dir/test/load_test.exs"
    echo 'ExUnit.start()' >"$dir/test/test_helper.exs"

    COVER="$cover" COUNTS="$counts" perl -0pi -e '
      s/defp deps\(\) do\n.*?\n  end/defp deps() do\n    [{:cover, path: "$ENV{COVER}", only: :test, runtime: false}]\n  end/s;
      s/(def project\(\) do\s*\n\s*\[)/$1\n      test_coverage: [tool: Cover, summary: false, counts: $ENV{COUNTS}],/;
      s/(def application\(\) do)/def cli, do: [preferred_envs: [cover: :test]]\n\n  $1/;
    ' "$dir/mix.exs"
    grep -q 'tool: Cover' "$dir/mix.exs"
  fi

  (cd "$dir" && mix deps.get >/dev/null && mix test >/dev/null 2>&1 && JASON_REPS=1 mix cover >/dev/null 2>&1)
}

setup "$WORK_DIR/jason" "$COVER_PATH" true
setup "$WORK_DIR/jason_counts_false" "$COVER_PATH" false
setup "$BASE_WORK_DIR/jason" "$BASE_COVER_PATH" true
setup "$BASE_WORK_DIR/jason_counts_false" "$BASE_COVER_PATH" false

run() {
  local mode="$1" round="$2" dir="$3"
  shift 3
  local out load_before
  out="$(mktemp)"
  load_before="$(load)"
  (cd "$dir" && JASON_OUT="$out" JASON_REPS="$REPS" "$@" >/dev/null 2>&1)
  awk -v m="$mode" -v r="$round" -v l="$load_before" -F, '{ printf "%s,%s,%s,%s,%s,%s\n", m, r, $1, $2, $3, l }' "$out"
  rm -f "$out"
}

echo "mode,round,rep,processes,microseconds,load"

for round in $(seq 1 "$ROUNDS"); do
  run plain "$round" "$WORK_DIR/jason" mix test
  run cover_base "$round" "$BASE_WORK_DIR/jason" mix cover
  run cover "$round" "$WORK_DIR/jason" mix cover
  run cover_base_counts_false "$round" "$BASE_WORK_DIR/jason_counts_false" mix cover
  run cover_counts_false "$round" "$WORK_DIR/jason_counts_false" mix cover
done
