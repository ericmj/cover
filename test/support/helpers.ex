defmodule Cover.TestHelpers do
  @moduledoc false

  # Instrumented modules are compiled in the test VM with the transform.
  # `mix cover` passes it through ERL_COMPILER_OPTIONS, which Elixir 1.18 and
  # later read once per VM and cache in the `elixir_erl_compiler` persistent
  # term, and Elixir 1.17 reads on every compile. setup_transform/0 sets the
  # cache, the variable on Elixir 1.17, and the transform's root once for the
  # whole test run, so tests compiling in parallel see the same settings: a
  # module is instrumented when its file is under instrumented_root/0, which
  # is a directory no other code in the test VM is compiled from.
  # test/mix_cover_test.exs covers the environment variable path end to end.

  @doc """
  Compiles `cover_transform` from priv into a temporary directory, loads it
  and makes every module compiled from a file under `instrumented_root/0` go
  through it.
  """
  def setup_transform do
    dir = Path.join(System.tmp_dir!(), "cover_test_#{System.os_time()}")
    load_transform(dir)
    :persistent_term.put(:cover_transform, {instrumented_root(), []})
    :persistent_term.put(:elixir_erl_compiler, [{:parse_transform, :cover_transform}])

    :persistent_term.put(
      {__MODULE__, :erl_compiler_options},
      System.get_env("ERL_COMPILER_OPTIONS")
    )

    if Version.match?(System.version(), "< 1.18.0") do
      System.put_env("ERL_COMPILER_OPTIONS", "[{parse_transform,cover_transform}]")
    end

    :ok
  end

  @doc """
  ERL_COMPILER_OPTIONS as it was before setup_transform/0, for OS processes
  the tests start.
  """
  def erl_compiler_options, do: :persistent_term.get({__MODULE__, :erl_compiler_options})

  @doc """
  The directory whose files the transform instruments in the test VM.
  Sources are compiled from strings with a path in it, and
  compile_string_instrumented/2 also writes them there, where
  `Cover.Instrument` reads the clauses as written.
  Expanded, as `Cover.Instrument` expands the files of `location: :keep`
  clauses: on Windows that lowercases the drive letter of
  `System.tmp_dir!/0` and turns its backslashes into forward slashes.
  """
  def instrumented_root, do: Path.expand("cover_instrumented", System.tmp_dir!())

  @doc """
  The path of `name` under `instrumented_root/0`.
  """
  def instrumented_path(name), do: Path.join(instrumented_root(), name)

  @doc """
  Whether Kernel's `if`, `unless`, `&&`, `||`, `and` and `or` give the case
  they expand to the column of their call.
  """
  def call_columns? do
    {:macro, Kernel, expand} = Macro.Env.expand_import(__ENV__, [line: 1, column: 1], :if, 2)
    {:case, meta, _} = expand.([line: 1], [true, [do: 1]])
    Keyword.has_key?(meta, :column)
  end

  defp load_transform(dir) do
    File.mkdir_p!(dir)

    Mix.Tasks.Cover.compile_transform(
      Application.app_dir(:cover, "priv/cover_transform.erl"),
      dir
    )

    :code.purge(:cover_transform)

    {:module, :cover_transform} =
      :code.load_abs(String.to_charlist(Path.join(dir, "cover_transform")))

    :ok
  end

  @doc """
  Compiles `source` as the file `file` with debug info, which the transform
  and `Cover.Instrument` read the definitions from. The transform instruments
  it when `file` is under `instrumented_root/0`. Returns `[{module, binary}]`.
  """
  def compile_string(source, file) do
    # mix test turns debug info off while it runs the tests. Every test that
    # compiles turns it on, so tests running in parallel agree on it.
    Code.put_compiler_option(:debug_info, true)
    Code.compile_string(source, file)
  end

  @doc """
  Writes `source` to `instrumented_path(name)`, compiles it as that file and
  creates the own counters of its modules, as Cover.start/2 does. Returns the
  compiled modules.
  """
  def compile_string_instrumented(source, name) do
    source |> compile_string_instrumented_binaries(name) |> Enum.map(&elem(&1, 0))
  end

  @doc """
  compile_string_instrumented/2, returning `[{module, binary}]`.
  """
  def compile_string_instrumented_binaries(source, name) do
    file = instrumented_path(name)
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, source)
    binaries = compile_string(source, file)
    Enum.each(binaries, fn {module, _binary} -> Cover.Collect.reset_own(module) end)
    binaries
  end

  @doc """
  Instruments the modules of `binaries` again from the `elixir_v1` debug info
  in them, as Cover.Load does after compile, and loads them in place of the
  modules the transform instrumented, with their own counters set to zero.
  The transform leaves the debug info as Elixir wrote it. Returns the probe
  table of each module.
  """
  def load_after_compile(binaries) do
    included = Cover.Transform.included(instrumented_root(), [])

    for {module, binary} <- binaries, into: %{} do
      {:ok, ^module, instrumented, table} = Cover.Transform.elixir_beam(binary, included)
      Cover.Collect.reset_own(module, Cover.Collect.table_map(table), true)
      :code.purge(module)
      {:module, ^module} = :code.load_binary(module, ~c"#{module}.beam", instrumented)
      {module, table}
    end
  end

  @doc """
  Per-line counts of the given loaded, instrumented modules, for lines in
  their own source files.
  """
  def line_counts(modules) do
    modules
    |> Enum.map(&Cover.Collect.module/1)
    |> Enum.reduce(%{}, fn %{source: source, files: files}, acc ->
      Map.merge(acc, Map.fetch!(files, source), fn _line, a, b -> a + b end)
    end)
  end

  @doc """
  Parses `# cov: N ...` annotations into `%{line => [counts]}`.
  """
  def annotations(source) do
    annotated(source, ~r/# cov: ([0-9 ]+?)\s*(?:# line: \d+)?$/, fn counts ->
      counts |> String.split() |> Enum.map(&String.to_integer/1)
    end)
  end

  @doc """
  Parses `# line: N` annotations into `%{line => count}`.
  """
  def line_annotations(source) do
    annotated(source, ~r/# line: (\d+)$/, &String.to_integer/1)
  end

  defp annotated(source, regex, fun) do
    source
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {text, line} ->
      case Regex.run(regex, text) do
        [_, value] -> [{line, fun.(value)}]
        nil -> []
      end
    end)
    |> Map.new()
  end

  @doc """
  Parses lcov `content` into `%{file => %{da: %{line => count}, lf: n, lh: n}}`.
  A record with branch data also has `brda: [{line, block, branch, taken}]`,
  in file order, with `taken` an integer or `"-"`, and `brf` and `brh`.
  """
  def parse_lcov(content) do
    import ExUnit.Assertions
    assert String.ends_with?(content, "end_of_record\n")

    content
    |> String.split("end_of_record\n", trim: true)
    |> Map.new(fn record ->
      ["SF:" <> file | fields] = String.split(record, "\n", trim: true)

      record =
        Enum.reduce(fields, %{da: %{}}, fn
          "DA:" <> da, acc ->
            [line, count] = da |> String.split(",") |> Enum.map(&String.to_integer/1)
            refute Map.has_key?(acc.da, line)
            put_in(acc, [:da, line], count)

          "LF:" <> n, acc ->
            Map.put(acc, :lf, String.to_integer(n))

          "LH:" <> n, acc ->
            Map.put(acc, :lh, String.to_integer(n))

          "BRDA:" <> brda, acc ->
            [line, block, branch, taken] = String.split(brda, ",")
            taken = if taken == "-", do: taken, else: String.to_integer(taken)

            brda =
              {String.to_integer(line), String.to_integer(block), String.to_integer(branch),
               taken}

            Map.update(acc, :brda, [brda], &(&1 ++ [brda]))

          "BRF:" <> n, acc ->
            Map.put(acc, :brf, String.to_integer(n))

          "BRH:" <> n, acc ->
            Map.put(acc, :brh, String.to_integer(n))
        end)

      {file, record}
    end)
  end

  def purge(modules) do
    for module <- modules do
      :code.purge(module)
      :code.delete(module)
    end
  end
end
