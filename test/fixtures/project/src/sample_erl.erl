-module(sample_erl).
-export([one/0, sign/1]).
-include("sample_erl.hrl").

one() -> 1.

sign(X) ->
    case X > 0 of
        true -> positive;
        false -> not_positive(X)
    end.
