defmodule Mix.Tasks.CoverTest do
  # Runs `mix cover` in a copy of test/fixtures/project, through the real
  # ERL_COMPILER_OPTIONS path in a child VM.
  use ExUnit.Case, async: false

  @moduletag timeout: 300_000

  setup_all do
    %{dir: copy_project()}
  end

  test "runs the tests with coverage and writes the text report", %{dir: dir} do
    {output, status} = mix(dir, ["cover", "--exclude", "fail"])
    assert status == 0, output
    assert output =~ "Result: 1 passed, 1 excluded"
    assert output =~ ~r/\|\s+60\.00%\s+\|\s+Sample\s+\|/

    report = File.read!(Path.join(dir, "cover/Elixir.Sample.txt"))
    assert report =~ ~r"^File generated from /.*/lib/sample.ex by COVER"

    # The literal bodies (:positive, :never) are counted on the line of the
    # `if` and `def` that hold them.
    assert source_lines(report, 1..13) == [
             "        |  defmodule Sample do",
             "        |    def classify(x) do",
             "     2..|      if x > 0 do",
             "        |        :positive",
             "        |      else",
             "     1..|        negative(x)",
             "        |      end",
             "        |    end",
             "        |  ",
             "     1..|    defp negative(0), do: :zero",
             "     0..|    defp negative(_), do: :negative",
             "        |  ",
             "     0..|    def unused do"
           ]

    # A consolidated protocol and an implementation.
    size = File.read!(Path.join(dir, "cover/Elixir.Sample.Size.txt"))

    assert source_lines(size, 18..19) == [
             "     2..|  defprotocol Sample.Size do",
             "     1..|    def size(term)"
           ]

    impl = File.read!(Path.join(dir, "cover/Elixir.Sample.Size.List.txt"))
    assert source_lines(impl, 24..24) == ["     1..|      length(list)"]

    # Code that `use GenServer` injects from GenServer's file isn't instrumented.
    server = File.read!(Path.join(dir, "cover/Elixir.Sample.Server.txt"))

    assert source_lines(server, 29..32) == [
             "        |    use GenServer",
             "        |  ",
             "        |    def init(state) do",
             "     1..|      {:ok, state}"
           ]

    # Instrumented beams live in their own build path.
    assert File.exists?(Path.join(dir, "_build/cover_test/lib/sample/ebin/Elixir.Sample.beam"))
    refute File.exists?(Path.join(dir, "_build/test/lib/sample"))
  end

  test "warns about the modules that aren't instrumented", %{dir: dir} do
    {output, status} = mix(dir, ["cover", "--exclude", "fail"])
    assert status == 0, output

    assert output =~ """
           these modules aren't instrumented and are missing from the coverage results:

             * Sample.NoDebugInfo (compiled without debug info)
             * :sample_erl (Erlang module)
           """

    refute File.exists?(Path.join(dir, "cover/Elixir.Sample.NoDebugInfo.txt"))

    export = :erlang.binary_to_term(File.read!(Path.join(dir, "cover/cover.etf")))

    assert export.not_instrumented == [
             {Sample.NoDebugInfo, :no_debug_info},
             {:sample_erl, :erlang}
           ]

    # Consolidated protocols from Elixir and deps aren't the project's.
    refute output =~ "Enumerable"
  end

  test "reports lines in other files after the module's own source", %{dir: dir} do
    {output, status} = mix(dir, ["cover", "--exclude", "fail"])
    assert status == 0, output

    # Code that `use Sample.Kept` injects with `location: :keep`.
    report = File.read!(Path.join(dir, "cover/Elixir.Sample.UsesKept.txt"))
    assert [{own, own_lines}, {kept, kept_lines}] = sections(report)
    assert own =~ ~r"^/.*/lib/uses_kept.ex$"
    assert kept =~ ~r"^/.*/lib/kept.ex$"
    assert Enum.at(own_lines, 3) == "     1..|    def own, do: kept(1)"

    assert Enum.slice(kept_lines, 1..8) == [
             "        |    defmacro __using__(_opts) do",
             "        |      quote location: :keep do",
             "        |        def kept(x) do",
             "     1..|          x + 1",
             "        |        end",
             "        |  ",
             "     0..|        def kept_unused do",
             "        |          :unused"
           ]

    # An EEx template compiled into a function. `<%= item %>` has no probe:
    # the call EEx generates for it has no line.
    report = File.read!(Path.join(dir, "cover/Elixir.Sample.Template.txt"))
    assert [{_own, _}, {template, template_lines}] = sections(report)
    assert template =~ ~r"^/.*/lib/template.eex$"

    assert template_lines == [
             "     1..|  <%= for item <- items do %>",
             "        |    <%= item %>",
             "        |  <% end %>",
             "     1..|  <%= if items == [] do %>",
             "        |    none",
             "        |  <% end %>"
           ]
  end

  test "exits with the status of mix test", %{dir: dir} do
    {output, status} = mix(dir, ["cover", "--only", "fail"])
    assert status == 2, output
    assert output =~ "Failed: 1 test"
  end

  test "doesn't count calls made while compiling" do
    dir = copy_project()
    {output, status} = mix(dir, ["cover", "--exclude", "fail"])
    assert status == 0, output

    # Sample.Constants calls Sample.Helper.double/1 only to compute a module
    # attribute, while compiling.
    report = File.read!(Path.join(dir, "cover/Elixir.Sample.Helper.txt"))
    assert source_lines(report, 3..3) == ["     0..|      x * 2"]
  end

  test "doesn't instrument the functions defstruct generates" do
    dir = copy_project()
    {output, status} = mix(dir, ["cover", "--exclude", "fail"])
    assert status == 0, output

    report = File.read!(Path.join(dir, "cover/Elixir.Sample.Point.txt"))

    assert source_lines(report, 2..5) == [
             "        |    defstruct x: 0, y: 0",
             "        |  ",
             "        |    def new(x) do",
             "     0..|      %Sample.Point{x: x}"
           ]
  end

  test "handles modules that only define macros" do
    dir = copy_project()
    {output, status} = mix(dir, ["cover", "--exclude", "fail"])
    assert status == 0, output

    # Sample.Macros has no probes and is loaded while compiling
    # Sample.UsesMacros, before the counters are reset.
    report = File.read!(Path.join(dir, "cover/Elixir.Sample.Macros.txt"))

    assert source_lines(report, 2..3) == [
             "        |    defmacro double(x) do",
             "        |      quote do: unquote(x) * 2"
           ]
  end

  defp copy_project do
    dir = Path.join(System.tmp_dir!(), "cover_project_#{System.unique_integer([:positive])}")
    File.cp_r!(Path.expand("fixtures/project", __DIR__), dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  # Lines of a text report by source line number.
  defp source_lines(report, range) do
    lines = report |> String.split("\n") |> Enum.drop(4)
    Enum.map(range, &Enum.at(lines, &1 - 1))
  end

  # The sections of a text report as {file, lines}.
  defp sections(report) do
    for section <- String.split(report, "\n\nFile generated from ") do
      [header, "", _stars, "" | lines] = String.split(section, "\n")

      [file | _] =
        header |> String.replace_prefix("File generated from ", "") |> String.split(" by COVER ")

      {file, Enum.reject(lines, &(&1 == ""))}
    end
  end

  defp mix(dir, args) do
    System.cmd("mix", args,
      cd: dir,
      stderr_to_stdout: true,
      env: [{"COVER_PATH", File.cwd!()}, {"MIX_ENV", nil}, {"MIX_BUILD_PATH", nil}]
    )
  end
end
