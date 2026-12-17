#!/usr/bin/env bash
# Wall time of what `mix cover` runs in its child OS process, without the
# parent `mix cover` VM, interleaved with plain `mix test`. The difference to
# bench.sh's mix_cover times is the cost of the parent VM.
#
#   WORK_DIR=... ROUNDS=7 bench/child_only.sh > results.tsv
set -uo pipefail

: "${WORK_DIR:?}"
ROUNDS="${ROUNDS:-7}"
PROJECTS="${PROJECTS:-decimal hex_solver ecto}"
export MIX_ENV=test

now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
load() { sysctl -n vm.loadavg | awk '{print $2}'; }

run() {
  local project="$1" mode="$2" round="$3"
  shift 3
  local start end status result load_before log
  log="$(mktemp)"
  load_before="$(load)"
  start="$(now)"
  (cd "$WORK_DIR/$project" && "$@") >"$log" 2>&1
  status=$?
  end="$(now)"
  result="$(grep -E '^Result:' "$log" | tail -1)"
  rm -f "$log"
  printf '%s\t%s\t%s\t%.3f\t%s\t%s\t%s\n' "$project" "$mode" "$round" "$(echo "$end - $start" | bc)" "$status" "$load_before" "$result"
}

child() {
  local dir="$WORK_DIR/$1"
  shift
  env COVER_TOOL=cover \
    MIX_BUILD_PATH="$dir/_build/test/cover" \
    ERL_COMPILER_OPTIONS='[{parse_transform,cover_transform}]' \
    ERL_LIBS="$dir/_build/test/cover/cover_transform" \
    ELIXIR_ERL_OPTIONS='+JPcover line_counters -eval code:ensure_loaded(cover_transform)' \
    COVER_ROOT="$dir" \
    COVER_EXCLUDE="$dir/deps:$dir/_build/test/cover" \
    "$@"
}

printf 'project\tmode\tround\tseconds\texit\tload\tresult\n'

for round in $(seq 1 "$ROUNDS"); do
  for project in $PROJECTS; do
    run "$project" plain "$round" mix test --seed 0
    run "$project" child_only "$round" child "$project" mix test --cover --seed 0
  done
done
