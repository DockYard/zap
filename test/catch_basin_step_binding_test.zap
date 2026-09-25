@doc = """
  A `~>` pipeline step whose clauses can fail to match, and that binds
  a parameter by name, runs its clause when the arguments match and
  hands control to the catch basin when they do not.
  """

pub struct CatchBasinStepBindingTest {
  use Zest.Case

  describe("a catch-basin step binding a parameter by name") {
    test("returns the step's result when its clause matches") {
      assert(kept_value(:go) == 7)
    }

    test("reaches the catch basin when no clause matches") {
      assert(kept_value(:stop) == 0)
    }

    test("chooses among several clauses that each bind the parameter") {
      assert(scaled(3, :double) == 6)
      assert(scaled(3, :triple) == 9)
      assert(scaled(3, :other) == -1)
    }

    test("keeps the piped value when the basin returns it") {
      assert(basin_returns_input(:stop) == 7)
      assert(basin_returns_input(:go) == 8)
    }

    test("passes a uniquely owned extra argument to the step") {
      assert(grown_size(:go) == 3)
      assert(grown_size(:stop) == 0)
    }

    test("reaches the catch basin from a step whose clause binds a map in its body") {
      assert(bound_size(:go) == 2)
      assert(bound_size(:stop) == -1)
    }
  }

  describe("a catch-basin step binding a parameter by name -- leak freedom") {
    # `assert_no_leaks` observes the releases under `Memory.Tracking`; it is a
    # documented no-op under the refcounted `Memory.ARC` corpus manager.
    test("releases the piped map on the matching and the basin path") {
      assert_no_leaks {
        assert(basin_returns_input(:go) == 8)
        assert(basin_returns_input(:stop) == 7)
      }
    }

    test("releases a uniquely owned extra argument on the matching and the basin path") {
      assert_no_leaks {
        assert(grown_size(:go) == 3)
        assert(grown_size(:stop) == 0)
      }
    }

    test("releases a step's body bindings on the matching and the basin path") {
      assert_no_leaks {
        assert(bound_size(:go) == 2)
        assert(bound_size(:stop) == -1)
      }
    }
  }

  fn keep(receiver :: %{Atom => i64}, :go :: Atom) -> %{Atom => i64} {
    receiver
  }

  fn kept_value(mode :: Atom) -> i64 {
    basin = %{kept: 7}
    |> keep(mode)
    ~> {
      _ -> %{kept: 0}
    }

    Map.get(basin, :kept, -1)
  }

  fn scale(value :: i64, :double :: Atom) -> i64 {
    value * 2
  }

  fn scale(value :: i64, :triple :: Atom) -> i64 {
    value * 3
  }

  fn scaled(value :: i64, mode :: Atom) -> i64 {
    value
    |> scale(mode)
    ~> {
      _ -> -1
    }
  }

  fn bump(receiver :: %{Atom => i64}, :go :: Atom) -> %{Atom => i64} {
    Map.put(receiver, :kept, 8)
  }

  fn basin_returns_input(mode :: Atom) -> i64 {
    base = %{kept: 7}
    basin = base
    |> bump(mode)
    ~> {
      _ -> base
    }

    Map.get(basin, :kept, -1)
  }

  fn grow_map(:go :: Atom, extra :: unique %{Atom => i64}) -> %{Atom => i64} {
    Map.put(extra, :c, 3)
  }

  fn grown_size(mode :: Atom) -> i64 {
    result = mode
    |> grow_map(%{a: 1, b: 2})
    ~> {
      _ -> %{}
    }

    Map.size(result)
  }

  fn size_after_put(:go :: Atom, source :: %{Atom => i64}) -> i64 {
    grown = Map.put(source, :b, 2)
    Map.size(grown)
  }

  fn bound_size(mode :: Atom) -> i64 {
    mode
    |> size_after_put(%{a: 1})
    ~> {
      _ -> -1
    }
  }
}
