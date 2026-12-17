defmodule Cover.Collect do
  @moduledoc false

  @doc """
  Reads the counters of every module whose beam is in `compile_path`, taking
  a protocol's beam from `consolidation_path` when it was consolidated, as
  Mix does.

  Returns `%{modules: modules, not_instrumented: not_instrumented}`.
  `modules` is `%{module => %{source: file, files: %{file => %{line => count}}}}`
  for every instrumented module, where `source` is the module's own source
  file. Every line with a probe is present; a line's count is the sum of its
  probes' counters. `not_instrumented` is `[{module, reason}]` for the
  modules without a probe table, where `reason` is `:no_debug_info`,
  `:erlang` or `:excluded` (the transform didn't include its source file).
  """
  def collect(compile_path, consolidation_path) do
    {modules, not_instrumented} =
      compile_path
      |> beams(consolidation_path)
      |> Enum.reduce({%{}, []}, fn {module, beam}, {modules, not_instrumented} ->
        case table(module, beam) do
          {:ok, table} -> {Map.put(modules, module, lines(module, table)), not_instrumented}
          :error -> {modules, [{module, reason(beam)} | not_instrumented]}
        end
      end)

    %{modules: modules, not_instrumented: Enum.sort(not_instrumented)}
  end

  @doc """
  Sets the counters of every loaded, instrumented module whose beam is in
  `compile_path` to zero.
  """
  def reset(compile_path, consolidation_path) do
    # A module without probes (only macros, for example) is loaded without
    # coverage, and code:reset_coverage/1 rejects it.
    for {module, beam} <- beams(compile_path, consolidation_path),
        :erlang.module_loaded(module),
        {:ok, {_files, probes}} <- [table(module, beam)],
        tuple_size(probes) > 0 do
      :code.reset_coverage(module)
    end

    :ok
  end

  @doc """
  Reads the counters of a loaded, instrumented module, in the same shape as
  the values of `collect/1`.
  """
  def module(module) do
    {:ok, table} = table(module, nil)
    lines(module, table)
  end

  defp beams(compile_path, consolidation_path) do
    consolidated = ls(consolidation_path)

    for file <- ls(compile_path), Path.extname(file) == ".beam", into: %{} do
      path = if file in consolidated, do: consolidation_path, else: compile_path
      {file |> Path.rootname() |> String.to_atom(), Path.join(path, file)}
    end
  end

  defp ls(path) do
    case File.ls(path) do
      {:ok, files} -> files
      {:error, _} -> []
    end
  end

  defp table(module, beam) do
    attributes =
      if :erlang.module_loaded(module) do
        module.module_info(:attributes)
      else
        case :beam_lib.chunks(String.to_charlist(beam), [:attributes]) do
          {:ok, {_, [attributes: attributes]}} -> attributes
          {:error, _, _} -> []
        end
      end

    case Keyword.fetch(attributes, Cover.Transform.attribute()) do
      {:ok, [{1, files, probes}]} -> {:ok, {files, probes}}
      _ -> :error
    end
  end

  defp reason(beam) do
    case :beam_lib.chunks(String.to_charlist(beam), [:debug_info]) do
      {:ok, {_, [debug_info: {:debug_info_v1, :elixir_erl, :none}]}} -> :no_debug_info
      {:ok, {_, [debug_info: {:debug_info_v1, :elixir_erl, _}]}} -> :excluded
      _ -> :erlang
    end
  end

  defp lines(module, {files, probes}) do
    # The compiler can copy a probe: into every place it inlines a function
    # (`@compile {:inline, ...}`), and when it duplicates a block for
    # different paths through a clause. Each copy has its own counter with
    # the same id.
    counts =
      if :erlang.module_loaded(module) and tuple_size(probes) > 0 do
        Enum.reduce(:code.get_coverage(:cover_id_line, module), %{}, fn {id, count}, acc ->
          Map.update(acc, id, count, &(&1 + count))
        end)
      else
        %{}
      end

    empty = files |> Tuple.to_list() |> Map.new(&{&1, %{}})

    lines =
      probes
      |> Tuple.to_list()
      |> Enum.with_index(1)
      |> Enum.reduce(empty, fn {{file_index, line}, id}, acc ->
        count = Map.get(counts, id, 0)
        update_in(acc, [elem(files, file_index - 1), line], &((&1 || 0) + count))
      end)

    %{source: elem(files, 0), files: lines}
  end
end
