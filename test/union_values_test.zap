## A union keeps what it holds for as long as it has a name. A `case` gives the
## payload a name of its own, and what happens to the payload under that name
## changes nothing in the union.
##
## A list that has only one name is changed in place by `List.push`. So every
## test here takes a list out of a union, pushes to it, and looks whether the
## union still holds what it held.

@doc = """
  A union that can hold a list.
  """

pub union UnionValuesTest.Cargo {
  Nothing,
  Load :: [i64]
}

@doc = """
  A union that can hold another one, or a struct with a list.
  """

pub union UnionValuesTest.Transport {
  Plain,
  Freight :: UnionValuesTest.Cargo,
  Parcel :: UnionValuesTest.Basket
}

@doc = """
  A struct that holds a list.
  """

pub struct UnionValuesTest.Basket {
  items :: [i64]
  count :: i64
}

@doc = """
  A struct that is rebuilt with another list and keeps its union.
  """

pub struct UnionValuesTest.Pool {
  handlers :: [i64]
  transport :: UnionValuesTest.Transport
}

pub struct UnionValuesTest {
  use Zest.Case

  describe("a union is as it was after its payload has been taken out") {
    test("by the functions that it was passed to") {
      assert(taken_out_in_calls(1) == 443)
    }

    test("in patterns only") {
      assert(taken_out_in_patterns(1) == 443)
    }

    test("under a second name") {
      assert(taken_out_under_two_names(1) == 443)
    }

    test("when a function has passed it through") {
      assert(taken_out_after_pass(1) == 443)
    }

    test("when a branch has chosen it") {
      assert(taken_out_after_branch(1) == 443)
      assert(taken_out_after_branch(-1) == 0)
    }

    test("in an arm and behind the branch") {
      assert(taken_out_in_arm_and_behind(1) == 443)
      assert(taken_out_in_arm_and_behind(-1) == 143)
    }

    test("in each round of a function that calls itself") {
      assert(taken_out_in_rounds(3) == 443)
    }

    test("in a closure that is called again") {
      assert(taken_out_in_closure(1) == 443)
    }
  }

  describe("a union is as it was after its payload has been taken out when it came out of") {
    test("a list") {
      assert(taken_out_from_list(1) == 443)
    }

    test("a list that holds it twice") {
      assert(taken_out_from_list_with_both(1) == 443)
    }

    test("a map") {
      assert(taken_out_from_map(1) == 443)
    }

    test("a struct") {
      assert(taken_out_from_struct(1) == 443)
    }

    test("a tuple") {
      assert(taken_out_from_tuple(1) == 443)
    }

    test("another union") {
      assert(taken_out_from_union(1) == 443)
    }
  }

  describe("a payload keeps its list") {
    test("when it is a struct") {
      assert(struct_payload(1) == 443)
    }

    test("when the list has a name of its own") {
      assert(payload_with_a_name(1) == 4433)
    }

    test("when the union ends with the pattern") {
      assert(payload_of_a_result(1) == 4)
    }
  }

  describe("a struct that is made from another one") {
    test("keeps the union of the other, and so does the other") {
      assert(rebuilt_with_union(1) == 4343)
    }
  }

  describe("a variant without a payload") {
    test("is one of the values of a parameter that is given back") {
      assert(length(emptied(filled(1))) == 0)
      assert(length(emptied(UnionValuesTest.Cargo.Nothing)) == 0)
    }

    test("does not match a payload") {
      assert(longer(UnionValuesTest.Cargo.Nothing) == 0)
    }
  }

  describe("the unions of the standard library") {
    test("an Option of a struct") {
      assert(option_of_struct(1) == 443)
      assert(option_of_struct(-1) == 0)
    }

    test("a Result of a list") {
      assert(result_of_list(1) == 443)
      assert(result_of_list(-1) == 444)
    }
  }

  fn filled(seed :: i64) -> UnionValuesTest.Cargo {
    UnionValuesTest.Cargo.Load([seed, 2, 3])
  }

  fn longer(cargo :: UnionValuesTest.Cargo) -> i64 {
    case cargo {
      UnionValuesTest.Cargo.Load(items) -> List.length(List.push(items, 9))
      UnionValuesTest.Cargo.Nothing -> 0
    }
  }

  fn length(cargo :: UnionValuesTest.Cargo) -> i64 {
    case cargo {
      UnionValuesTest.Cargo.Load(items) -> List.length(items)
      UnionValuesTest.Cargo.Nothing -> 0
    }
  }

  fn same(cargo :: UnionValuesTest.Cargo) -> UnionValuesTest.Cargo {
    cargo
  }

