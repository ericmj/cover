# Cover

Line and branch coverage for Elixir test suites.

Cover places its probes on the expanded Elixir code of each module, which
it reads from the debug info in the module's beam when the tests start, and
the VM counts them with its native line counters (the `line_counters`
coverage mode, Erlang/OTP 27 and later). A line's count is the
number of times execution entered it. A branch point is a decision in code
you wrote, such as a `case` or an `if`, and each of its arms has its own
count. Cover writes text, HTML and lcov reports, and prints a summary with
one row per source file. The project's own Erlang modules get line probes
where Mix's `mix test --cover` places them, and branch points of their own
(see "Erlang modules").

`mix cover` runs `mix test --cover`. When the tests start, Cover
instruments the compiled modules from the debug info in their beams and
loads them in memory, so the beams in `_build/test/lib` don't change.

## Compared to `mix test --cover`

On its own, `mix test --cover` uses OTP's `cover`, which counts lines of the
Erlang code Elixir generates. Some of those lines don't match what ran in the
Elixir source. These are the counts from both tools after a test calls
`size(7)` and `total(["x"])`, where `String.to_integer("x")` raises (Elixir
1.20.5, OTP 29.2):

```text
  OTP  Cover
             |  def size(x) do
    1      1 |    cond do
    0      1 |      x > 10 -> :big
    1      1 |      x > 5 -> :mid
    0      0 |      true -> :small
             |    end
             |  end
             |
             |  def total(list) do
           1 |    list
           1 |    |> Enum.map(&String.to_integer/1)
    0      0 |    |> Enum.reject(&(&1 > 100))
    1      0 |    |> Enum.sum()
             |  end
```

OTP's `cover` reports `x > 10` as missed although the condition ran, and
`Enum.sum()` as covered although the pipeline raised before reaching it.

Cover also reports code that `mix test --cover` leaves out or gets wrong:

* Branches. In `if(x, do: a(), else: b())` on one line, OTP's `cover` counts
  the line. Cover also shows that `b()` never ran.
* Branches that are only a literal, such as `else: :error` or `x || :none`.
  OTP's `cover` has no line for them. Cover counts them as branch arms.
* The `else` of a `with` when it has a single clause with a literal body. It
  has no line in OTP's `cover`.
* EEx templates compiled with `EEx.function_from_file/5`, and functions a
  `location: :keep` macro from another file defines. OTP's `cover` skips both.
  Cover reports them under the template's or the macro's file, when that file
  is in your project.
* Macros. They run while the project compiles, before `mix test --cover`
  starts counting, so it reports their lines as missed. Cover leaves them out,
  or counts them with `--compile-time`.
* Modules compiled without debug info. Neither tool can count them. They're
  missing from the `mix test --cover` report without a message, and Cover
  prints a warning that lists them.

## Installation

Add `cover` to the dependencies in `mix.exs`, set it as the coverage tool,
and run its tasks in the test environment:

```elixir
def project do
  [
    app: :my_app,
    version: "0.1.0",
    deps: deps(),
    test_coverage: [tool: Cover]
  ]
end

def cli do
  [preferred_envs: [cover: :test, "cover.report": :test]]
end

defp deps do
  [
    {:cover, "~> 0.1", only: :test, runtime: false}
  ]
end
```

`preferred_envs` is needed because Cover is a test-only dependency, so
`mix cover` and `mix cover.report` don't exist in the `dev` environment.

## Usage

```console
mix cover
```

`mix cover` takes the same arguments as `mix test` and passes them on:

```console
mix cover test/my_app/accounts_test.exs --seed 0
```

Instrumented modules are kept in `_build/test/cover/cache`. A module is
instrumented again when its beam changes, and every module is when Cover,
the project root, the dependencies or the coverage mode change. A module is
instrumented when its source file is under the project root, outside
`deps`, the build directory and the directories of path dependencies, and
isn't an `.exs` file. For an Erlang module the
source file is the `.erl` file Mix compiles. Code a module takes from
other files, such as an EEx template from `EEx.function_from_file/5`, a
`location: :keep` macro or an Erlang `-include` file, is reported under
those files.

When the tests have run, Cover prints the summary, writes the reports to
`cover/` and warns about modules it couldn't instrument. `mix cover` exits
with the status of `mix test`, or with status 3 when the coverage is below
the threshold (see `:summary` below), also when tests failed.

