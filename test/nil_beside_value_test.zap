## Where a value may be nil, nil stays nil and a value stays a value: behind a
## branch that gives a list on one way and nil on another, and in a function that
## gets one of them as its argument.
##
## Nil and an empty list look alike to the backend, which has a list as a pointer
## that is null for an empty one. `size` tells them apart: it returns -1 for nil
## and 0 for an empty list.

@doc = """
  A struct with a list that may be missing.
  """

pub struct NilBesideValueTest.Shelf {
  items :: [i64] | nil
}

@doc = """
  A struct that holds a list.
  """

pub struct NilBesideValueTest.Basket {
  items :: [i64]
}

@doc = """
  A struct with a list that may be missing and a number.
  """

pub struct NilBesideValueTest.Crate {
  got :: [i64] | nil
  count :: i64
}

@doc = """
  A struct with a function that may be missing and a number.
  """

pub struct NilBesideValueTest.Job {
  work :: (fn(i64) -> i64) | nil
  count :: i64
}

@doc = """
  A struct with a function.
  """

pub struct NilBesideValueTest.Work {
  change :: fn(i64) -> i64
}

@doc = """
  A struct with another one in it.
  """

pub struct NilBesideValueTest.Outer {
  inside :: NilBesideValueTest.Crate
}

pub struct NilBesideValueTest {
  use Zest.Case

  describe("nil beside a list stays nil") {
    test("in an if") {
      assert(size(from_if(0)) == -1)
      assert(size(from_if(2)) == 3)
    }

    test("in an if without else") {
      assert(size(without_else(0)) == -1)
      assert(size(without_else(2)) == 1)
    }

    test("in the first arm of a case") {
      assert(size(from_first_arm(0)) == -1)
      assert(size(from_first_arm(2)) == 3)
    }

    test("behind a guard") {
      assert(size(behind_guard(0)) == -1)
      assert(size(behind_guard(2)) == 1)
    }

    test("in a cond") {
      assert(size(from_cond(0)) == -1)
      assert(size(from_cond(2)) == 1)
    }

    test("in a rescue") {
      assert(size(rescued(0)) == -1)
      assert(size(rescued(2)) == 2)
    }

    test("in a branch in a branch") {
      assert(size(from_inner_branch(0)) == -1)
      assert(size(from_inner_branch(1)) == 2)
      assert(size(from_inner_branch(2)) == -1)
      assert(size(from_inner_branch(3)) == 1)
    }

    test("under a name of its own") {
      assert(size(named_nothing(0)) == -1)
      assert(size(named_nothing(2)) == 1)
    }

    test("in an argument") {
      seed = List.length([1])
      assert(size(if seed > 1 { [seed] } else { nil }) == -1)
      assert(size(if seed > 0 { [seed] } else { nil }) == 1)
    }

    test("in a field") {
      assert(size(shelf(0).items) == -1)
      assert(size(shelf(2).items) == 1)
    }

    test("in a closure") {
      numbers = fn(seed :: i64) -> [i64] | nil {
        if seed > 1 { [seed] } else { nil }
      }
      assert(size(numbers(0)) == -1)
      assert(size(numbers(2)) == 1)
    }
  }

  # What the call gives has a type only once the function has been made for its
  # arguments. The place where the value goes says what fits there, and not the
  # value around it.
  describe("nil beside the call of a generic function stays nil") {
    test("in a field") {
      assert(size(crate_by_if(0).got) == -1)
      assert(size(crate_by_if(2).got) == 4)
      assert(size(crate_by_case(0).got) == -1)
      assert(size(crate_by_case(2).got) == 3)
      assert(size(crate_by_my_own(0).got) == -1)
      assert(size(crate_by_my_own(2).got) == 2)
    }

    test("in a tuple") {
      assert(size(tuple_with_a_call(0).0) == -1)
      assert(size(tuple_with_a_call(2).0) == 4)
    }

    test("in a struct in a struct") {
      assert(size(boxed_crate(0).inside.got) == -1)
      assert(size(boxed_crate(2).inside.got) == 4)
    }

    test("in a result, under a name and in an argument") {
      assert(size(call_or_nil(0)) == -1)
      assert(size(call_or_nil(2)) == 4)
      assert(size(named_call_or_nil(0)) == -1)
      assert(size(named_call_or_nil(2)) == 4)
      items = [1, 2]
      assert(size(if List.length(items) > 2 { List.append(items, items) } else { nil }) == -1)
      assert(size(if List.length(items) > 1 { List.append(items, items) } else { nil }) == 4)
    }

    test("under a name in an arm") {
      assert(named_in_an_arm(0) == -1)
      assert(named_in_an_arm(2) == 4)
      assert(named_in_an_arm(5) == 0)
    }
  }

