defmodule Cover.Collect do
  @moduledoc false

  @doc """
  Reads the counters of every instrumented module whose beam is in `paths`.

  Returns `%{module => %{source: file, files: %{file => %{line => count}}}}`,
  where `source` is the module's own source file. Every line with a probe is
  present; a line's count is the sum of its probes' counters.

  Beams in later paths win over earlier ones, so a consolidated protocol
  replaces the protocol module from the compile path, as in Mix.
  """
  def collect(paths) do
    paths
    |> beams()
    |> Enum.flat_map(fn {module, beam} ->
      case table(module, beam) do
        {:ok, table} -> [{module, lines(module, table)}]
        :error -> []
      end
    end)
    |> Map.new()
  end

  @doc """
  Sets the counters of every loaded, instrumented module whose beam is in
  `paths` to zero.
  """
  def reset(paths) do
    # A module without probes (only macros, for example) is loaded without
    # coverage, and code:reset_coverage/1 rejects it.
    for {module, beam} <- beams(paths),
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

  defp beams(paths) do
    for path <- paths,
        file <- ls(path),
        Path.extname(file) == ".beam",
        into: %{},
        do: {file |> Path.rootname() |> String.to_atom(), Path.join(path, file)}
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
