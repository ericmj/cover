#!/usr/bin/env bash
# Wall time of the whole command for plain `mix test` and for `mix cover`
# with two checkouts of Cover: a base (for example main) and this one. Each
# checkout has its own work directory, prepared by that checkout's
# bench/setup.sh. Each round runs every mode once per project, so a change
# in machine load affects all modes alike. Every build is compiled before
# the first round.
#
#   BASE_WORK_DIR=... WORK_DIR=... ROUNDS=7 bench/versions.sh > results.tsv
#
# Output rows as bench.sh's, with the modes plain, cover_base and cover.
set -uo pipefail

: "${WORK_DIR:?}" "${BASE_WORK_DIR:?}"
ROUNDS="${ROUNDS:-7}"
PROJECTS="${PROJECTS:-decimal hex_solver ecto}"
export MIX_ENV=test

now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
load() { sysctl -n vm.loadavg | awk '{print $2}'; }

run() {
  local dir="$1" project="$2" mode="$3" round="$4"
  shift 4
  local start end status result load_before log
  log="$(mktemp)"
  load_before="$(load)"
  start="$(now)"
  (cd "$dir/$project" && "$@") >"$log" 2>&1
  status=$?
  end="$(now)"
  result="$(grep -E '^Result:' "$log" | tail -1)"
  rm -f "$log"
  printf '%s\t%s\t%s\t%.3f\t%s\t%s\t%s\n' "$project" "$mode" "$round" "$(echo "$end - $start" | bc)" "$status" "$load_before" "$result"
}

for project in $PROJECTS; do
  (cd "$WORK_DIR/$project" && mix test --seed 0 >/dev/null 2>&1)
  (cd "$WORK_DIR/$project" && COVER_TOOL=cover mix cover --seed 0 >/dev/null 2>&1)
  (cd "$BASE_WORK_DIR/$project" && COVER_TOOL=cover mix cover --seed 0 >/dev/null 2>&1)
done

printf 'project\tmode\tround\tseconds\texit\tload\tresult\n'

for round in $(seq 1 "$ROUNDS"); do
  for project in $PROJECTS; do
    run "$WORK_DIR" "$project" plain "$round" mix test --seed 0
    run "$BASE_WORK_DIR" "$project" cover_base "$round" env COVER_TOOL=cover mix cover --seed 0
    run "$WORK_DIR" "$project" cover "$round" env COVER_TOOL=cover mix cover --seed 0
  done
done
