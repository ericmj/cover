#!/usr/bin/env bash
# Wall time of the whole command for plain `mix test`, `mix test --cover`
# (OTP :cover through Mix) and `mix cover`, in the projects bench/setup.sh
# prepared. Each round runs every mode once per project, so a change in
# machine load affects all modes alike. Every build is compiled before the
# first round, so no run includes compiling the project.
#
#   WORK_DIR=... ROUNDS=7 bench/bench.sh > results.tsv
#
# Output rows: project, mode, round, seconds, exit status, 1-minute load
# average before the run, ExUnit result line.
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

# Warm-up: compile every build once.
for project in $PROJECTS; do
  (cd "$WORK_DIR/$project" && mix test --seed 0 >/dev/null 2>&1)
  (cd "$WORK_DIR/$project" && COVER_TOOL=cover mix cover --seed 0 >/dev/null 2>&1)
done

printf 'project\tmode\tround\tseconds\texit\tload\tresult\n'

for round in $(seq 1 "$ROUNDS"); do
  for project in $PROJECTS; do
    run "$project" plain "$round" mix test --seed 0
    run "$project" mix_test_cover "$round" mix test --cover --seed 0
    run "$project" mix_cover "$round" env COVER_TOOL=cover mix cover --seed 0
  done
done
