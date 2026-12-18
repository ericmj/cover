%% Parse transform loaded through ERL_COMPILER_OPTIONS by `mix cover`.
%%
%% `mix cover` compiles this file into the child VM's ERL_LIBS. It isn't in
%% src/ because Mix purges a module before compiling a source file of the same
%% name, which would unload the transform while the child compiles Cover.
%%
%% Elixir passes every module it compiles through the parse transforms in
%% ERL_COMPILER_OPTIONS, with the expanded Elixir definitions in the
%% `debug_info` option, and so does compile:file/2 for the Erlang modules Mix
%% compiles. This module decides whether an Elixir module is instrumented and
%% hands the work to 'Elixir.Cover.Transform', which also decides it for
%% Erlang modules. It is written in Erlang and
%% has no Elixir dependency so it can be loaded by every VM that inherits
%% ERL_COMPILER_OPTIONS, including rebar3 processes that compile Erlang deps.
%%
%% TODO: remove once Elixir has a supported instrumentation hook (design.md 7.1)
-module(cover_transform).
-export([parse_transform/2, included/1, config/0, compile_time/0]).

-define(ATTRIBUTE, cover_probes).

parse_transform(Forms, Opts) ->
    case lists:keyfind(debug_info, 1, Opts) of
        {debug_info, {elixir_erl, {elixir_v1, #{file := File} = Map, Specs}}} ->
            %% Elixir runs the transform twice per module, the second time on
            %% the output of the first. The side table attribute marks forms
            %% that were already instrumented.
            %% TODO: remove once Elixir has a supported instrumentation hook (design.md 7.1)
            case instrumented(Forms) orelse not included(File) of
                true -> Forms;
                false -> 'Elixir.Cover.Transform':transform(Forms, Map, Specs)
            end;
        _ ->
            %% Erlang modules are handed over only in a VM that runs Elixir
            %% and has Cover. rebar3 compiling an Erlang dependency runs
            %% without Elixir, also when Mix puts Cover's beams on its path.
            case erlang:module_loaded(elixir) andalso
                     code:ensure_loaded('Elixir.Cover.Transform') of
                {module, _} -> 'Elixir.Cover.Transform':erlang(Forms);
                _ -> Forms
            end
    end.

instrumented(Forms) ->
    lists:any(fun({attribute, _, ?ATTRIBUTE, _}) -> true; (_) -> false end, Forms).

%% A file is instrumented when it is under the project root, outside every
%% excluded directory (the build path and the directories of dependencies),
%% and isn't an .exs script.
included(File) when is_binary(File) ->
    case config() of
        {Root, Excludes} ->
            under(File, Root) andalso
                not lists:any(fun(Exclude) -> under(File, Exclude) end, Excludes) andalso
                filename:extension(File) =/= <<".exs">>;
        none ->
            false
    end.

under(File, Dir) ->
    Size = byte_size(Dir),
    case File of
        <<Dir:Size/binary, $/, _/binary>> -> true;
        _ -> false
    end.

%% COVER_ROOT and COVER_EXCLUDE are set by `mix cover` for the child VM.
config() ->
    case persistent_term:get(?MODULE, undefined) of
        undefined ->
            Config =
                case os:getenv("COVER_ROOT") of
                    false ->
                        none;
                    Root ->
                        Excludes = string:lexemes(os:getenv("COVER_EXCLUDE", ""), separator()),
                        {path(Root), [path(E) || E <- Excludes]}
                end,
            persistent_term:put(?MODULE, Config),
            Config;
        Config ->
            Config
    end.

%% COVER_COMPILE_TIME is set by `mix cover --compile-time`, which gives
%% macros probes.
compile_time() ->
    os:getenv("COVER_COMPILE_TIME") =:= "true".

%% The separator of ERL_LIBS, which `mix cover` joins COVER_EXCLUDE with.
separator() ->
    case os:type() of
        {win32, _} -> ";";
        _ -> ":"
    end.

path(Path) ->
    unicode:characters_to_binary(string:trim(filename:absname(Path), trailing, "/")).
