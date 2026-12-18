-module(sample_ms).
-export([match_spec/0]).
-include_lib("stdlib/include/ms_transform.hrl").

match_spec() ->
    ets:fun2ms(fun
        ({X, Y}) when X > Y ->
            X;
        ({X, _}) ->
            {X}
    end).