  describe("nil in one arm stays nil beside") {
    test("a map") {
      assert(map_size(scores(0)) == -1)
      assert(map_size(scores(2)) == 1)
    }

    test("a list of lists") {
      assert(row_count(rows(0)) == -1)
      assert(row_count(rows(2)) == 2)
    }

    test("a struct with a list") {
      assert(basket_size(basket(0)) == -1)
      assert(basket_size(basket(2)) == 1)
    }

    test("a tuple with a list") {
      assert(pair_size(pair(0)) == -1)
      assert(pair_size(pair(2)) == 3)
    }

    test("a string") {
      assert(text_or(text(0), "none") == "none")
      assert(text_or(text(2), "none") == "many")
    }

    test("a number") {
      assert(number_or(number(0), 7) == 7)
      assert(number_or(number(2), 7) == 2)
    }
  }

  # What a closure captured makes it a type of its own. Where it may be missing it
  # is boxed, as in a list or a field.
  describe("a function that may be missing") {
    test("is told from nil") {
      assert(function_is_missing(0))
      reject(function_is_missing(1))
      assert(unused_argument(0) == 0)
      assert(unused_argument(1) == 2)
    }

    test("is called behind the check for nil") {
      assert(called_behind_a_check(0) == 0)
      assert(called_behind_a_check(2) == 8)
      assert(one_of_two(0) == 0)
      assert(one_of_two(1) == 4)
      assert(one_of_two(2) == 7)
    }

    test("goes to a function") {
      assert(applied(nil) == 0)
      assert(applied(fn(number :: i64) -> i64 { number + 1 }) == 6)
      assert(applied(&twice/1) == 10)
      extra = 4
      assert(applied(fn(number :: i64) -> i64 { number + extra }) == 9)
      assert(applied(if extra > 5 { fn(number :: i64) -> i64 { number * extra } } else { nil }) == 0)
      assert(applied(if extra > 3 { fn(number :: i64) -> i64 { number * extra } } else { nil }) == 20)
    }

    test("comes from a function") {
      assert(applied(adder_or_nil(0)) == 0)
      assert(applied(adder_or_nil(2)) == 7)
      assert(adder_or_nil(0) == nil)
      assert(applied(adder_by_name(0)) == 0)
      assert(applied(adder_by_name(3)) == 8)
      assert(applied(always_adder(3)) == 8)
    }

    test("has a name first") {
      assert(named_before_the_branch(0) == 6)
      assert(named_before_the_branch(3) == 20)
    }

    test("has two names first") {
      assert(second_name_before_the_branch(0) == 1)
      assert(second_name_before_the_branch(3) == 84)
      assert(second_name_in_the_branch(0) == 1)
      assert(second_name_in_the_branch(3) == 84)
    }

    # A parameter is a function in no box.
    test("is a parameter") {
      assert(parameter_is_missing(0))
      reject(parameter_is_missing(3))
      assert(missing_unless_positive(0, fn(number :: i64) -> i64 { number + 1 }))
      reject(missing_unless_positive(3, fn(number :: i64) -> i64 { number + 1 }))
      assert(missing_unless_positive(0, &twice/1))
      reject(missing_unless_positive(3, &twice/1))
    }

    test("is a parameter that goes to a function") {
      assert(parameter_goes_on(0) == 11112)
      assert(parameter_goes_on(3) == 2)
      assert(parameter_goes_on(8) == 7)
    }

    test("is never nil behind the check for it") {
      assert(is_there(fn(number :: i64) -> i64 { number }))
      reject(is_there(nil))
    }

    test("is never there") {
      assert(judged(nil) == 1)
    }

    test("stands in a field and in a list") {
      assert(applied(job(0).work) == 0)
      assert(applied(job(2).work) == 7)
      assert(applied(job_without_work().work) == 0)
      jobs = [job(1), job(0), job(3)]
      assert(applied(List.at(jobs, 0).work) == 6)
      assert(applied(List.at(jobs, 1).work) == 0)
      assert(applied(List.at(jobs, 2).work) == 8)
    }

    test("keeps the list that it captured") {
      assert(counted_by_closure(0) == 2300)
      assert(counted_by_closure(3) == 2359)
    }

    # The function that made it has ended when it is called.
    test("comes from a function that has it as a parameter") {
      assert(applied(literal_given(0)) == 0)
      kept = literal_given(3)
      other = literal_given(4)
      assert(applied(kept) == 11)
      assert(applied(other) == 12)
      assert(applied(kept) == 11)
    }

    test("comes out of a field and through a function that has it as a parameter") {
      held = %NilBesideValueTest.Work{change: adds_length(3)}
      kept = given(held.change, 3)
      other = given(held.change, 0)
      assert(applied(kept) == 11)
      assert(applied(other) == 0)
      assert(held.change(5) == 11)
    }

    test("comes from a function that has it as a parameter on every way") {
      kept = named_given(3)
      other = named_given(4)
      assert(applied(kept) == 11)
      assert(applied(other) == 12)
    }

    test("comes from a function that has it as a parameter and passes it on") {
      kept = passed_given(3)
      other = passed_given(4)
      assert(applied(kept) == 11)
      assert(applied(other) == 12)
      assert(applied(passed_given(0)) == 0)
    }

    test("captured one that is a parameter") {
      kept = wrapped_given(3)
      other = wrapped_given(4)
      assert(applied(kept) == 12)
      assert(applied(other) == 13)
      assert(applied(wrapped_given(0)) == 0)
    }

    test("comes out of a rescue") {
      kept = rescued_given(3)
      other = rescued_given(4)
      assert(applied(kept) == 11)
      assert(applied(other) == 12)
      assert(applied(rescued_given(0)) == 0)
    }

    test("goes from a parameter into a tuple") {
      kept = pair_given(3)
      other = pair_given(4)
      assert(applied(kept.0) == 11)
      assert(applied(other.0) == 12)
      assert(kept.1 == 3)
      assert(applied(pair_given(0).0) == 0)
    }

    test("goes from a parameter into a struct") {
      kept = job_given(3)
      other = job_given(4)
      assert(applied(kept.work) == 11)
      assert(applied(other.work) == 12)
      assert(applied(job_given(0).work) == 0)
    }
  }