  fn measured(cargo :: UnionValuesTest.Cargo) -> i64 {
    longer(cargo) * 100 + longer(cargo) * 10 + length(cargo)
  }

  fn taken_out_in_calls(seed :: i64) -> i64 {
    cargo = filled(seed)
    measured(cargo)
  }

  fn taken_out_in_patterns(seed :: i64) -> i64 {
    cargo = filled(seed)
    first = case cargo {
      UnionValuesTest.Cargo.Load(items) -> List.length(List.push(items, 9))
      UnionValuesTest.Cargo.Nothing -> 0
    }
    second = case cargo {
      UnionValuesTest.Cargo.Load(items) -> List.length(List.push(items, 8))
      UnionValuesTest.Cargo.Nothing -> 0
    }
    third = case cargo {
      UnionValuesTest.Cargo.Load(items) -> List.length(items)
      UnionValuesTest.Cargo.Nothing -> 0
    }
    first * 100 + second * 10 + third
  }

  fn taken_out_under_two_names(seed :: i64) -> i64 {
    cargo = filled(seed)
    other = cargo
    longer(cargo) * 100 + longer(other) * 10 + length(cargo)
  }

  fn taken_out_after_pass(seed :: i64) -> i64 {
    cargo = filled(seed)
    first = case same(cargo) {
      UnionValuesTest.Cargo.Load(items) -> List.length(List.push(items, 9))
      UnionValuesTest.Cargo.Nothing -> 0
    }
    second = case same(cargo) {
      UnionValuesTest.Cargo.Load(items) -> List.length(List.push(items, 8))
      UnionValuesTest.Cargo.Nothing -> 0
    }
    first * 100 + second * 10 + length(cargo)
  }

  fn taken_out_after_branch(seed :: i64) -> i64 {
    cargo = if seed > 0 { filled(seed) } else { UnionValuesTest.Cargo.Nothing }
    longer(cargo) * 100 + longer(cargo) * 10 + length(cargo)
  }

  fn taken_out_in_arm_and_behind(seed :: i64) -> i64 {
    cargo = filled(seed)
    first = if seed > 0 { longer(cargo) } else { 1 }
    first * 100 + longer(cargo) * 10 + length(cargo)
  }

  fn taken_out_in_rounds(times :: i64) -> i64 {
    cargo = filled(times)
    rounds(cargo, times, 0) * 111 - 1
  }

  fn rounds(cargo :: UnionValuesTest.Cargo, times :: i64, last :: i64) -> i64 {
    case times {
      0 -> last
      _ -> rounds(cargo, times - 1, longer(cargo))
    }
  }

  fn taken_out_in_closure(seed :: i64) -> i64 {
    cargo = filled(seed)
    grown = fn(value :: i64) -> i64 {
      case cargo {
        UnionValuesTest.Cargo.Load(items) -> List.length(List.push(items, value))
        UnionValuesTest.Cargo.Nothing -> 0
      }
    }
    grown(9) * 100 + grown(8) * 10 + length(cargo)
  }

  fn taken_out_from_list(seed :: i64) -> i64 {
    cargos = [filled(seed)]
    longer(List.get(cargos, 0)) * 100 + longer(List.get(cargos, 0)) * 10 + length(List.get(cargos, 0))
  }

  fn taken_out_from_list_with_both(seed :: i64) -> i64 {
    cargo = filled(seed)
    cargos = [cargo, cargo]
    longer(List.get(cargos, 0)) * 100 + longer(List.get(cargos, 1)) * 10 + length(cargo)
  }

  fn taken_out_from_map(seed :: i64) -> i64 {
    cargos = %{seed => filled(seed)}
    nothing = UnionValuesTest.Cargo.Nothing
    first = longer(Map.get(cargos, seed, nothing))
    second = longer(Map.get(cargos, seed, nothing))
    first * 100 + second * 10 + length(Map.get(cargos, seed, nothing))
  }

  fn cargo_of(transport :: UnionValuesTest.Transport) -> UnionValuesTest.Cargo {
    case transport {
      UnionValuesTest.Transport.Freight(cargo) -> cargo
      _ -> UnionValuesTest.Cargo.Nothing
    }
  }

  fn taken_out_from_struct(seed :: i64) -> i64 {
    pool = %UnionValuesTest.Pool{handlers: [seed], transport: UnionValuesTest.Transport.Freight(filled(seed))}
    first = longer(cargo_of(pool.transport))
    second = longer(cargo_of(pool.transport))
    first * 100 + second * 10 + length(cargo_of(pool.transport))
  }

