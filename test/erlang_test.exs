defmodule Cover.ErlangTest do
  use ExUnit.Case, async: true

  import Cover.TestHelpers

  @compile {:no_warn_undefined, [:leex, :yecc]}

  # Erlang modules are compiled in the test VM from files under
  # instrumented_root/0 and instrumented from their beams.

  describe "line probes" do
    test "count the lines OTP's line_coverage counts" do
      source = ~S"""
      -module(?MODULE_NAME).
      -export([run/0]).
      -compile(nowarn_deprecated_catch).
      -record(r, {a, b = 0}).

      run() ->
          [sequence(X) || X <- [1, 2]],
          [one_line_case(X) || X <- [a, b, c]],
          [case_then_call(X) || X <- [1, 2, 3]],
          [nested(X, Y) || X <- [1, 2], Y <- [a, b]],
          [if_expr(X) || X <- [-1, 0, 1]],
          self() ! hello,
          received(),
          received(),
          [tried(F) || F <- [ok, other, throw, error, exit]],
          [funs(X) || X <- [1, 2]],
          [comprehensions(L) || L <- [[], [1, 2, 3]]],
          [bools(X, Y) || X <- [true, false], Y <- [true, false]],
          [bool_lines(X, Y) || X <- [true, false], Y <- [true, false]],
          [maybes(X) || X <- [{ok, 1}, {ok, a}, error]],
          [data(X) || X <- [1, 2]],
          caught(),
          ok.

      sequence(X) -> Y = X + 1, Z = Y * 2,
          W = Z - 1,
          {X, Y,
           Z, W}.

      one_line_case(X) -> case X of a -> 1; b -> 2; _ -> 3 end.

      case_then_call(X) ->
          case X of
              1 -> one;
              2 -> two; 3 -> three end, sequence(X).

      nested(X, Y) ->
          case X of
              1 ->
                  case Y of
                      a -> {1, a};
                      _ -> {1, other}
                  end;
              _ ->
                  {X, Y}
          end.

      if_expr(X) ->
          if
              X < 0 -> negative;
              X =:= 0 ->
                  zero;
              true -> positive
          end.

      received() ->
          receive
              hello ->
                  got
          after 0 ->
              timeout
          end.

      tried(F) ->
          try act(F) of
              ok -> fine;
              Other ->
                  Other
          catch
              throw:T ->
                  {thrown, T};
              error:E -> {error, E};
              Class:Reason:_ ->
                  {Class, Reason}
          after
              done
          end.

      act(ok) -> ok;
      act(throw) -> throw(t);
      act(error) -> error(e);
      act(exit) -> exit(x);
      act(other) -> other.

      funs(X) ->
          F = fun(1) -> one; (_) -> other end,
          G = fun
              (1) ->
                  one;
              (_) ->
                  other
          end,
          H = fun Loop(0) -> done; Loop(N) ->
              Loop(N - 1)
          end,
          {F(X), G(X), H(X)}.

      comprehensions(L) ->
          A = [X * 2 || X <- L, X > 1],
          B = [X ||
              X <- L,
              X =/= 2],
          C = << <<X>> || X <- L >>,
          D = #{X => X || X <- L},
          E = [Y || {Y, _} <- [{X, X} || X <- L],
              Y > 0 andalso Y < 3],
          {A, B, C, D, E}.

      bools(X, Y) ->
          A = X andalso Y,
          B = X orelse
              Y,
          C = X andalso
              Y andalso
              not X,
          D = (X orelse Y) andalso true,
          {A, B, C, D}.

      bool_lines(X, Y) ->
          A = [Z || Z <- [X, Y], lists:member(Z, [true])
              andalso Y],
          (case X of
               true -> Y;
               false -> false
           end) orelse
              {A, Y}.

      maybes(X) ->
          maybe
              {ok, Y} ?= X,
              true ?= is_integer(Y),
              Y
          else
              error -> error;
              false ->
                  not_integer
          end.

      data(X) ->
          R = #r{a = X},
          R2 = R#r{b =
              X + 1},
          M = #{a => X},
          M2 = M#{a :=
              X + 2},
          Bin = <<X:8,
              (X + 1):8>>,
          {R2#r.b, maps:get(a, M2), Bin, [X |
              [X]]}.

      caught() ->
          A = (catch throw(x)),
          B = begin
              C = 1,
              C + 1
          end,
          {A, B}.
      """

      {ours, otp} = compile_both("lines", source)
      ours.run()
      otp.run()

      assert line_counts([ours]) == otp_line_counts(otp)
      assert map_size(line_counts([ours])) > 50
    end

    test "count an expression after a branch once on every path (OTP-8188)" do
      source = ~S"""
      -module(?MODULE_NAME).
      -export([run/1]).

      run(X) ->
          case X of
              1 -> a;
              2 -> b; 3 -> c end, X.
      """

      {ours, otp} = compile_both("fix", source)
      for x <- 1..3, do: ours.run(x)
      for x <- 1..3, do: otp.run(x)

      assert line_counts([ours]) == otp_line_counts(otp)
      # Line 7 ran three times: in clause 2, in clause 3 and after clause 1.
      assert line_counts([ours])[7] == 3
    end
  end

  describe "parse transforms" do
    test "run before the probes are placed, and the lines match line_coverage" do
      source = ~S"""
      -module(?MODULE_NAME).
      -export([run/0]).
      -include_lib("stdlib/include/ms_transform.hrl").

      run() ->
          ets:fun2ms(fun
              ({X, Y}) when X > Y ->
                  X;
              ({X, _}) ->
                  {X}
          end).
      """

      {ours, otp} = compile_both("ms", source)
      spec = [{{:"$1", :"$2"}, [{:>, :"$1", :"$2"}], [:"$1"]}, {{:"$1", :_}, [], [{{:"$1"}}]}]
      assert ours.run() == spec
      assert otp.run() == spec

      assert line_counts([ours]) == otp_line_counts(otp)
      assert line_counts([ours]) == %{6 => 1}
    end
  end

  describe "branch points" do
    test "each construct and its arms" do
      source = ~S"""
      -module(?MODULE_NAME).
      -export([run/0, last_step/1, tried/1]).

      run() ->
          [clauses(X) || X <- [1, 2, 2]],
          [cased(X) || X <- [{ok, 1}, error]],
          [iffed(X) || X <- [1, 2]],
          [all(X) || X <- [1, 2]],
          self() ! {msg, 1},
          received(),
          received(),
          [tried(X) || X <- [ok, raise]],
          [ofs(X) || X <- [1, 2]],
          F = fun(1) -> one; (_) -> other end,
          F(1),
          [steps(X) || X <- [{ok, 1}, {ok, a}, error]],
          [last_step(X) || X <- [{ok, 1}, error]],
          [bools(X) || X <- [1, -1, 200]],
          ok.

      clauses(1) -> one;
      clauses(X) when is_integer(X), X > 1 -> many.

      cased(X) ->
          case X of
              {ok, V} when V > 0 -> V;
              error -> 0
          end.

      iffed(X) ->
          if
              X =:= 1 -> one;
              X > 1, X < 10; X > 20 -> some
          end.

      all(X) ->
          if
              X =:= 1 -> one;
              true -> other
          end.

      received() ->
          receive
              {msg, N} -> N
          after 0 ->
              none
          end.

      tried(X) ->
          try ok = X
          catch
              error:{badmatch, _} -> raised;
              throw:Thrown:Stack -> {Thrown, Stack}
          end.

      ofs(X) ->
          try X of
              1 -> one;
              _ -> other
          after
              ok
          end.

      steps(X) ->
          maybe
              {ok, V} ?= X,
              Plain ?= V,
              true ?= is_integer(Plain),
              Plain
          else
              error -> error;
              false -> not_integer
          end.

      last_step(X) ->
          maybe
              {ok, _} ?= X
          end.

      bools(X) ->
          {X > 0 andalso X < 100,
           X < 0 orelse X > 100}.
      """

      {module, file} = compile_erl("points", source)
      module.run()

      assert points(module, file) == [
               {14, 9, :fun, [{"(1)", 1}, {"(_)", 0}]},
               {21, 1, :function, [{"(1)", 1}, {"(X) when is_integer(X), X > 1", 2}]},
               {25, 5, :case, [{"{ok, V} when V > 0", 1}, {"error", 1}]},
               {31, 5, :if,
                [{"X =:= 1", 1}, {"X > 1, X < 10; X > 20", 1}, {"no clause matched", 0}]},
               {37, 5, :if, [{"X =:= 1", 1}, {"true", 1}]},
               {43, 5, :receive, [{"{msg, N}", 1}, {"after", 1}]},
               {50, 5, :try,
                [{"completed", 1}, {"error:{badmatch, _}", 1}, {"throw:Thrown:Stack", 0}]},
               {58, 9, :of, [{"1", 1}, {"_", 1}]},
               {65, 5, :maybe, [{"error", 1}, {"false", 1}]},
               {66, 17, :"?=", [{"matched", 2}, {"not matched", 1}]},
               # Line 67's step, `Plain ?= V`, can't fail.
               {68, 14, :"?=", [{"matched", 1}, {"not matched", 1}]},
               {77, 17, :"?=", [{"matched", 1}, {"not matched", 1}]},
               {81, 12, :andalso, [{"right operand", 2}, {"short-circuit", 1}]},
               {82, 12, :orelse, [{"right operand", 2}, {"short-circuit", 1}]}
             ]

      # The probes don't change what the code returns, also for a maybe
      # whose last step is a point.
      assert module.last_step({:ok, 1}) == {:ok, 1}
      assert module.last_step(:error) == :error
      assert module.tried(:ok) == :ok
    end
  end

  describe "files" do
    test "code from an included file is reported under it" do
      # Expanded, so the path in the -include string has forward slashes on
      # Windows too.
      outside =
        Path.expand(
          "cover_erlang_outside_#{System.unique_integer([:positive])}",
          System.tmp_dir!()
        )

      File.mkdir_p!(outside)
      on_exit(fn -> File.rm_rf!(outside) end)

      File.write!(Path.join(outside, "outside.hrl"), """
      outside(X) ->
          {outside, X}.
      """)

      source = """
      -module(?MODULE_NAME).
      -export([run/1]).
      -include("own.hrl").
      -include("#{Path.join(outside, "outside.hrl")}").

      run(X) ->
          {own(X), outside(X)}.
      """

      own_hrl = ~S"""
      own(1) ->
          one;
      own(_) ->
          other.
      """

      {module, file} = compile_erl("files", source, %{"own.hrl" => own_hrl})
      module.run(1)
      hrl = Path.join(Path.dirname(file), "own.hrl")

      assert %{source: ^file, files: files, branches: branches} = Cover.Collect.module(module)
      assert files == %{file => %{7 => 1}, hrl => %{2 => 1, 4 => 0}}
      assert [%{line: 1, construct: :function}] = branches[hrl]
    end

    test "leex output is reported under the .xrl file" do
      {module, otp, xrl, erl} =
        compile_grammar("leex", ".xrl", ~S"""
        Definitions.
        D = [0-9]
        Rules.
        {D}+ : {token, {int, TokenLine, list_to_integer(TokenChars)}}.
        [\s]+ : skip_token.
        Erlang code.
        """)

      assert {:ok, [{:int, 1, 12}], _} = module.string(~c"12 ")
      assert {:ok, [{:int, 1, 12}], _} = otp.string(~c"12 ")

      %{files: files, branches: branches} = Cover.Collect.module(module)
      # The actions, on the lines of their rules.
      assert files[xrl] == %{4 => 1, 5 => 1}
      # The scanner leex generates, with the lines line_coverage counts and
      # no points.
      assert files[erl] == otp_line_counts(otp)
      assert map_size(files[erl]) > 0
      assert Map.get(branches, erl, []) == []
      # leexinc.hrl, from OTP, isn't instrumented.
      assert Map.keys(files) |> Enum.sort() == Enum.sort([erl, xrl])
    end

    test "yecc output is reported under the .yrl file" do
      {module, otp, yrl, erl} =
        compile_grammar("yecc", ".yrl", ~S"""
        Nonterminals list elems elem.
        Terminals '[' ']' ',' int atom.
        Rootsymbol list.
        list -> '[' ']' : [].
        list -> '[' elems ']' : '$2'.
        elems -> elem : ['$1'].
        elems -> elem ',' elems : ['$1' | '$3'].
        elem -> int : case '$1' of {int, _, N} when N > 0 -> N; {int, _, _} -> 0 end.
        elem -> atom : element(3, '$1').
        Erlang code.
        """)

      tokens = [{:"[", 1}, {:int, 1, 5}, {:",", 1}, {:int, 1, -1}, {:"]", 1}]
      assert module.parse(tokens) == {:ok, [5, 0]}
      assert otp.parse(tokens) == {:ok, [5, 0]}

      %{files: files, branches: branches} = Cover.Collect.module(module)
      # The parser yecc generates, with the lines line_coverage counts and
      # no points.
      assert files[erl] == otp_line_counts(otp)
      assert map_size(files[erl]) > 0
      assert Map.get(branches, erl, []) == []
      # The case an action wrote, under the .yrl.
      assert [{8, 15, :case, [{"{int, _, N} when N > 0", 1}, {"{int, _, _}", 1}]}] =
               points(module, yrl)
    end
  end

  describe "only code the user wrote" do
    test "a macro's control flow is no point" do
      source = ~S"""
      -module(?MODULE_NAME).
      -export([run/1]).
      -include_lib("kernel/include/logger.hrl").
      -define(PICK(X), case X of a -> 1; _ -> 2 end).
      -define(BOTH(X, Y), (X andalso Y)).

      run(X) ->
          ?LOG_DEBUG("~p", [X]),
          Y = ?PICK(X),
          Z = ?BOTH(X =:= a, Y =:= 1),
          case Z of
              true -> {Y, Z};
              false -> Y
          end.
      """

      {module, file} = compile_erl("macros", source)
      module.run(:a)
      assert [{11, 5, :case, [{"true", 1}, {"false", 0}]}] = points(module, file)
    end

    test "code parsed without columns has no points" do
      source = ~S"""
      -module(?MODULE_NAME).
      -export([run/1]).

      run(X) ->
          case X of
              a -> 1;
              _ -> 2
          end.
      """

      {module, file} = compile_erl("lines", source, %{}, [{:error_location, :line}])
      assert module.run(:a) == 1
      assert points(module, file) == []
      assert line_counts([module]) == %{5 => 1, 6 => 1, 7 => 0}
    end

    test "modules from files outside the root or not .erl aren't instrumented" do
      dir =
        Path.expand(
          "cover_erlang_outside_#{System.unique_integer([:positive])}",
          System.tmp_dir!()
        )

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      module = :"cover_erlang_outside_#{System.unique_integer([:positive])}"
      file = Path.join(dir, "#{module}.erl")
      File.write!(file, "-module(#{module}).\n-export([run/0]).\nrun() -> ok.\n")
      options = [:debug_info, outdir: String.to_charlist(dir)]
      {:ok, ^module} = :compile.noenv_file(String.to_charlist(file), options)
      assert unchanged?(dir, module)

      # Forms whose first file is an Elixir file under the root.
      {:ok, forms} = :epp.parse_file(String.to_charlist(file), [])

      forms =
        Enum.map(forms, fn
          {:attribute, anno, :file, {_, line}} ->
            {:attribute, anno, :file, {String.to_charlist(instrumented_path("elixir.ex")), line}}

          form ->
            form
        end)

      dir = instrumented_path("cover_erlang_elixir_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, ^module, binary} = :compile.noenv_forms(forms, [:binary, :debug_info])
      File.write!(Path.join(dir, "#{module}.beam"), binary)
      assert unchanged?(dir, module)
    end
  end

  describe "beams" do
    test "a beam without debug info or with a probe table is left as it is" do
      source = ~S"""
      -module(?MODULE_NAME).
      -export([run/0]).

      run() ->
          ok.
      """

      {module, file} = compile_erl("instrumented", source)
      assert unchanged?(Path.dirname(file), module)

      module = :"cover_erlang_no_debug_info_#{System.unique_integer([:positive])}"
      dir = instrumented_path(Atom.to_string(module))
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      file = Path.join(dir, "#{module}.erl")
      File.write!(file, String.replace(source, "?MODULE_NAME", Atom.to_string(module)))
      {:ok, ^module} = :compile.noenv_file(String.to_charlist(file), outdir: ~c"#{dir}")
      assert unchanged?(dir, module)
      refute has_table?(String.to_charlist(Path.join(dir, "#{module}.beam")))
    end

    test "keeps the beam's modification time, source and debug info" do
      source = ~S"""
      -module(?MODULE_NAME).
      -export([run/0]).

      run() ->
          ok.
      """

      module = :"cover_erlang_beam_#{System.unique_integer([:positive])}"
      dir = instrumented_path(Atom.to_string(module))
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      file = Path.join(dir, "#{module}.erl")
      beam = Path.join(dir, "#{module}.beam")
      File.write!(file, String.replace(source, "?MODULE_NAME", Atom.to_string(module)))

      {:ok, ^module} =
        :compile.noenv_file(String.to_charlist(file), [:debug_info, outdir: ~c"#{dir}"])

      File.touch!(beam, 1_000_000_000)
      {:ok, {^module, [debug_info: debug_info]}} = :beam_lib.chunks(~c"#{beam}", [:debug_info])

      # A loaded module is loaded again from the new beam.
      {:module, ^module} = :code.load_abs(String.to_charlist(Path.rootname(beam)))
      refute Keyword.has_key?(module.module_info(:attributes), Cover.Transform.attribute())
      :ok = Cover.Transform.erlang_beams(dir)
      assert Keyword.has_key?(module.module_info(:attributes), Cover.Transform.attribute())

      assert has_table?(String.to_charlist(beam))
      assert File.stat!(beam, time: :posix).mtime == 1_000_000_000

      assert {:ok, {^module, [debug_info: ^debug_info]}} =
               :beam_lib.chunks(~c"#{beam}", [:debug_info])

      assert {:ok, {^module, [compile_info: info]}} =
               :beam_lib.chunks(~c"#{beam}", [:compile_info])

      assert Path.expand(List.to_string(info[:source])) == file
    end
  end

  defp compile_both(prefix, source) do
    {ours, file} = compile_erl(prefix, source)
    otp = :"#{ours}_otp"

    {:ok, forms} = :epp.parse_file(String.to_charlist(file), location: {1, 1})

    forms =
      Enum.map(forms, fn
        {:attribute, anno, :module, _} -> {:attribute, anno, :module, otp}
        form -> form
      end)

    {:ok, ^otp, binary} = :compile.noenv_forms(forms, [:binary, :line_coverage])
    {:module, ^otp} = :code.load_binary(otp, ~c"#{otp}.erl", binary)
    {ours, otp}
  end

  # The points of `module` in `file` as `{line, column, construct, arms}`,
  # with each arm as `{label, count}`.
  defp points(module, file) do
    for point <- Cover.Collect.module(module).branches[file] do
      arms = for arm <- point.arms, do: {arm.label, arm.count}
      {point.line, point.column, point.construct, arms}
    end
  end

  defp has_table?(beam) do
    {:ok, {_, [attributes: attributes]}} = :beam_lib.chunks(beam, [:attributes])
    Keyword.has_key?(attributes, Cover.Transform.attribute())
  end

  # Whether erlang_beams/1 leaves the beam of `module` in `dir` as it is.
  defp unchanged?(dir, module) do
    beam = Path.join(dir, "#{module}.beam")
    before = File.read!(beam)
    :ok = Cover.Transform.erlang_beams(dir)
    File.read!(beam) == before
  end

  # Per-line counts of a module compiled with line_coverage.
  defp otp_line_counts(module) do
    :code.get_coverage(:line, module)
    |> Enum.reduce(%{}, fn {line, count}, acc -> Map.update(acc, line, count, &(&1 + count)) end)
  end

  # Writes `source` with ?MODULE_NAME replaced by a unique module name under
  # instrumented_root/0, compiles it, instruments its beam and loads it.
  defp compile_erl(prefix, source, files \\ %{}, options \\ []) do
    module = :"cover_erlang_#{prefix}_#{System.unique_integer([:positive])}"
    dir = instrumented_path(Atom.to_string(module))
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    for {name, content} <- files do
      File.write!(Path.join(dir, name), content)
    end

    file = Path.join(dir, "#{module}.erl")
    File.write!(file, String.replace(source, "?MODULE_NAME", Atom.to_string(module)))

    options = [:return_errors, :debug_info, {:outdir, String.to_charlist(dir)} | options]
    {:ok, ^module} = :compile.noenv_file(String.to_charlist(file), options)
    :ok = Cover.Transform.erlang_beams(dir)
    {:module, ^module} = :code.load_abs(String.to_charlist(Path.join(dir, "#{module}")))
    Cover.Collect.reset_own(module)
    {module, file}
  end

  # Writes `source` to a leex (`.xrl`) or yecc (`.yrl`) file under
  # instrumented_root/0, generates its `.erl`, compiles it, instruments its
  # beam and loads it. The `.erl` is also compiled with line_coverage under
  # another module name. Returns both modules, the grammar file and the
  # `.erl`.
  defp compile_grammar(prefix, ext, source) do
    dir = instrumented_path("cover_erlang_#{prefix}_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    module = :"cover_erlang_#{prefix}_#{System.unique_integer([:positive])}"
    grammar = Path.join(dir, "#{module}#{ext}")
    erl = Path.join(dir, "#{module}.erl")
    File.write!(grammar, source)

    Mix.ensure_application!(:parsetools)

    {:ok, _} =
      case ext do
        ".xrl" -> :leex.file(String.to_charlist(grammar), scannerfile: String.to_charlist(erl))
        ".yrl" -> :yecc.file(String.to_charlist(grammar), parserfile: String.to_charlist(erl))
      end

    options = [:return_errors, :debug_info, outdir: String.to_charlist(dir)]
    {:ok, ^module} = :compile.noenv_file(String.to_charlist(erl), options)
    :ok = Cover.Transform.erlang_beams(dir)
    {:module, ^module} = :code.load_abs(String.to_charlist(Path.join(dir, "#{module}")))
    Cover.Collect.reset_own(module)

    otp = :"#{module}_otp"
    {:ok, forms} = :epp.parse_file(String.to_charlist(erl), location: {1, 1})

    forms =
      Enum.map(forms, fn
        {:attribute, anno, :module, _} -> {:attribute, anno, :module, otp}
        form -> form
      end)

    {:ok, ^otp, binary} = :compile.noenv_forms(forms, [:binary, :line_coverage])
    {:module, ^otp} = :code.load_binary(otp, ~c"#{otp}.erl", binary)
    {module, otp, grammar, erl}
  end
end