  describe("an empty list is not nil") {
    test("in an arm beside nil") {
      assert(size(empty_or_nil(0)) == -1)
      assert(size(empty_or_nil(2)) == 0)
    }

    test("when a function has passed it on") {
      assert(size(passed_on(none())) == 0)
    }

    test("as an argument") {
      assert(size(none()) == 0)
      assert(map_size(same_scores(%{})) == 0)
      assert(row_count(no_rows()) == 0)
    }

    test("as an argument of a closure") {
      told = fn(maybe :: [i64] | nil) -> i64 { size(maybe) }
      assert(told(none()) == 0)
      assert(told(nil) == -1)
    }
  }

  # The type of the second head has nil in it as well.
  describe("a head for nil comes in front of one") {
    test("for a list") {
      assert(list_behind_nil(empty_or_nil(0)) == -1)
      assert(list_behind_nil(empty_or_nil(2)) == 0)
      assert(list_behind_nil([1, 2]) == 2)
    }

    test("for a struct with a list") {
      assert(crate_behind_nil(crate_or_nil(0)) == -1)
      assert(crate_behind_nil(crate_or_nil(2)) == 1)
    }

    test("for a string and for a number") {
      assert(text_behind_nil(text(0)) == -1)
      assert(text_behind_nil(text(2)) == 4)
      assert(number_behind_nil(number(0)) == -1)
      assert(number_behind_nil(number(2)) == 2)
    }

    test("in each of two parameters") {
      assert(two_lists(nil, empty_or_nil(0)) == 0)
      assert(two_lists(empty_or_nil(0), empty_or_nil(2)) == 10)
      assert(two_lists(nil, [1, 2]) == 12)
      assert(two_lists([1], empty_or_nil(0)) == 110)
      assert(two_lists(empty_or_nil(2), empty_or_nil(2)) == 1000)
      assert(two_lists([1], [1, 2]) == 1012)
    }

    test("in each of two parameters whose types have no nil in them") {
      assert(two_crates(crate_or_nil(0), crate_or_nil(0)) == 0)
      assert(two_crates(crate_or_nil(0), crate_or_nil(2)) == 11)
      assert(two_crates(crate_or_nil(2), crate_or_nil(0)) == 101)
      assert(two_crates(crate_or_nil(2), crate_or_nil(3)) == 1011)
    }
  }

