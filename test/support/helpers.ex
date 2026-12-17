defmodule Cover.TestHelpers do
  @moduledoc false

  # Fixtures are compiled in the test VM with the transform. `mix cover`
  # passes the transform through ERL_COMPILER_OPTIONS, which Elixir 1.18 and
  # later read once per VM and cache in the `elixir_erl_compiler` persistent
  # term, and Elixir 1.17 reads on every compile. The tests set both the
  # cache and the variable. test/mix_cover_test.exs covers the environment
  # variable path end to end.
  # TODO: remove once Elixir has a supported instrumentation hook (design.md 7.1)

  @doc """
  Compiles `cover_transform` from priv into `dir` and loads it.
  """
  def load_transform(dir) do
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
  Compiles `file` with the transform, instrumenting files under `root`.
  Returns the compiled modules.
  """
  def compile_instrumented(file, root \\ nil) do
    root = root || Path.dirname(Path.expand(file))

    with_transform(root, fn ->
      file |> Path.expand() |> Code.compile_file() |> Enum.map(&elem(&1, 0))
    end)
  end

  def compile_string_instrumented(source, file) do
    with_transform(Path.dirname(file), fn ->
      source |> Code.compile_string(file) |> Enum.map(&elem(&1, 0))
    end)
  end

  defp with_transform(root, fun) do
    previous = {get(:cover_transform), get(:elixir_erl_compiler)}
    env = System.get_env("ERL_COMPILER_OPTIONS")
    debug_info = Code.get_compiler_option(:debug_info)
    :persistent_term.put(:cover_transform, {root, []})
    :persistent_term.put(:elixir_erl_compiler, [{:parse_transform, :cover_transform}])
    System.put_env("ERL_COMPILER_OPTIONS", "[{parse_transform,cover_transform}]")
    # The transform reads the definitions from the debug info, which mix test
    # turns off for test files.
    Code.put_compiler_option(:debug_info, true)

    try do
      fun.()
    after
      {transform, compiler} = previous
      put(:cover_transform, transform)
      put(:elixir_erl_compiler, compiler)

      if env,
        do: System.put_env("ERL_COMPILER_OPTIONS", env),
        else: System.delete_env("ERL_COMPILER_OPTIONS")

      Code.put_compiler_option(:debug_info, debug_info)
    end
  end

  defp get(key), do: :persistent_term.get(key, :undefined)
  defp put(key, :undefined), do: :persistent_term.erase(key)
  defp put(key, value), do: :persistent_term.put(key, value)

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
