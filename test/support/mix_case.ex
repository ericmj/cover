defmodule Cover.MixCase do
  @moduledoc false

  # Runs `mix cover` and `mix cover.report` in copies of the projects in
  # test/fixtures, through the real ERL_COMPILER_OPTIONS path in a child VM.
  # Each test module makes its own copy, so the modules run concurrently.

  use ExUnit.CaseTemplate

  using do
    quote do
      import Cover.MixCase

      @moduletag timeout: 300_000
    end
  end

  @doc """
  Copies the fixture project `name` to a new temporary directory, which is
  removed when the test (or the module, from `setup_all`) ends.
  """
  def copy_project(name \\ "project") do
    # Expanded, because Path.wildcard/1 reads the backslashes of a Windows
    # System.tmp_dir!/0 as escapes.
    dir = Path.expand("cover_#{name}_#{System.unique_integer([:positive])}", System.tmp_dir!())
    File.cp_r!(Path.expand("../fixtures/#{name}", __DIR__), dir)
    # _build goes first: on Windows File.rm_rf!/1 can't remove the symlinks
    # to the rebar dep's directories in it once their targets are gone.
    ExUnit.Callbacks.on_exit(fn ->
      File.rm_rf!(Path.join(dir, "_build"))
      File.rm_rf!(dir)
    end)

    dir
  end

  @doc """
  Replaces the `test_coverage` options in the project's mix.exs.
  """
  def set_test_coverage(dir, test_coverage) do
    mix_exs = Path.join(dir, "mix.exs")
    source = File.read!(mix_exs)

    replaced =
      Regex.replace(
        ~r/test_coverage: \[tool: Cover.*\],$/m,
        source,
        "test_coverage: #{test_coverage},"
      )

    ExUnit.Assertions.assert(replaced != source)
    File.write!(mix_exs, replaced)
  end

  @doc """
  Adds a test file that runs in partition 1 of 2: partitions take test files
  in sorted order, and sample_tests.exs runs in partition 2.
  """
  def add_negative_test(dir) do
    File.write!(Path.join(dir, "test/negative_tests.exs"), """
    defmodule NegativeTest do
      use ExUnit.Case
      test "negative", do: assert(Sample.classify(-1) == :negative)
    end
    """)
  end

  @doc """
  Lines of a text report by source line number.
  """
  def source_lines(report, range) do
    lines = report |> String.split("\n") |> Enum.drop(4)
    Enum.map(range, &Enum.at(lines, &1 - 1))
  end

  @doc """
  The sections of a text report as `{file, lines}`, without the branch
  sections appended after them.
  """
  def sections(report) do
    [report | _branches] = String.split(report, "\n\nBranches in ")

    for section <- String.split(report, "\n\nFile generated from ") do
      [header, "", _stars, "" | lines] = String.split(section, "\n")

      [file | _] =
        header |> String.replace_prefix("File generated from ", "") |> String.split(" by COVER ")

      {file, Enum.reject(lines, &(&1 == ""))}
    end
  end

  @doc """
  The branch points of `Sample` in lib/sample.ex after its test without the
  failing one, where `classify/1` ran `count` times with 1 and with 0.
  """
  def sample_points(count) do
    # Before Elixir 1.20, an `if` on a boolean is a `case` (see AstOracle).
    # The truthy arm's body is a literal, reported on the `if` line, or on
    # its own line (4) when Kernel gives its case the column of the call,
    # which the `if` then has too. The falsy arm's body starts on line 6.
    {column, truthy} = if Cover.TestHelpers.call_columns?(), do: {5, 4}, else: {nil, 3}

    {construct, arms} =
      if Version.match?(System.version(), "< 1.20.0"),
        do: {:case, [{"false", 6}, {"true", truthy}]},
        else: {:if, [{"truthy", truthy}, {"falsy", 6}]}

    [
      %{
        line: 3,
        column: column,
        construct: construct,
        arms:
          for({label, line} <- arms, do: %{label: label, line: line, column: nil, count: count})
      },
      %{
        line: 10,
        column: 8,
        construct: :def,
        arms: [
          %{label: "(0)", line: 10, column: 8, count: count},
          %{label: "(_)", line: 11, column: 8, count: 0}
        ]
      }
    ]
  end

  @doc """
  The line percentage and `"covered/total"` of lib/sample.ex when `covered`
  of its `total` lines ran and the `if`'s truthy arm ran. The arm's literal
  body (line 4) is counted on the `if`'s line, or, when Kernel gives its
  case the column of the call, on a line of its own, which adds a covered
  line.
  """
  def sample_lines(covered, total) do
    {covered, total} =
      if Cover.TestHelpers.call_columns?(), do: {covered + 1, total + 1}, else: {covered, total}

    {:erlang.float_to_binary(covered * 100 / total, decimals: 2), "#{covered}/#{total}"}
  end

  @doc """
  Line 4 of lib/sample.ex, the `if`'s literal truthy body, in a text report
  when the arm ran `count` times (see sample_lines/2).
  """
  def sample_literal_line(count) do
    if Cover.TestHelpers.call_columns?(),
      do: String.pad_leading("#{count}", 6) <> "..|        :positive",
      else: "        |        :positive"
  end

  @doc """
  A regex for the summary row of lib/sample.ex with the line and branch
  percentages `lines` and `branches`, such as `"60.00"`.
  """
  def sample_row(lines, branches) do
    ~r/\|\s+#{Regex.escape(lines)}%\s+\|\s+#{Regex.escape(branches)}%\s+\|\s+lib\/sample\.ex\s+\|/
  end

  @doc """
  The modules of `<dir>/cover/cover.etf`.
  """
  def etf_modules(dir) do
    %{modules: modules} =
      dir |> Path.join("cover/cover.etf") |> File.read!() |> :erlang.binary_to_term()

    modules
  end

  @doc """
  The arm counts of each branch point in a module's own source file, sorted
  within each point, so they don't depend on whether the Elixir version
  reports an `if` on a boolean as a `case` (see AstOracle).
  """
  def arm_counts(%{source: source, branches: branches}) do
    for point <- Map.fetch!(branches, source),
        do: point.arms |> Enum.map(& &1.count) |> Enum.sort()
  end

  @doc """
  arm_counts/1 of `Sample` in `dir`'s cover.etf.
  """
  def sample_arm_counts(dir), do: arm_counts(etf_modules(dir)[Sample])

  @doc """
  Runs `mix` with `args` in `dir`, with the environment variables in
  `opts[:env]` set. Returns `{output, exit_status}`.
  """
  def mix(dir, args, opts \\ []) do
    # As `mix cover --compile-time` starts its child, so that on Windows the
    # arguments don't go through cmd.exe here either.
    {executable, mix_args} = Mix.Tasks.Cover.mix_command()

    System.cmd(executable, mix_args ++ args,
      cd: dir,
      stderr_to_stdout: true,
      env: [
        {"COVER_PATH", File.cwd!()},
        {"MIX_ENV", nil},
        {"MIX_BUILD_PATH", nil},
        {"MIX_TEST_PARTITION", opts[:partition]},
        # The test VM sets it for its own compiles on Elixir 1.17.
        {"ERL_COMPILER_OPTIONS", Cover.TestHelpers.erl_compiler_options()}
        | erl_options_env(Keyword.get(opts, :env, []))
      ]
    )
  end

  # elixir.bat passes ELIXIR_ERL_OPTIONS to erl.exe as arguments. On Windows
  # mix_command/0 starts erl.exe without elixir.bat, so the options go in
  # ERL_AFLAGS, which erl reads before its arguments.
  defp erl_options_env(env) do
    case {:os.type(), List.keyfind(env, "ELIXIR_ERL_OPTIONS", 0)} do
      {{:win32, _}, {_, options}} ->
        aflags =
          Enum.join(Enum.reject([System.get_env("ERL_AFLAGS"), options], &(&1 in [nil, ""])), " ")

        List.keystore(env, "ERL_AFLAGS", 0, {"ERL_AFLAGS", aflags})

      _ ->
        env
    end
  end
end