Outside an umbrella, `mix test --cover` with `tool: Cover` gives the same
results as `mix cover`.

### Partitioned test runs

As with `mix test --cover`, a partitioned run exports its results instead
of writing a report. Each partition writes `cover/<partition>.cover`, and
`mix cover.report` merges them and writes the report:

```console
MIX_TEST_PARTITION=1 mix cover --partitions 2
MIX_TEST_PARTITION=2 mix cover --partitions 2
mix cover.report
```

When the partitions run on different machines, copy their `.cover` files
into the output directory of the machine that runs `mix cover.report`.
Exports store paths relative to the project root, so checkouts at
different paths merge. `mix test`'s `--export-coverage name` and
`test_coverage: [export: name]` also export, to `cover/<name>.cover`.

`mix cover.report` sums the counts of each line and each arm, then prints
the summary and applies the thresholds. It stops with an error when the
output directory has no `.cover` files, when a source file differs between
two exports, when an export has another export format version, and when
two exports have different branch points for the same file (for example
partitions run on Elixir versions that place them differently, or with and
without `--compile-time`).

### Umbrella projects

Run `mix cover` at the umbrella root. Every child app needs `cover` in its
dependencies and `test_coverage: [tool: Cover]`; `mix cover` checks the
`:tool` setting before it starts and names the children that are missing it. The root
needs the `preferred_envs` above.

Cover writes one report for all children, in the root's output directory,
with the root's `:format`, `:output`, `:summary` and `:ignore_modules`.
`:counts` is read from each child's `test_coverage`, since each child's
tests load its modules. When tests fail and the coverage is below the
threshold, `mix cover` exits with the test failure status (2), not 3. Each
module's counts come from the tests of its own app: calls from another
app's tests aren't counted, as with `mix test --cover`. In a partitioned
run the root exports the results of all children, and `mix cover.report`
runs at the root.

### Compile-time coverage

By default Cover instruments the modules when the tests start, so calls
made while the project compiled (module bodies, module attributes, macros)
aren't counted, and macros get no probes, so their lines aren't executable.
`--compile-time` counts them:

```console
mix cover --compile-time
```

`mix cover` then runs the tests in a child VM that compiles the project
with a parse transform into `_build/test/cover`. Public macros
(`defmacro`) get probes, and the counts include every call the child VM
makes before the tests start: while compiling (macros, and
the functions that module bodies, module attributes and macros call), and
in tasks the `test` alias runs first, such as `ecto.migrate`. `mix cover`
compiles the project's own apps again on every run with the flag, so the
counts don't depend on which files changed since the last run. Turning the
flag on or off also recompiles them. Dependencies aren't recompiled. A
compile in another OS process, such as a `test` alias that builds an escript with
`Mix.shell().cmd("mix escript.build", ...)`, counts in that process, and its
counts are lost; the child VM then finds nothing left to compile.

A macro expanded in the module that defines it runs from that module's
definitions in memory, not from the instrumented module, so that expansion
and the local functions it calls aren't counted. A public macro used both
in its own module and in others counts only the expansions in other
modules. `defmacrop` can only be expanded in its own module and gets no
probes. `Record.defrecord/2` defines public macros on its own line, so a
record used only in the module that defines it adds a line that is
executable and stays at 0.

The project's Erlang modules are instrumented before Mix compiles its
Elixir files, so module bodies, module attributes and macros that call
them are counted. Erlang code that runs while Mix compiles the Erlang
modules, such as a parse transform of the project's own, isn't counted.
In an umbrella, the children's Erlang modules are instrumented only when
their tests are about to run, so the calls made to them while the children
compile aren't counted.

In a partitioned run every partition compiles the project, and only
partition 1 keeps the counts from compiling, so `mix cover.report` counts
them once.

## Configuration

Cover reads these options from `test_coverage` in `mix.exs`:

* `:tool`: `Cover`. Required.

* `:format`: the reports to write, `:text`, `:html` or `:lcov`, or a list
  of them. Defaults to `:text`. Mix's own tool defaults to `:html`.

* `:output`: the directory for reports and exports. Defaults to `"cover"`.

