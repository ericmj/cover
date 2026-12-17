defmodule Cover.CountersTest do
  # The transform reads COVER_SAME_LINE_COUNTERS when it compiles a module,
  # so these tests don't run alongside others that compile.
  use ExUnit.Case, async: false

  import Cover.TestHelpers

  # Branch probes on a line with other probes share their counter on OTP
  # without https://github.com/erlang/otp/pull/12444, so they use counters of
  # the module's own there (design-m2.md 3.1).
  @source """
  defmodule NAME do
    def f(x), do: if(x, do: id(:yes), else: id(:no))

    def g(x) do
      case x do
        1 -> id(:one); _ -> id(:other)
      end
    end

    def h(x) do
      case x do
        1 ->
          id(:one)

        _ ->
          id(:other)
      end
    end

    defp id(x), do: x
  end
  """

  setup do
    on_exit(fn -> System.delete_env("COVER_SAME_LINE_COUNTERS") end)
  end

  test "branch probes on lines with other probes have counters of their own" do
    System.put_env("COVER_SAME_LINE_COUNTERS", "0")
    module = compile_and_run("Own")
    {_version, _files, probes, _points, own_count, _hash} = table(module)

    # The arms of h/1 are alone on their lines.
    assert own_count == 4
    assert Enum.count(Tuple.to_list(probes), &(&1 == {:branch, :native})) == 2
    assert_counts(module)
  end

  test "with OTP counting probes on one line separately, every branch probe is native" do
    if Mix.Tasks.Cover.same_line_counters?() do
      System.put_env("COVER_SAME_LINE_COUNTERS", "1")
      module = compile_and_run("Native")
      assert {_version, _files, _probes, _points, 0, _hash} = table(module)
      assert_counts(module)
    end

    # The check restores the coverage mode and removes its module.
    assert :code.get_coverage_mode() == :line_counters
    refute :code.is_loaded(:cover_same_line_counters)
  end

  defp compile_and_run(suffix) do
    module = Module.concat(__MODULE__, "#{suffix}#{System.unique_integer([:positive])}")
    source = String.replace(@source, "NAME", inspect(module))
    [^module] = compile_string_instrumented(source, "#{inspect(module)}.ex")
    on_exit(fn -> purge([module]) end)

    for x <- [true, true, false], do: module.f(x)
    for x <- [1, 1, 1, 2], do: module.g(x)
    for x <- [1, 2, 2], do: module.h(x)
    module
  end

  defp table(module) do
    [table] = module.module_info(:attributes)[Cover.Transform.attribute()]
    table
  end

  defp assert_counts(module) do
    %{source: source, files: files, branches: branches} = Cover.Collect.module(module)

    assert files[source] == %{2 => 3, 5 => 4, 6 => 4, 11 => 3, 13 => 1, 16 => 2, 20 => 10}

    arms =
      for %{line: line, construct: construct, arms: arms} <- branches[source],
          do: {line, construct, Enum.map(arms, &{&1.label, &1.count})}

    assert arms == [
             {2, :if, [{"truthy", 2}, {"falsy", 1}]},
             {5, :case, [{"1", 3}, {"_", 1}]},
             {11, :case, [{"1", 1}, {"_", 2}]}
           ]
  end
end
