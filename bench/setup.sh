#!/usr/bin/env bash
# Prepares $WORK_DIR: clones of decimal, hex_solver and ecto at the commits
# pinned in coverage-research/bench/setup.sh, with this checkout of Cover as a
# test dependency. With COVER_TOOL=cover, Cover is the project's
# test_coverage tool; without it the project uses Mix's default (OTP :cover),
# so `mix test --cover` and `mix cover` run on the same sources.
set -euo pipefail

: "${WORK_DIR:?}"
COVER_PATH="$(cd "$(dirname "$0")/.." && pwd)"
export MIX_ENV=test

PROJECTS=(
  "decimal /Users/ericmj/code/decimal ae9c16427f7cd42556606f2be4f0f8515d794619"
  "hex_solver /Users/ericmj/code/hex_solver ae3c0b1f6e669eb1eb9da4da1025051fdac04d8c"
  "ecto /Users/ericmj/code/ecto 379dd0df6289c69bcb7413236d96cb06345f463f"
)

mkdir -p "$WORK_DIR"

for entry in "${PROJECTS[@]}"; do
  read -r name src sha <<<"$entry"
  dir="$WORK_DIR/$name"

  if [ ! -d "$dir" ]; then
    git clone -q --no-checkout "$src" "$dir"
    git -C "$dir" checkout -q "$sha"
    # Dependencies are copied from the source checkout to avoid network
    # access; deps.get below only fetches what doesn't match mix.lock.
    cp -R "$src/deps" "$dir/deps"

    COVER_PATH="$COVER_PATH" perl -0pi -e '
      s/(def project(\(\))? do\s*\n\s*\[)/$1\n      test_coverage: if(System.get_env("COVER_TOOL") == "cover", do: [tool: Cover], else: []),/;
      s/(defp deps(\(\))? do\s*\n\s*\[)/$1\n      {:cover, path: "$ENV{COVER_PATH}", only: :test, runtime: false},/;
    ' "$dir/mix.exs"
    grep -q 'tool: Cover' "$dir/mix.exs"
    grep -q ':cover, path:' "$dir/mix.exs"
  fi

  (
    cd "$dir"
    mix deps.get >/dev/null
    mix deps.compile >/dev/null
    mix compile >/dev/null
  )
done