* `:summary`: `false` turns off the summary table and the thresholds. A
  keyword list sets the thresholds:
  * `:threshold`: the line coverage percentage below which the task exits
    with status 3. Defaults to 90.
  * `:branch_threshold`: the same for branch coverage. Not set by default,
    and not checked when no module has branch points.

* `:counts`: `false` loads the instrumented modules in `line` coverage mode
  instead of `line_counters`. The reports then count 1 for
  each module that ran a line or arm and 0 for one that didn't run. Each probe sets a
  byte instead of incrementing a counter that all processes running the
  line share, which makes CPU-bound code that many processes run at once
  faster. Defaults to `true`. With `--compile-time`, changing it recompiles
  the project's own apps.

* `:ignore_modules`: modules to leave out of the reports, the totals and
  the warning about modules that aren't instrumented. Each entry is a
  module, or a regex matched against the module name as `inspect/1` prints
  it. There's no option to ignore paths.

* `:export`: a name. The run writes `<output>/<name>.cover` for
  `mix cover.report` instead of a report.

For example:

```elixir
test_coverage: [
  tool: Cover,
  format: [:html, :lcov],
  summary: [threshold: 80, branch_threshold: 70],
  ignore_modules: [MyApp.Release, ~r/^MyAppWeb\.Telemetry/]
]
```

On Elixir 1.21 and later, `mix test --coverage-format html|text` replaces
`:format` for one run, and `mix cover` passes the flag on. At an umbrella
root the report uses the root's `:format`. Elixir 1.20 and
older reject it.

## Reports

Every run that writes reports writes `cover/cover.etf`, the raw counts in the Erlang external
term format, `cover/uncovered.txt`, and the reports selected by `:format`.

### Summary

```
| Percentage | Branches | File                |
|------------|----------|---------------------|
|      0.00% |        - | lib/compile_time.ex |
|      0.00% |        - | lib/macros.ex       |
|      0.00% |        - | lib/point.ex        |
|     33.33% |        - | lib/kept.ex         |
|     50.00% |        - | lib/uses_kept.ex    |
|     80.00% |  100.00% | lib/sample.ex       |
|    100.00% |   50.00% | lib/template.eex    |
|------------|----------|---------------------|
|     57.14% |   83.33% | Total               |
```

The summary has one row per source file with executable lines, with its
path relative to the project root, sorted by percentage and then path. A
line counts once however many modules have code on it (several modules in
one file, `defimpl` for several types, a `location: :keep` macro's file,
an EEx template), so the totals are the totals of `lcov.info`. The
`Branches` column shows the share of arms taken, or `-` for a file without
branch points, and is left out when no module has any.

### Text

`cover/<module>.txt` per module, for example
`cover/Elixir.MyApp.Accounts.txt`, in the format
`mix test --cover --coverage-format text` writes (OTP cover's text
analysis): the module's source file with each line's count. Each other
file the module has lines in follows in its own section. Then each file
with branch points gets a section with one line per point: its line and
column (`-` when it has none), its construct, and each arm's label and
count.

```
Branches in /home/me/sample/lib/sample.ex
3:- if  truthy=1 falsy=2
10:8 def  (0)=1 (_)=1
```

### HTML

`cover/index.html` lists the source files with their line and branch
percentages and covered counts, and links to `cover/<module>.html`, a page
per module with its source files and each line's count. Covered, uncovered
and partly covered lines are marked in the gutter. A line with branch
points shows the arms taken out of all arms on the line (`3/4`), is marked
partial when it ran and an arm didn't, and lists each point and arm with
its position and count when the `3/4` is clicked. Each line has an anchor,
such as `Elixir.MyApp.Accounts.html#L42`.

The pages share `cover/cover.css` and `cover/cover.js`, load nothing from
the network and work opened from disk. They read without JavaScript. With
it, the index sorts by file, line or branch percentage and filters by file
or module name (`/` focuses the filter), and module pages jump to the next
and previous block of uncovered lines with `n` and `p`.

