defmodule CoverTest do
  use ExUnit.Case, async: true

  test "dependency_dirs/2 leaves out a path dependency that holds the project" do
    deps = %{
      parent: "/work/lib_a",
      inside: "/work/lib_a/test/vendor/b",
      deps: "/work/lib_a/test/deps/c",
      sibling: "/work/lib_ab",
      self: "/work/lib_a/test"
    }

    assert Enum.sort(Cover.dependency_dirs(deps, "/work/lib_a/test")) ==
             ["/work/lib_a/test/deps/c", "/work/lib_a/test/vendor/b", "/work/lib_ab"]
  end
end