  describe("a head takes a value apart that may be nil") {
    test("a struct") {
      assert(crate_apart(counted_crate(0)) == 0)
      assert(crate_apart(counted_crate(1)) == 100)
      assert(crate_apart(counted_crate(3)) == 32)
      assert(crate_apart(nil) == 0)
    }

    test("a list") {
      assert(list_apart(nil) == 0)
      assert(list_apart(from_if(0)) == 0)
      assert(list_apart(from_if(4)) == 43)
      assert(list_apart(empty_or_nil(2)) == 1)
      assert(list_apart_first(from_if(4)) == 43)
      assert(list_apart_first(empty_or_nil(2)) == 1)
      assert(list_apart_first(empty_or_nil(0)) == 0)
    }

    test("a string and a number") {
      assert(told_words("many") == 3)
      assert(told_words("other") == 2)
      assert(told_words(text(0)) == 1)
      assert(told_count(number(0)) == 1)
      assert(told_count(number(2)) == 2)
      assert(told_count(number(7)) == 3)
    }
  }

  describe("a head for nil comes behind one") {
    test("for a value that is there") {
      assert(crates_or_nil(crate_or_nil(0), crate_or_nil(0)) == 0)
      assert(crates_or_nil(crate_or_nil(0), crate_or_nil(2)) == 11)
      assert(crates_or_nil(crate_or_nil(2), crate_or_nil(0)) == 101)
      assert(crates_or_nil(crate_or_nil(2), crate_or_nil(3)) == 1011)
    }
  }

  describe("a head for a value stands between one for nil and one for both") {
    test("and has a guard") {
      assert(long_first(nil) == 0)
      assert(long_first([1, 2]) == 1)
      assert(long_first([5]) == 4)
      assert(long_first(none()) == 3)
      assert(long_first(empty_or_nil(0)) == 0)
    }
  }

  describe("a parameter that may be nil takes") {
    test("a number") {
      assert(number_or(7, 1) == 7)
      assert(number_or(List.length([1, 2]), 1) == 2)
      assert(number_or(nil, 1) == 1)
    }

    test("a string") {
      assert(text_or("given", "none") == "given")
      assert(text_or("gi" <> "ven", "none") == "given")
      assert(text_or(nil, "none") == "none")
    }

    test("a list") {
      assert(size([1, 2]) == 2)
      assert(size(nil) == -1)
    }
  }

  describe("a branch with nil in it") {
    test("can have a name and be looked at later") {
      assert(size_under_name(0) == -1)
      assert(size_under_name(1) == 0)
      assert(size_under_name(2) == 1)
    }

    test("tells its type also when nil comes first") {
      assert(length_under_name(0) == -1)
      assert(length_under_name(1) == 0)
      assert(length_under_name(2) == 1)
    }

    test("ends a function that calls itself until it gets nil") {
      assert(List.length(walk([1], 3)) == 4)
    }

    test("is right in each round of a loop") {
      assert(missing_rounds(6, 0) == 3)
    }
  }

  fn size(maybe :: [i64] | nil) -> i64 {
    case maybe {
      nil -> -1
      items -> List.length(items)
    }
  }

  fn function_is_missing(seed :: i64) -> Bool {
    extra = seed + 1
    work = if seed > 0 { fn(number :: i64) -> i64 { number + extra } } else { nil }
    work == nil
  }

  fn counted(count :: i64, _work :: (fn(i64) -> i64) | nil) -> i64 {
    count
  }

  fn unused_argument(seed :: i64) -> i64 {
    counted(seed, fn(number :: i64) -> i64 { number + seed }) + counted(seed, nil)
  }

  fn called_behind_a_check(seed :: i64) -> i64 {
    extra = seed + 1
    work = if seed > 0 { fn(number :: i64) -> i64 { number + extra } } else { nil }
    case work {
      nil -> 0
      there -> there(5)
    }
  }

  fn one_of_two(seed :: i64) -> i64 {
    work = case seed {
      0 -> nil
      1 -> fn(number :: i64) -> i64 { number - seed }
      _ -> {
        step = fn(number :: i64) -> i64 { number + 1 }
        extra = step(seed) - 1
        fn(number :: i64) -> i64 { number + extra }
      }
    }
    applied(work)
  }

  fn applied(work :: (fn(i64) -> i64) | nil) -> i64 {
    case work {
      nil -> 0
      there -> there(5)
    }
  }

  fn twice(number :: i64) -> i64 {
    number * 2
  }

  fn named_before_the_branch(seed :: i64) -> i64 {
    add = fn(number :: i64) -> i64 { number + seed }
    work = if seed > 0 { add } else { nil }
    applied(work) + applied(add) + add(1)
  }