The source of `.ex` and `.exs` files is syntax highlighted when
[makeup_elixir](https://hex.pm/packages/makeup_elixir) is loaded in the VM
that writes the report. To turn it on, add it to the project's
dependencies for the test environment:

```elixir
{:makeup_elixir, "~> 1.0", only: [:dev, :test]}
```

`:dev` is there for projects with ex_doc, which depends on makeup_elixir
in `:dev`; Mix refuses a dependency whose `:only` leaves out an
environment another dependency needs it in.

### lcov

`cover/lcov.info` has one record per source file, with paths relative to
the project root, as Codecov and Coveralls expect. Each line with a probe
has a `DA` line, and each arm of a branch point a `BRDA` line, followed by
`BRF` and `BRH`.

Branch records change what coverage services show. Codecov counts a line
with an arm that wasn't taken as partial, not as hit, so a project's
Codecov percentage drops when arms aren't tested while its line coverage
stays the same
([Codecov community](https://community.codecov.io/t/coverage-seems-to-be-off/2077)).
Coveralls includes branches in its total only when the repository setting
"Branch coverage: include in aggregate %" is on
([coveralls-public#1632](https://github.com/lemurheavy/coveralls-public/issues/1632)).

### uncovered.txt

`cover/uncovered.txt` lists the lines and branch arms that never ran, one
per line, in the `FILE:LINE:` shape of compiler and grep output, so a
coding agent or a shell pipeline can get the gaps of one file with a
single `grep`. It's written on every run that writes reports, whatever
`:format` says, and by `mix cover.report`. The run prints
`Generated coverage gaps in "cover/uncovered.txt"` after the other
"Generated" lines.

```
# Coverage gaps by file, one line per gap:
#   FILE: totals
#   FILE:LINE: uncovered: SOURCE   the line never ran
#   FILE:LINE: partial: SOURCE  # CONSTRUCT: ARM=COUNT ...   the line ran, but an arm with =0 never did
lib/sample.ex: 3 uncovered lines, 1 partial branches, lines 70.00% (7/10), branches 75.00% (3/4)
lib/sample.ex:10: partial:   defp negative(0), do: :zero  # def: (0)=1 (_)=0
lib/sample.ex:11: uncovered:   defp negative(_), do: :negative
lib/sample.ex:14: uncovered:     :never
lib/sample.ex:22: uncovered: defimpl Sample.Size, for: List do
```

The file starts with the four lines above. Each source file with a line
that never ran or a partial branch point follows in a block, sorted by
path, with paths relative to the project root as in lcov. Files without
gaps are left out. Lines and branch points are grouped by file as in the
summary, so a line's count is the sum over every module with code on it.

A block starts with the file's totals,
`PATH: U uncovered lines, P partial branches, lines X% (c/t)`, followed by
`, branches Y% (c/t)` when the file has branch points. Then, in line
order, comes `PATH:LINE: uncovered: SOURCE` for each line with count 0 and
`PATH:LINE: partial: SOURCE` for each line that ran and has a branch point
with an arm at 0. A line with such points ends in
`  # CONSTRUCT: LABEL=COUNT ...`, the points separated by `; `, with the
arm labels of the text report's Branches section. A point whose arms are
all 0 on a line that never ran isn't shown, because the line is listed as
uncovered already.

The source text is read when the report is written and printed as it is
in the file. A file that can't be read gets its entries without it. In an
umbrella, the file is written once at the root, with paths such as
`apps/alpha/lib/alpha.ex`.

The gaps of one file, and only its lines that never ran:

```
grep '^lib/foo.ex:' cover/uncovered.txt
grep '^lib/foo.ex:[0-9]*: uncovered:' cover/uncovered.txt
```

## Branch coverage

Only control flow you wrote is a branch point. The `case`, `cond`, `with`,
`receive`, `try`, `fn` and function clauses a macro generates have none,
which leaves out, for example, the code `Logger` calls and
`defprotocol`/`defimpl` expand to. A Kernel `if`, `unless`, `&&`, `||`,
`and` or `or` is a point when you wrote what it branches on (the condition,
the left operand), also when you pass it to a macro that generates the
operator.

The points and their arms:

* `case`: each clause
* a function with two or more clauses: each clause
* `fn` with two or more clauses: each clause
* `if`, `unless`: truthy, falsy
* `&&`, `||`, `and`, `or`: right operand, short-circuit
* `cond`: each clause, and "no clause matched" unless the last condition
  is a truthy atom such as `true`
* each `<-` step of a `with` whose left side isn't a variable: matched, not
  matched
* `with ... else`: each `else` clause
* `receive`: each clause, `after`
* `try` with `rescue` or `catch`: completed, each `rescue` and `catch`
  clause
* `try ... else`: each `else` clause

A point needs at least two arms. `!`, `!!`, guards and `for` filters aren't
points, and the clauses Elixir adds for a failed match (a `case` without a
matching clause, `and` on a non-boolean) have no arm.

An arm of a clause is labelled with its patterns and guard. For a `->`
clause they're printed as you wrote them, read from the source file; a
clause a macro generates, a clause in a template and a function clause are
printed from the expanded code, with aliases and operators expanded
(`:erlang.is_atom(x)`).

With `counts: true` (the default), the VM counts a branch probe natively
when it's the only probe of its module on its line. Other branch probes
are counted with `:counters` of the module's own, which costs more per
evaluation.

## Erlang modules

Cover instruments the `.erl` files Mix compiles from the project's
`erlc_paths` (`src/` by default), including the ones it generates from
`.xrl` and `.yrl` files. Erlang dependencies aren't instrumented, as with
Elixir ones.

As OTP's `cover` does, Cover instruments an Erlang module once Mix has
compiled it: it reads the abstract code that the module's debug info holds,
adds the probes, compiles it again and replaces the module's `.beam` file.
The abstract code is saved after the module's own parse transforms have
run, so a transform such as `ms_transform` (`ets:fun2ms/1`) never sees the
probes, and lines a transform adds or removes are the ones
`mix test --cover` reports. A module compiled without debug info
(`erlc_options: [debug_info: false]`) or with `:deterministic`, which
leaves the directory out of the source path, isn't instrumented, and
Cover's warning lists it.

Line probes go where OTP's `line_coverage` compiler option and its `cover`
tool put them, so an Erlang module's executable lines and counts are the
ones `mix test --cover` reports. Code from another file, which the
preprocessor marks with `-file` attributes, is reported under that file
when the file is instrumented: a function in an `-include`d project `.hrl`
under the `.hrl`, and the actions of a leex or yecc file under the `.xrl`
or `.yrl`. Code from files outside the project, such as OTP's headers, has
no probes. `mix test --cover` reports only the module's own file.

The branch points and their arms:

* a function with two or more clauses: each clause
* `case`: each clause
* `if`: each clause, and "no clause matched" unless the last guard is
  `true`
* `receive`: each clause, `after`
* `try` with `catch`: completed, each `catch` clause
* `try ... of`: each `of` clause
* `fun` with two or more clauses: each clause
* each `?=` step of a `maybe` whose left side isn't a variable: matched,
  not matched
* `maybe ... else`: each `else` clause
* `andalso`, `orelse` outside guards: right operand, short-circuit

Control flow a macro expands to isn't a point: the preprocessor gives the
tokens of a macro's body locations inside the macro call, so a construct is
a point when its keyword is at its location in the source. A `?LOG_INFO` call,
which expands to a `case`, has none. Function clauses have no keyword, so
the clauses of a function a macro defines are a point. Code parsed without
columns (`erlc_options: [{error_location, line}]`) has no points.
In a module leex or yecc generated, only the actions, reported under the
`.xrl` or `.yrl` file, have points: the generated scanner or parser has
none.

## Supported versions

Cover needs Elixir 1.17 or later and Erlang/OTP 27 or later. OTP 27 is the
first release with the `line_counters` coverage mode and
`code:get_coverage(cover_id_line, Module)`.

CI runs the tests on Ubuntu with these versions, on Windows with Elixir
1.20 and OTP 29, and on Elixir main with OTP 29, where failures don't fail
the build:

| Elixir | Erlang/OTP |
|---|---|
| 1.17 | 27 |
| 1.18 | 27 |
| 1.19 | 27, 28 |
| 1.20 | 27, 28, 29 |

Before Elixir 1.20, an `if`, `unless`, `and`, `or`, `!` or `!!` whose
condition returns a boolean (a comparison, `is_nil/1`, `not`) can't be told
apart from a `case` you wrote. Cover reports it as a `case` point with a
`false` and a `true` arm, in that order. The counts are correct. Kernel
operators that a macro generates with `quote generated: true`, with a
condition the caller passed in, are also points before Elixir 1.20. An
`if` or `unless` whose branches are the literals `true` and `false`
(`if(x, do: true, else: false)`) is no point before Elixir 1.20.

## Limitations

* Default-argument clauses, unreachable private functions and
  `__struct__/0,1` get no probes, so a `defstruct` line isn't executable.
  Macros get no probes and code that runs at compile time isn't counted
  unless you pass `--compile-time`. With it, a macro expanded in its own
  module isn't counted, and `defmacrop` gets no probes.
* A literal `if` or `unless` body (`else: :default`) and a literal operand
  of `&&` or `||` are counted on the line of the `if` or the operator.
* A `def` clause is counted on the line its written body starts on. A body
  whose first statement has no line of its own (a literal, `alias`,
  `require` or `import`, or a `quote` before Elixir 1.20) is counted on the
  line of its clause instead when a macro generates the `def`, when the
  clause comes from `@file`, and when `unquote_splicing` in the head changes
  the number of arguments.
* Modules compiled without debug info and modules whose source file isn't
  instrumented, Erlang modules from outside the project among them, are
  missing from the reports. Cover prints a warning that lists them and why.
* An instrumented Erlang module has no `Docs` chunk, so `Code.fetch_docs/1`
  finds no docs for it while the tests run. The abstract code it's compiled
  from has no `-doc` attributes, as with `mix test --cover`.
* yecc writes each action into a function whose first two lines come from
  its template, and numbers them in the `.yrl` from two lines before the
  action's rule. They count on those lines, which hold other rules or
  declarations, so a rule that never ran can show as covered.
* Code a macro generates with the macro's own line (`quote bind_quoted:`)
  is counted on the macro's line.
* In a function from a `location: :keep` macro, code the macro takes from
  the caller keeps the caller's line numbers but is filed under the macro's
  file, so its counts land on unrelated lines of that file. Lines past the
  end of the file are dropped.
* A template compiled with `EEx.function_from_string/5` is numbered from
  the call's line unless you pass `line:`.
* A HEEx tag line is counted once per dynamic attribute. Whether it's
  covered isn't affected.
* Conditions without a column aren't branch points: a literal
  (`if true`), a module attribute (`if @flag`), a macro call without
  arguments you wrote, conditions in HEEx `{...}` expressions and
  attribute values, and conditions on an `@assign` in Phoenix templates
  (`<%= if @username do %>`). A `case`, `cond`, `with`, `receive`, `try` or
  `fn` in code parsed without columns has no point either: HEEx `{...}`
  expressions and attribute values, and projects whose
  `elixirc_options: [parser_options: ...]` leave out `columns: true`.
* With `counts: false` the VM reports covered lines by line number only.
  When a module has code from several files (`location: :keep`,
  `embed_templates`) and a line number ran in one of them, the line is
  reported as covered in each of them.
* A module that is purged and loaded again during the tests loses the
  line counts and the branch counts the VM keeps; the branch counts Cover
  keeps itself survive. meck, and Mock built on it, do this when they
  unload a mock of a module, and Mimic and Patch replace modules too, so
  mocking one of the project's own modules with them loses those counts.
  Mox defines new modules and isn't affected, and neither is mocking a
  dependency, which Cover doesn't instrument. Mix's own tool keeps the
  counts with meck and Mimic, which export `:cover` data before they
  replace a module.
* A project module mocked with Mock (meck) stops counting once the mock is
  removed, because meck loads the module again from its beam in
  `_build/test/lib`, which isn't instrumented.
* With `--compile-time`, the tests run in a child VM, which inherits
  `MIX_BUILD_PATH`, `ERL_COMPILER_OPTIONS`, `ELIXIR_ERL_OPTIONS` (on
  Windows, `ERL_AFLAGS` with your `ELIXIR_ERL_OPTIONS`) and `COVER_*`. A
  test that starts `mix` or `elixir` in a subprocess, or builds another
  project with `Mix.Project.in_project/4`, gets them too, and tests that
  hard-code `_build/test` paths fail because the build is
  `_build/test/cover`.
* On Windows, `mix cover --compile-time` passes `ELIXIR_ERL_OPTIONS` to the
  child in `ERL_AFLAGS`, where erl reads an unquoted `\` as an escape
  character. Write paths in it with `/` or in double quotes.
* With `applications:` set in `def application`, Mix removes Cover's code
  path before the tests start, and `mix cover` fails. Setting
  `prune_code_paths: false` in `def project`, or listing `:cover` in
  `applications:`, keeps it.

## License

Cover is released under the Apache License 2.0.
