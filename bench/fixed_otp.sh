#!/usr/bin/env bash
# Wall time of `mix cover` on stock OTP and on an OTP build with
# https://github.com/erlang/otp/pull/12444 (on which every branch probe is
# native), with a base checkout of Cover and this one, interleaved with
# plain `mix test`. FIXED_WORK_DIR is a copy of WORK_DIR's projects for the
# fixed OTP, since the build stamp includes whether the VM counts probes on
# one line separately. The base checkout's build doesn't depend on it.
#
#   OTP_BIN=.../otp-coverage-same-line/bin BASE_WORK_DIR=... WORK_DIR=... \
#     FIXED_WORK_DIR=... PROJECTS=hex_solver ROUNDS=7 bench/fixed_otp.sh > results.tsv
#
# Output rows as bench.sh's.
set -uo pipefail

: "${WORK_DIR:?}" "${BASE_WORK_DIR:?}" "${FIXED_WORK_DIR:?}" "${OTP_BIN:?}"
ROUNDS="${ROUNDS:-7}"
PROJECTS="${PROJECTS:-hex_solver}"
export MIX_ENV=test COVER_TOOL=cover

now() { perl -MTime::HiRes=time -e 'printf "%.3f\n", time'; }
load() { sysctl -n vm.loadavg | awk '{print $2}'; }

run() {
  local dir="$1" path="$2" project="$3" mode="$4" round="$5"
  shift 5
  local start end status result load_before log
  log="$(mktemp)"
  load_before="$(load)"
  start="$(now)"
  (cd "$dir/$project" && PATH="$path" "$@") >"$log" 2>&1
  status=$?
  end="$(now)"
  result="$(grep -E '^Result:' "$log" | tail -1)"
  rm -f "$log"
  printf '%s\t%s\t%s\t%.3f\t%s\t%s\t%s\n' "$project" "$mode" "$round" "$(echo "$end - $start" | bc)" "$status" "$load_before" "$result"
}

for project in $PROJECTS; do
  (cd "$FIXED_WORK_DIR/$project" && PATH="$OTP_BIN:$PATH" mix cover --seed 0 >/dev/null 2>&1)
done

printf 'project\tmode\tround\tseconds\texit\tload\tresult\n'

for round in $(seq 1 "$ROUNDS"); do
  for project in $PROJECTS; do
    run "$WORK_DIR" "$PATH" "$project" plain "$round" mix test --seed 0
    run "$BASE_WORK_DIR" "$PATH" "$project" cover_base "$round" mix cover --seed 0
    run "$WORK_DIR" "$PATH" "$project" cover "$round" mix cover --seed 0
    run "$BASE_WORK_DIR" "$OTP_BIN:$PATH" "$project" cover_base_fixed_otp "$round" mix cover --seed 0
    run "$FIXED_WORK_DIR" "$OTP_BIN:$PATH" "$project" cover_fixed_otp "$round" mix cover --seed 0
  done
done