  fn second_name_before_the_branch(seed :: i64) -> i64 {
    add = fn(number :: i64) -> i64 { number + seed }
    same = add
    work = if seed > 0 { same } else { nil }
    applied(work) * 10 + add(1)
  }

  fn second_name_in_the_branch(seed :: i64) -> i64 {
    add = fn(number :: i64) -> i64 { number + seed }
    work = if seed > 0 {
      same = add
      same
    } else {
      nil
    }
    applied(work) * 10 + add(1)
  }

  fn missing_unless_positive(seed :: i64, change :: fn(i64) -> i64) -> Bool {
    work = if seed > 0 { change } else { nil }
    work == nil
  }

  fn parameter_is_missing(seed :: i64) -> Bool {
    missing_unless_positive(seed, fn(number :: i64) -> i64 { number * seed })
  }

  fn is_missing(work :: (fn(i64) -> i64) | nil) -> Bool {
    work == nil
  }

  fn is_there(work :: (fn(i64) -> i64) | nil) -> Bool {
    case work {
      nil -> false
      there -> there != nil
    }
  }

  fn missing_by_head(nil) -> Bool {
    true
  }

  fn missing_by_head(_work :: (fn(i64) -> i64) | nil) -> Bool {
    false
  }

  # No function of this type is in a box anywhere.
  fn judged(judge :: (fn(String, i64) -> Bool) | nil) -> i64 {
    case judge {
      nil -> 1
      there -> if there("a", 2) { String.length("ab") } else { 3 }
    }
  }

  fn missing_in_a_loop(work :: (fn(i64) -> i64) | nil, times :: i64) -> Bool {
    if times == 0 {
      is_missing(work)
    } else {
      missing_in_a_loop(if times > 0 { work } else { nil }, times - 1)
    }
  }

  # A 1 for each way on which there is no function.
  fn missing_ways(seed :: i64, change :: fn(i64) -> i64) -> i64 {
    work = if seed > 0 { change } else { nil }
    pair = {work, seed}
    {again, _} = pair
    by_name = counts_if(is_missing(work), 1000)
    at_once = counts_if(is_missing(if seed > 0 { change } else { nil }), 100)
    behind_a_loop = counts_if(missing_in_a_loop(again, 3), 10)
    by_head = counts_if(missing_by_head(work), 10000)
    by_arm = counts_if(is_there(work), seed - 3)
    by_name + at_once + behind_a_loop + by_head + by_arm
  }

  fn counts_if(counts :: Bool, number :: i64) -> i64 {
    if counts { number } else { 0 }
  }

  # The closure captured a list, which nobody gives back twice.
  fn parameter_goes_on(seed :: i64) -> i64 {
    items = [seed, 2]
    missing_ways(seed, fn(number :: i64) -> i64 { number + List.length(items) }) + List.length(items)
  }

  fn adder_or_nil(seed :: i64) -> (fn(i64) -> i64) | nil {
    if seed > 0 { fn(number :: i64) -> i64 { number + seed } } else { nil }
  }

  fn adder_by_name(seed :: i64) -> (fn(i64) -> i64) | nil {
    case seed {
      0 -> nil
      _ -> {
        add = fn(number :: i64) -> i64 { number + seed }
        add
      }
    }
  }

  fn always_adder(seed :: i64) -> (fn(i64) -> i64) | nil {
    fn(number :: i64) -> i64 { number + seed }
  }

  # A parameter that is a function takes one in a box and one in none.
  fn given(change :: fn(i64) -> i64, seed :: i64) -> (fn(i64) -> i64) | nil {
    if seed > 0 { change } else { nil }
  }

  fn adds_length(seed :: i64) -> fn(i64) -> i64 {
    items = [seed, 2, 5]
    fn(number :: i64) -> i64 { number + List.length(items) + List.head(items) }
  }

  fn literal_given(seed :: i64) -> (fn(i64) -> i64) | nil {
    items = [seed, 2, 5]
    given(fn(number :: i64) -> i64 { number + List.length(items) + List.head(items) }, seed)
  }

  fn given_under_a_name(change :: fn(i64) -> i64, seed :: i64) -> (fn(i64) -> i64) | nil {
    again = change
    if seed > 0 { change } else { again }
  }

  fn named_given(seed :: i64) -> (fn(i64) -> i64) | nil {
    given_under_a_name(adds_length(seed), seed - 3)
  }

  fn passed_on_given(change :: fn(i64) -> i64, seed :: i64) -> (fn(i64) -> i64) | nil {
    given(change, seed)
  }