  fn taken_out_from_tuple(seed :: i64) -> i64 {
    pair = {filled(seed), seed}
    {first, _} = pair
    {second, _} = pair
    {third, _} = pair
    longer(first) * 100 + longer(second) * 10 + length(third)
  }

  fn taken_out_from_union(seed :: i64) -> i64 {
    transport = UnionValuesTest.Transport.Freight(filled(seed))
    longer(cargo_of(transport)) * 100 + longer(cargo_of(transport)) * 10 + length(cargo_of(transport))
  }

  fn struct_payload(seed :: i64) -> i64 {
    transport = UnionValuesTest.Transport.Parcel(%UnionValuesTest.Basket{items: [seed, 2, 3], count: seed})
    grown_parcel(transport) * 100 + grown_parcel(transport) * 10 + parcel_length(transport)
  }

  fn grown_parcel(transport :: UnionValuesTest.Transport) -> i64 {
    case transport {
      UnionValuesTest.Transport.Parcel(basket) -> List.length(List.push(basket.items, 9))
      _ -> 0
    }
  }

  fn parcel_length(transport :: UnionValuesTest.Transport) -> i64 {
    case transport {
      UnionValuesTest.Transport.Parcel(basket) -> List.length(basket.items)
      _ -> 0
    }
  }

  fn payload_with_a_name(seed :: i64) -> i64 {
    items = [seed, 2, 3]
    cargo = UnionValuesTest.Cargo.Load(items)
    longer(cargo) * 1000 + List.length(List.push(items, 9)) * 100 + length(cargo) * 10 + List.length(items)
  }

  fn payload_of_a_result(seed :: i64) -> i64 {
    items = case filled(seed) {
      UnionValuesTest.Cargo.Load(found) -> List.push(found, 9)
      UnionValuesTest.Cargo.Nothing -> [0]
    }
    List.length(items)
  }

  fn with_handler(pool :: UnionValuesTest.Pool, handler :: i64) -> UnionValuesTest.Pool {
    %UnionValuesTest.Pool{handlers: List.push(pool.handlers, handler), transport: pool.transport}
  }

  fn rebuilt_with_union(seed :: i64) -> i64 {
    pool = %UnionValuesTest.Pool{handlers: [seed, 2, 3], transport: UnionValuesTest.Transport.Freight(filled(seed))}
    larger = with_handler(pool, 9)
    first = List.length(larger.handlers) * 10 + length(cargo_of(larger.transport))
    second = longer(cargo_of(pool.transport)) * 10 + List.length(pool.handlers)
    first * 100 + second
  }

  fn emptied(cargo :: UnionValuesTest.Cargo) -> UnionValuesTest.Cargo {
    case cargo {
      UnionValuesTest.Cargo.Load(_items) -> UnionValuesTest.Cargo.Nothing
      UnionValuesTest.Cargo.Nothing -> cargo
    }
  }

  fn found_basket(seed :: i64) -> Option(UnionValuesTest.Basket) {
    if seed > 0 {
      Option(UnionValuesTest.Basket).Some(%UnionValuesTest.Basket{items: [seed, 2, 3], count: seed})
    } else {
      Option(UnionValuesTest.Basket).None
    }
  }

  fn grown_option(basket :: Option(UnionValuesTest.Basket)) -> i64 {
    case basket {
      Option.Some(value) -> List.length(List.push(value.items, 9))
      Option.None -> 0
    }
  }

  fn option_length(basket :: Option(UnionValuesTest.Basket)) -> i64 {
    case basket {
      Option.Some(value) -> List.length(value.items)
      Option.None -> 0
    }
  }

  fn option_of_struct(seed :: i64) -> i64 {
    basket = found_basket(seed)
    grown_option(basket) * 100 + grown_option(basket) * 10 + option_length(basket)
  }

  fn listed(seed :: i64) -> Result([i64], String) {
    if seed > 0 { Result.Ok([seed, 2, 3]) } else { Result.Error("none") }
  }

  fn grown_result(result :: Result([i64], String)) -> i64 {
    case result {
      Result.Ok(items) -> List.length(List.push(items, 9))
      Result.Error(reason) -> String.length(reason)
    }
  }

  fn result_length(result :: Result([i64], String)) -> i64 {
    case result {
      Result.Ok(items) -> List.length(items)
      Result.Error(reason) -> String.length(reason)
    }
  }

  fn result_of_list(seed :: i64) -> i64 {
    result = listed(seed)
    grown_result(result) * 100 + grown_result(result) * 10 + result_length(result)
  }
}