  fn passed_given(seed :: i64) -> (fn(i64) -> i64) | nil {
    passed_on_given(adds_length(seed), seed)
  }

  fn wrapped(change :: fn(i64) -> i64, seed :: i64) -> (fn(i64) -> i64) | nil {
    if seed > 0 { fn(number :: i64) -> i64 { change(number + 1) } } else { nil }
  }

  fn wrapped_given(seed :: i64) -> (fn(i64) -> i64) | nil {
    wrapped(adds_length(seed), seed)
  }

  fn given_or_rescued(change :: fn(i64) -> i64, seed :: i64) -> (fn(i64) -> i64) | nil {
    try {
      _found = checked(seed)
      change
    } rescue {
      _ -> nil
    }
  }

  fn rescued_given(seed :: i64) -> (fn(i64) -> i64) | nil {
    given_or_rescued(adds_length(seed), seed)
  }

  fn pair_of(change :: fn(i64) -> i64, seed :: i64) -> {(fn(i64) -> i64) | nil, i64} {
    chosen = if seed > 0 { change } else { nil }
    made = {chosen, seed}
    made
  }

  fn pair_given(seed :: i64) -> {(fn(i64) -> i64) | nil, i64} {
    pair_of(adds_length(seed), seed)
  }

  fn job_of(change :: fn(i64) -> i64, seed :: i64) -> NilBesideValueTest.Job {
    if seed > 0 {
      %NilBesideValueTest.Job{work: change, count: 1}
    } else {
      %NilBesideValueTest.Job{work: nil, count: 0}
    }
  }

  fn job_given(seed :: i64) -> NilBesideValueTest.Job {
    job_of(adds_length(seed), seed)
  }

  fn job(seed :: i64) -> NilBesideValueTest.Job {
    %NilBesideValueTest.Job{
      work: (if seed > 0 { fn(number :: i64) -> i64 { number + seed } } else { nil }),
      count: seed
    }
  }

  fn job_without_work() -> NilBesideValueTest.Job {
    %NilBesideValueTest.Job{work: nil, count: 1}
  }

  fn counted_by_closure(seed :: i64) -> i64 {
    items = [seed, 7]
    work = if seed > 0 { fn(number :: i64) -> i64 { List.at(items, 1) + number * List.length(items) } } else { nil }
    others = List.push(items, 1)
    called = case work {
      nil -> 0
      there -> there(5) + there(10) + there(4)
    }
    List.length(items) * 1000 + List.length(others) * 100 + called
  }

  fn crate_by_if(seed :: i64) -> NilBesideValueTest.Crate {
    items = [seed, 2]
    %NilBesideValueTest.Crate{got: (if seed > 0 { List.append(items, items) } else { nil }), count: 1}
  }

  fn crate_by_case(seed :: i64) -> NilBesideValueTest.Crate {
    items = [seed, 2]
    %NilBesideValueTest.Crate{
      got: (case seed {
        0 -> nil
        _ -> List.push(items, 3)
      }),
      count: 1
    }
  }

  fn same(value :: anything) -> anything {
    value
  }

  fn crate_by_my_own(seed :: i64) -> NilBesideValueTest.Crate {
    items = [seed, 2]
    %NilBesideValueTest.Crate{got: (if seed > 0 { same(items) } else { nil }), count: 1}
  }

  fn tuple_with_a_call(seed :: i64) -> {[i64] | nil, i64} {
    items = [seed, 2]
    {(if seed > 0 { List.append(items, items) } else { nil }), 1}
  }

  fn boxed_crate(seed :: i64) -> NilBesideValueTest.Outer {
    items = [seed, 2]
    %NilBesideValueTest.Outer{
      inside: %NilBesideValueTest.Crate{got: (if seed > 0 { List.append(items, items) } else { nil }), count: 1}
    }
  }

  fn call_or_nil(seed :: i64) -> [i64] | nil {
    items = [seed, 2]
    if seed > 0 { List.append(items, items) } else { nil }
  }

  fn named_call_or_nil(seed :: i64) -> [i64] | nil {
    items = [seed, 2]
    made = if seed > 0 { List.append(items, items) } else { nil }
    made
  }

  # The branch is no result of the function, which is a number.
  fn named_in_an_arm(seed :: i64) -> i64 {
    items = [seed, 2]
    if seed < 5 {
      made = if seed > 0 { List.append(items, items) } else { nil }
      size(made)
    } else {
      0
    }
  }

  fn from_if(seed :: i64) -> [i64] | nil {
    if seed > 0 { [seed, 2, 3] } else { nil }
  }

  fn without_else(seed :: i64) -> [i64] | nil {
    if seed > 0 {
      [seed]
    }
  }

  fn from_first_arm(seed :: i64) -> [i64] | nil {
    case seed {
      0 -> nil
      _ -> [seed, 2, 3]
    }
  }

  fn behind_guard(seed :: i64) -> [i64] | nil {
    case seed {
      number if number > 1 -> [number]
      _ -> nil
    }
  }

  fn from_cond(seed :: i64) -> [i64] | nil {
    cond {
      seed > 1 -> [seed]
      true -> nil
    }
  }

  fn checked(seed :: i64) -> [i64] {
    if seed < 1 { raise "too small" } else { [seed, 2] }
  }

  fn rescued(seed :: i64) -> [i64] | nil {
    try {
      checked(seed)
    } rescue {
      _ -> nil
    }
  }

  fn from_inner_branch(seed :: i64) -> [i64] | nil {
    if seed > 2 {
      [seed]
    } else {
      case seed {
        1 -> [1, 2]
        2 -> nil
        _ -> nil
      }
    }
  }

  fn named_nothing(seed :: i64) -> [i64] | nil {
    nothing = nil
    if seed > 1 { [seed] } else { nothing }
  }

  fn shelf(seed :: i64) -> NilBesideValueTest.Shelf {
    %NilBesideValueTest.Shelf{items: (if seed > 1 { [seed] } else { nil })}
  }

  fn map_size(maybe :: %{i64 => i64} | nil) -> i64 {
    case maybe {
      nil -> -1
      map -> Map.size(map)
    }
  }

  fn scores(seed :: i64) -> %{i64 => i64} | nil {
    if seed > 1 { %{seed => 2} } else { nil }
  }

  fn same_scores(scores :: %{i64 => i64}) -> %{i64 => i64} {
    scores
  }

  fn row_count(maybe :: [[i64]] | nil) -> i64 {
    case maybe {
      nil -> -1
      found -> List.length(found)
    }
  }

  fn rows(seed :: i64) -> [[i64]] | nil {
    if seed > 1 { [[seed], [3]] } else { nil }
  }

  fn no_rows() -> [[i64]] {
    []
  }

  fn basket_size(maybe :: NilBesideValueTest.Basket | nil) -> i64 {
    case maybe {
      nil -> -1
      found -> List.length(found.items)
    }
  }

  fn basket(seed :: i64) -> NilBesideValueTest.Basket | nil {
    if seed > 1 { %NilBesideValueTest.Basket{items: [seed]} } else { nil }
  }

  fn pair_size(maybe :: {[i64], i64} | nil) -> i64 {
    case maybe {
      nil -> -1
      {items, count} -> List.length(items) + count
    }
  }

  fn pair(seed :: i64) -> {[i64], i64} | nil {
    if seed > 1 { {[seed], 2} } else { nil }
  }

  fn text_or(maybe :: String | nil, other :: String) -> String {
    case maybe {
      nil -> other
      found -> found
    }
  }

  fn text(seed :: i64) -> String | nil {
    if seed > 1 { "many" } else { nil }
  }

  fn number_or(maybe :: i64 | nil, other :: i64) -> i64 {
    case maybe {
      nil -> other
      number -> number
    }
  }

  fn number(seed :: i64) -> i64 | nil {
    if seed > 1 { seed } else { nil }
  }

  fn list_behind_nil(nil) -> i64 {
    -1
  }

  fn list_behind_nil(items :: [i64] | nil) -> i64 {
    size(items)
  }

  fn crate_behind_nil(nil) -> i64 {
    -1
  }

  fn crate_behind_nil(crate :: NilBesideValueTest.Crate | nil) -> i64 {
    crate_count(crate)
  }

  fn crate_count(maybe :: NilBesideValueTest.Crate | nil) -> i64 {
    case maybe {
      nil -> -2
      crate -> crate.count
    }
  }

  fn crate_or_nil(seed :: i64) -> NilBesideValueTest.Crate | nil {
    if seed > 1 { crate_by_if(seed) } else { nil }
  }

  fn two_lists(nil, nil) -> i64 {
    0
  }

  fn two_lists(nil, right :: [i64] | nil) -> i64 {
    10 + size(right)
  }

  fn two_lists(left :: [i64] | nil, nil) -> i64 {
    100 + size(left) * 10
  }

  fn two_lists(left :: [i64] | nil, right :: [i64] | nil) -> i64 {
    1000 + size(left) * 10 + size(right)
  }

  fn two_crates(nil, nil) -> i64 {
    0
  }

  fn two_crates(nil, right :: NilBesideValueTest.Crate) -> i64 {
    10 + right.count
  }

  fn two_crates(left :: NilBesideValueTest.Crate, nil) -> i64 {
    100 + left.count
  }

  fn two_crates(left :: NilBesideValueTest.Crate, right :: NilBesideValueTest.Crate) -> i64 {
    1000 + left.count * 10 + right.count
  }

  fn crates_or_nil(left :: NilBesideValueTest.Crate, right :: NilBesideValueTest.Crate) -> i64 {
    1000 + left.count * 10 + right.count
  }

  fn crates_or_nil(left :: NilBesideValueTest.Crate, nil) -> i64 {
    100 + left.count
  }

  fn crates_or_nil(nil, right :: NilBesideValueTest.Crate) -> i64 {
    10 + right.count
  }

  fn crates_or_nil(nil, nil) -> i64 {
    0
  }

  fn counted_crate(seed :: i64) -> NilBesideValueTest.Crate | nil {
    if seed > 0 { %NilBesideValueTest.Crate{got: [seed, 2], count: seed} } else { nil }
  }

  fn crate_apart(nil) -> i64 {
    0
  }

  fn crate_apart(%NilBesideValueTest.Crate{count: 1} :: NilBesideValueTest.Crate | nil) -> i64 {
    100
  }

  fn crate_apart(%NilBesideValueTest.Crate{got: got, count: count} :: NilBesideValueTest.Crate | nil) -> i64 {
    size(got) + count * 10
  }

  fn list_apart(nil) -> i64 {
    0
  }

  fn list_apart([] :: [i64] | nil) -> i64 {
    1
  }

  fn list_apart([first | _] :: [i64] | nil) -> i64 {
    first * 10 + 3
  }

  fn list_apart_first([first | _] :: [i64] | nil) -> i64 {
    first * 10 + 3
  }

  fn list_apart_first([] :: [i64] | nil) -> i64 {
    1
  }

  fn list_apart_first(nil) -> i64 {
    0
  }

  fn told_words(nil) -> i64 {
    1
  }

  fn told_words("many" :: String | nil) -> i64 {
    3
  }

  fn told_words(_words :: String | nil) -> i64 {
    2
  }

  fn told_count(nil) -> i64 {
    1
  }

  fn told_count(2 :: i64 | nil) -> i64 {
    2
  }

  fn told_count(_count :: i64 | nil) -> i64 {
    3
  }

  fn long_first(nil) -> i64 {
    0
  }

  fn long_first(items :: [i64]) -> i64 if List.length(items) > 1 {
    1
  }

  fn long_first(items :: [i64] | nil) -> i64 {
    case items {
      nil -> 2
      there -> 3 + List.length(there)
    }
  }

  fn text_behind_nil(nil) -> i64 {
    -1
  }

  fn text_behind_nil(words :: String | nil) -> i64 {
    String.length(text_or(words, ""))
  }

  fn number_behind_nil(nil) -> i64 {
    -1
  }

  fn number_behind_nil(count :: i64 | nil) -> i64 {
    number_or(count, 7)
  }

  fn none() -> [i64] {
    []
  }

  fn empty_or_nil(seed :: i64) -> [i64] | nil {
    if seed > 1 { none() } else { nil }
  }

  fn passed_on(items :: [i64]) -> [i64] | nil {
    items
  }

  fn size_under_name(seed :: i64) -> i64 {
    maybe = case seed {
      0 -> nil
      1 -> none()
      _ -> [seed]
    }
    size(maybe)
  }

  fn length_under_name(seed :: i64) -> i64 {
    maybe = case seed {
      0 -> nil
      1 -> none()
      _ -> [seed]
    }
    case maybe {
      nil -> -1
      items -> List.length(items)
    }
  }

  fn grown(items :: [i64], times :: i64) -> [i64] | nil {
    if times > 0 { List.push(items, times) } else { nil }
  }

  fn walk(items :: [i64], times :: i64) -> [i64] {
    case grown(items, times) {
      nil -> items
      longer -> walk(longer, times - 1)
    }
  }

  fn missing_rounds(times :: i64, missing :: i64) -> i64 {
    if times == 0 {
      missing
    } else {
      maybe = if Integer.remainder(times, 2) == 0 { [times] } else { nil }
      case maybe {
        nil -> missing_rounds(times - 1, missing + 1)
        _items -> missing_rounds(times - 1, missing)
      }
    }
  }
}
