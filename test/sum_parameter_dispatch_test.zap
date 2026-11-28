@doc = """
  A function whose clauses take `nil` or values of one type at a
  parameter, or one struct type per clause, runs the first clause whose
  patterns and guard accept the arguments -- every clause counts, a
  pattern inside a clause is checked, and a clause's bindings see the
  value at its own type. A `~>` step into such a function reaches the
  catch basin when no clause matches.
  """

pub struct SumParameterDispatchTest {
  use Zest.Case

  # The arguments are `i64 | nil` values (`maybe_number`): a bare integer
  # literal passed to an `i64 | nil` parameter fails to compile for a
  # separate reason -- the backend lowers an optional parameter whose
  # payload is not a struct to `anytype` -- recorded as its own repro.
  describe("a parameter taking nil or values of one type") {
    test("checks a literal clause beside the binding clause") {
      assert(seven_or_other(nil) == "none")
      assert(seven_or_other(maybe_number(7)) == "seven")
      assert(seven_or_other(maybe_number(8)) == "other")
    }

    test("checks a guarded clause") {
      assert(seven_or_positive(nil) == "none")
      assert(seven_or_positive(maybe_number(7)) == "seven")
      assert(seven_or_positive(maybe_number(8)) == "positive")
    }

    test("gives a binding clause the unwrapped value") {
      assert(bumped(nil) == 0)
      assert(bumped(maybe_number(41)) == 42)
      assert(bumped(maybe_number(1)) == 2)
    }

    test("reaches the catch basin when no clause matches") {
      assert(try_seven_or_positive(maybe_number(8)) == "positive")
      assert(try_seven_or_positive(maybe_number(-1)) == "basin")
      assert(try_seven_or_positive(nil) == "none")
    }
  }

  describe("one struct type per clause") {
    test("binds each clause's own fields") {
      assert(tree_weight(%SumParameterDispatchTest.Leaf{weight: 3}) == 3)
      assert(tree_weight(%SumParameterDispatchTest.Node{value: 5}) == 50)
    }

    test("checks a literal field inside a struct pattern") {
      assert(zero_leaf_or_node(%SumParameterDispatchTest.Leaf{weight: 0}) == 1)
      assert(zero_leaf_or_node(%SumParameterDispatchTest.Node{value: 0}) == 100)
      assert(zero_leaf_or_node(%SumParameterDispatchTest.Node{value: 7}) == 107)
    }

    test("reaches the catch basin when no clause matches") {
      assert(try_zero_leaf_or_node(%SumParameterDispatchTest.Leaf{weight: 0}) == 1)
      assert(try_zero_leaf_or_node(%SumParameterDispatchTest.Leaf{weight: 5}) == -1)
    }

    test("checks a guard and several clauses of one struct type") {
      assert(weight_class(%SumParameterDispatchTest.Leaf{weight: 0}) == "empty")
      assert(weight_class(%SumParameterDispatchTest.Leaf{weight: 20}) == "heavy")
      assert(weight_class(%SumParameterDispatchTest.Leaf{weight: 5}) == "light")
      assert(weight_class(%SumParameterDispatchTest.Node{value: 1}) == "node")
    }
  }

  describe("patterns beside the sum parameter") {
    test("checks a pattern on another parameter") {
      assert(scaled_or_none(nil, 3) == 0)
      assert(scaled_or_none(maybe_number(5), 0) == 5)
      assert(scaled_or_none(maybe_number(5), 3) == 15)
    }

    test("checks a guarded nil clause") {
      assert(guarded_nil(nil, true) == "nil-on")
      assert(guarded_nil(nil, false) == "nil-off")
      assert(guarded_nil(maybe_number(3), false) == "value")
    }

    test("binds a nil-typed parameter to nil") {
      assert(nil_label(nil, :plain) == nil)
      assert(label_text(nil_label(nil, :bold)) == "styled")
      assert(label_text(nil_label(maybe_number(1), :plain)) == "value")
    }
  }

  describe("an owned payload is released on every exit") {
    # `assert_no_leaks` observes the releases under `Memory.Tracking`; it is a
    # documented no-op under the refcounted `Memory.ARC` corpus manager.
    test("an optional payload, on a clause's return and on the catch basin") {
      assert_no_leaks {
        assert(item_count(maybe_items(3)) == 3)
        assert(item_count(maybe_items(0)) == -100)
        assert(item_count(nil) == 0)
        assert(try_item_count(maybe_items(1)) == -1)
        assert(try_item_count(maybe_items(2)) == 2)
      }
    }

    test("an optional payload, through self-recursion") {
      assert_no_leaks {
        assert(link_count(make_links(3), 0) == 3)
        assert(link_count(nil, 0) == 0)
      }
    }

    test("an optional payload, borrowed by two calls") {
      assert_no_leaks {
        links = make_links(2)
        assert(link_count(links, 0) == 2)
        assert(link_count(links, 0) == 2)
      }
    }

    test("a union payload, on a clause's return and on the catch basin") {
      assert_no_leaks {
        assert(stock(make_bag(3)) == 3)
        assert(stock(make_bag(0)) == 0)
        assert(stock(make_shelf()) == 2)
        assert(try_stock(make_bag(1)) == -1)
        assert(try_stock(make_bag(2)) == 2)
      }
    }
  }

  describe("a self-recursive function over an optional parameter runs in constant stack") {
    test("an optional-dispatched loop recurses a million deep") {
      assert_no_leaks {
        assert(count_down_to_nil(maybe_number(1000000), 0) == 1000001)
      }
    }

    test("an optional-dispatched loop over state owning a list recurses a million deep") {
      assert_no_leaks {
        assert(drain_tally(maybe_tally(1000000), 0) == 2000002)
        tally = maybe_tally(1000)
        assert(drain_tally(tally, 0) == 2002)
        assert(drain_tally(tally, 0) == 2002)
      }
    }

    test("an optional-dispatched loop passing a struct that owns a fresh list") {
      assert_no_leaks {
        assert(grow_tally(%SumParameterDispatchTest.Tally{n: 1000, items: [100, 200]}, 0) == 2002)
        tally = %SumParameterDispatchTest.Tally{n: 50, items: [100, 200]}
        assert(grow_tally(tally, 0) == 102)
        assert(grow_tally(tally, 0) == 102)
      }
    }

    test("a tail call passing a field of the borrowed payload") {
      assert_no_leaks {
        links = make_links(20)
        assert(link_count(links, 0) == 20)
        assert(link_count(links, 0) == 20)
      }
    }
  }

  describe("a self-recursive function over a union parameter runs in constant stack") {
    test("a guarded union-dispatched loop recurses a million deep") {
      assert_no_leaks {
        assert(run(%SumParameterDispatchTest.Counter{n: 1000000}, 0) == 1000000)
      }
    }

    test("a union-dispatched loop over state owning a list recurses a million deep") {
      assert_no_leaks {
        assert(tally_steps(%SumParameterDispatchTest.Tally{n: 1000000, items: make_items(2)}, 0) == 1000002)
        tally = %SumParameterDispatchTest.Tally{n: 1000, items: make_items(2)}
        assert(tally_steps(tally, 0) == 1002)
        assert(tally_steps(tally, 0) == 1002)
      }
    }

    test("a union-dispatched loop passing a struct that owns a fresh list") {
      assert_no_leaks {
        assert(churn(%SumParameterDispatchTest.Tally{n: 1000, items: [100, 200]}, 0) == 2002)
        tally = %SumParameterDispatchTest.Tally{n: 50, items: [100, 200]}
        assert(churn(tally, 0) == 102)
        assert(churn(tally, 0) == 102)
      }
    }

    test("a union-dispatched loop whose clause never reads the payload it was handed") {
      assert_no_leaks {
        assert(skim(%SumParameterDispatchTest.Tally{n: 0, items: [1, 2]}, 0) == 4)
        tally = %SumParameterDispatchTest.Tally{n: 0, items: [1, 2]}
        assert(skim(tally, 0) == 4)
        assert(skim(tally, 0) == 4)
      }
    }
  }

  describe("a union-dispatched argument is wrapped without leaking") {
    test("a self-call passing a field of the borrowed payload") {
      assert_no_leaks {
        assert(last_twig(make_fork()) == 2)
        fork = make_fork()
        assert(last_twig(fork) == 2)
        assert(last_twig(fork) == 2)
      }
    }

    test("the same value passed to repeated calls") {
      assert_no_leaks {
        bag = make_bag(3)
        assert(stock(bag) == 3)
        assert(stock(bag) == 3)
        assert(stock(bag) == 3)
      }
    }

    test("a value forwarded by a function that borrows it") {
      assert_no_leaks {
        assert(forward_stock(make_bag(2)) == 2)
        bag = make_bag(3)
        assert(forward_stock(bag) == 3)
        assert(forward_stock(bag) == 3)
      }
    }

    test("a value passed to a function of another struct") {
      assert_no_leaks {
        assert(SumParameterDispatchTest.Pantry.stock(make_bag(2)) == 2)
        assert(SumParameterDispatchTest.Pantry.stock(make_shelf()) == 20)
        bag = make_bag(4)
        assert(SumParameterDispatchTest.Pantry.stock(bag) == 4)
        assert(SumParameterDispatchTest.Pantry.restock(bag) == 5)
      }
    }

    test("a self-recursive tree walk") {
      assert_no_leaks {
        assert(tree_items(make_fork()) == 6)
        fork = make_fork()
        assert(tree_items(fork) == 6)
        assert(tree_items(fork) == 6)
      }
    }

    test("a trivial variant beside a managed one") {
      assert_no_leaks {
        assert(heft(%SumParameterDispatchTest.Leaf{weight: 4}) == 4)
        assert(heft(make_bag(3)) == 3)
        bag = make_bag(2)
        assert(heft(bag) == 2)
        assert(heft(bag) == 2)
      }
    }

    test("an argument moved into the function") {
      assert_no_leaks {
        assert(devour(make_bag(3)) == 3)
        assert(devour(make_bag(0)) == 0)
        assert(devour(make_shelf()) == 2)
        bag = make_bag(4)
        assert(devour(bag) == 4)
      }
    }

    test("an argument lent to the function") {
      assert_no_leaks {
        assert(peek(make_bag(3)) == 3)
        assert(peek(make_shelf()) == 2)
        bag = make_bag(4)
        assert(peek(bag) == 4)
        assert(peek(bag) == 4)
      }
    }

    test("a moved argument threaded through a self tail call") {
      assert_no_leaks {
        assert(drain_bag(make_bag(3), 0) == 3)
        assert(drain_bag(make_shelf(), 0) == 2)
      }
    }

    test("a function reference") {
      assert_no_leaks {
        assert(&heft/1(%SumParameterDispatchTest.Leaf{weight: 4}) == 4)
        assert(&heft/1(make_bag(3)) == 3)
        assert(apply_to_leaf(&heft/1, %SumParameterDispatchTest.Leaf{weight: 5}) == 5)
      }
    }
  }

  # A borrowed parameter's callee never releases it, and a tail call has no
  # position after it, so a self tail call into a borrowed parameter must
  # hand over a borrow of a value an ancestor frame owns: here a field of
  # the borrowed payload, wrapped into the dispatch union.
  describe("a self tail call into a borrowed parameter") {
    test("a field of the borrowed payload handed to a borrowed union-dispatched parameter") {
      assert_no_leaks {
        assert(borrowed_last_twig(make_fork()) == 2)
        fork = make_fork()
        assert(borrowed_last_twig(fork) == 2)
        assert(borrowed_last_twig(fork) == 2)
      }
    }

    test("a field bound before a case and handed to a borrowed union-dispatched parameter inside an arm") {
      assert_no_leaks {
        assert(borrowed_arm_last_twig(make_fork()) == 2)
        fork = make_fork()
        assert(borrowed_arm_last_twig(fork) == 2)
        assert(borrowed_arm_last_twig(fork) == 2)
      }
    }

    test("a field bound by the clause head's struct pattern and handed to a borrowed union-dispatched parameter inside an arm") {
      assert_no_leaks {
        assert(borrowed_head_last_twig(make_fork()) == 2)
        fork = make_fork()
        assert(borrowed_head_last_twig(fork) == 2)
        assert(borrowed_head_last_twig(fork) == 2)
      }
    }
  }

  describe("groups of one name at different arities") {
    test("each dispatches over its own union") {
      assert(measure(%SumParameterDispatchTest.Leaf{weight: 2}) == 2)
      assert(measure(%SumParameterDispatchTest.Node{value: 3}) == 30)
      assert(measure(%SumParameterDispatchTest.Leaf{weight: 2}, 5) == 10)
      assert(measure(make_bag(3), 5) == 15)
    }
  }

  fn maybe_number(value :: i64) -> i64 | nil {
    value
  }

  fn seven_or_other(nil) -> String {
    "none"
  }

  fn seven_or_other(7 :: i64) -> String {
    "seven"
  }

  fn seven_or_other(_other :: i64) -> String {
    "other"
  }

  fn seven_or_positive(nil) -> String {
    "none"
  }

  fn seven_or_positive(7 :: i64) -> String {
    "seven"
  }

  fn seven_or_positive(value :: i64) -> String if value > 0 {
    "positive"
  }

  fn try_seven_or_positive(value :: i64 | nil) -> String {
    value
    |> seven_or_positive()
    ~> {
      _ -> "basin"
    }
  }

  fn bumped(nil) -> i64 {
    0
  }

  fn bumped(value :: i64) -> i64 {
    value + 1
  }

  fn tree_weight(%SumParameterDispatchTest.Leaf{weight: weight} :: SumParameterDispatchTest.Leaf) -> i64 {
    weight
  }

  fn tree_weight(%SumParameterDispatchTest.Node{value: value} :: SumParameterDispatchTest.Node) -> i64 {
    value * 10
  }

  fn zero_leaf_or_node(%SumParameterDispatchTest.Leaf{weight: 0} :: SumParameterDispatchTest.Leaf) -> i64 {
    1
  }

  fn zero_leaf_or_node(%SumParameterDispatchTest.Node{value: value} :: SumParameterDispatchTest.Node) -> i64 {
    value + 100
  }

  fn try_zero_leaf_or_node(leaf :: SumParameterDispatchTest.Leaf) -> i64 {
    leaf
    |> zero_leaf_or_node()
    ~> {
      _ -> -1
    }
  }

  fn weight_class(%SumParameterDispatchTest.Leaf{weight: 0} :: SumParameterDispatchTest.Leaf) -> String {
    "empty"
  }

  fn weight_class(leaf :: SumParameterDispatchTest.Leaf) -> String if leaf.weight > 10 {
    "heavy"
  }

  fn weight_class(_leaf :: SumParameterDispatchTest.Leaf) -> String {
    "light"
  }

  fn weight_class(_node :: SumParameterDispatchTest.Node) -> String {
    "node"
  }

  fn scaled_or_none(nil, _factor :: i64) -> i64 {
    0
  }

  fn scaled_or_none(value :: i64, 0 :: i64) -> i64 {
    value
  }

  fn scaled_or_none(value :: i64, factor :: i64) -> i64 {
    value * factor
  }

  fn guarded_nil(nil, flag :: Bool) -> String if flag {
    "nil-on"
  }

  fn guarded_nil(nil, _flag :: Bool) -> String {
    "nil-off"
  }

  fn guarded_nil(_value :: i64, _flag :: Bool) -> String {
    "value"
  }

  fn nil_label(missing :: nil, :plain :: Atom) -> String | nil {
    missing
  }

  fn nil_label(_missing :: nil, _style :: Atom) -> String | nil {
    "styled"
  }

  fn label_text(nil) -> String {
    "nil"
  }

  fn label_text(text :: String) -> String {
    text
  }

  fn nil_label(_value :: i64, _style :: Atom) -> String | nil {
    "value"
  }

  fn make_items(0 :: i64) -> [i64] {
    []
  }

  fn make_items(count :: i64) -> [i64] {
    [count | make_items(count - 1)]
  }

  fn maybe_items(count :: i64) -> [i64] | nil {
    make_items(count)
  }

  fn item_count(nil) -> i64 {
    0
  }

  fn item_count([] :: [i64]) -> i64 {
    -100
  }

  fn item_count(items :: [i64]) -> i64 if List.length(items) > 1 {
    List.length(items)
  }

  fn try_item_count(items :: [i64] | nil) -> i64 {
    items
    |> item_count()
    ~> {
      _ -> -1
    }
  }

  fn make_links(0 :: i64) -> SumParameterDispatchTest.Link | nil {
    nil
  }

  fn make_links(count :: i64) -> SumParameterDispatchTest.Link | nil {
    %SumParameterDispatchTest.Link{value: count, next: make_links(count - 1)}
  }

  fn link_count(nil, count :: i64) -> i64 {
    count
  }

  fn link_count(link :: SumParameterDispatchTest.Link, count :: i64) -> i64 {
    link_count(link.next, count + 1)
  }

  fn make_bag(count :: i64) -> SumParameterDispatchTest.Bag {
    %SumParameterDispatchTest.Bag{items: make_items(count)}
  }

  fn make_shelf() -> SumParameterDispatchTest.Shelf {
    %SumParameterDispatchTest.Shelf{counts: %{apples: 3, pears: 4}}
  }

  fn stock(%SumParameterDispatchTest.Bag{items: []} :: SumParameterDispatchTest.Bag) -> i64 {
    0
  }

  fn stock(bag :: SumParameterDispatchTest.Bag) -> i64 if List.length(bag.items) > 1 {
    List.length(bag.items)
  }

  fn stock(shelf :: SumParameterDispatchTest.Shelf) -> i64 {
    Map.size(shelf.counts)
  }

  fn try_stock(bag :: SumParameterDispatchTest.Bag) -> i64 {
    bag
    |> stock()
    ~> {
      _ -> -1
    }
  }

  fn forward_stock(bag :: SumParameterDispatchTest.Bag) -> i64 {
    stock(bag)
  }

  fn predecessor(0 :: i64) -> i64 | nil {
    nil
  }

  fn predecessor(value :: i64) -> i64 | nil {
    value - 1
  }

  fn count_down_to_nil(nil, steps :: i64) -> i64 {
    steps
  }

  fn count_down_to_nil(value :: i64, steps :: i64) -> i64 {
    count_down_to_nil(predecessor(value), steps + 1)
  }

  fn maybe_tally(count :: i64) -> SumParameterDispatchTest.Tally | nil {
    %SumParameterDispatchTest.Tally{n: count, items: make_items(2)}
  }

  fn shrink_tally(tally :: SumParameterDispatchTest.Tally) -> SumParameterDispatchTest.Tally | nil if tally.n > 0 {
    %SumParameterDispatchTest.Tally{n: tally.n - 1, items: tally.items}
  }

  fn shrink_tally(_tally :: SumParameterDispatchTest.Tally) -> SumParameterDispatchTest.Tally | nil {
    nil
  }

  fn drain_tally(nil, steps :: i64) -> i64 {
    steps
  }

  fn drain_tally(tally :: SumParameterDispatchTest.Tally, steps :: i64) -> i64 {
    drain_tally(shrink_tally(tally), steps + List.length(tally.items))
  }

  fn grow_tally(nil, steps :: i64) -> i64 {
    steps
  }

  fn grow_tally(tally :: SumParameterDispatchTest.Tally, steps :: i64) -> i64 if tally.n > 0 {
    grow_tally(%SumParameterDispatchTest.Tally{n: tally.n - 1, items: [tally.n | tally.items]}, steps + 1)
  }

  fn grow_tally(tally :: SumParameterDispatchTest.Tally, steps :: i64) -> i64 {
    steps + List.length(tally.items)
  }

  fn run(counter :: SumParameterDispatchTest.Counter, steps :: i64) -> i64 if counter.n > 0 {
    run(%SumParameterDispatchTest.Counter{n: counter.n - 1}, steps + 1)
  }

  fn run(_counter :: SumParameterDispatchTest.Counter, steps :: i64) -> i64 {
    run(%SumParameterDispatchTest.Done{steps: steps}, steps)
  }

  fn run(done :: SumParameterDispatchTest.Done, _steps :: i64) -> i64 {
    done.steps
  }

  fn tally_steps(tally :: SumParameterDispatchTest.Tally, steps :: i64) -> i64 if tally.n > 0 {
    tally_steps(%SumParameterDispatchTest.Tally{n: tally.n - 1, items: tally.items}, steps + 1)
  }

  fn tally_steps(tally :: SumParameterDispatchTest.Tally, steps :: i64) -> i64 {
    tally_steps(%SumParameterDispatchTest.Done{steps: steps + List.length(tally.items)}, steps)
  }

  fn tally_steps(done :: SumParameterDispatchTest.Done, _steps :: i64) -> i64 {
    done.steps
  }

  fn churn(tally :: SumParameterDispatchTest.Tally, steps :: i64) -> i64 if tally.n > 0 {
    churn(%SumParameterDispatchTest.Tally{n: tally.n - 1, items: [tally.n | tally.items]}, steps + 1)
  }

  fn churn(tally :: SumParameterDispatchTest.Tally, steps :: i64) -> i64 {
    churn(%SumParameterDispatchTest.Done{steps: steps + List.length(tally.items)}, steps)
  }

  fn churn(done :: SumParameterDispatchTest.Done, _steps :: i64) -> i64 {
    done.steps
  }

  fn skim(_tally :: SumParameterDispatchTest.Tally, steps :: i64) -> i64 if steps < 3 {
    skim(%SumParameterDispatchTest.Tally{n: steps, items: [steps]}, steps + 1)
  }

  fn skim(tally :: SumParameterDispatchTest.Tally, steps :: i64) -> i64 {
    skim(%SumParameterDispatchTest.Done{steps: steps + List.length(tally.items)}, steps)
  }

  fn skim(done :: SumParameterDispatchTest.Done, _steps :: i64) -> i64 {
    done.steps
  }

  fn make_twig(count :: i64) -> SumParameterDispatchTest.Twig {
    %SumParameterDispatchTest.Twig{items: make_items(count)}
  }

  fn make_fork() -> SumParameterDispatchTest.Fork {
    %SumParameterDispatchTest.Fork{left: make_twig(1), right: make_twig(2), items: make_items(3)}
  }

  # Each union-dispatched group below has a guarded or patterned clause: a
  # group whose clauses differ only in their parameter types resolves each
  # call to one clause statically and never dispatches on a union.

  fn last_twig(fork :: SumParameterDispatchTest.Fork) -> i64 if List.length(fork.items) > 0 {
    last_twig(fork.right)
  }

  fn last_twig(fork :: SumParameterDispatchTest.Fork) -> i64 {
    last_twig(fork.left)
  }

  fn last_twig(twig :: SumParameterDispatchTest.Twig) -> i64 {
    List.length(twig.items)
  }

  fn tree_items(fork :: SumParameterDispatchTest.Fork) -> i64 {
    tree_items(fork.left) + tree_items(fork.right) + List.length(fork.items)
  }

  fn tree_items(%SumParameterDispatchTest.Twig{items: []} :: SumParameterDispatchTest.Twig) -> i64 {
    0
  }

  fn tree_items(twig :: SumParameterDispatchTest.Twig) -> i64 {
    List.length(twig.items)
  }

  fn heft(%SumParameterDispatchTest.Leaf{weight: 0} :: SumParameterDispatchTest.Leaf) -> i64 {
    0
  }

  fn heft(leaf :: SumParameterDispatchTest.Leaf) -> i64 {
    leaf.weight
  }

  fn heft(bag :: SumParameterDispatchTest.Bag) -> i64 {
    List.length(bag.items)
  }

  fn devour(%SumParameterDispatchTest.Bag{items: []} :: unique SumParameterDispatchTest.Bag) -> i64 {
    0
  }

  fn devour(bag :: unique SumParameterDispatchTest.Bag) -> i64 {
    List.length(bag.items)
  }

  fn devour(shelf :: unique SumParameterDispatchTest.Shelf) -> i64 {
    Map.size(shelf.counts)
  }

  fn peek(%SumParameterDispatchTest.Bag{items: []} :: borrowed SumParameterDispatchTest.Bag) -> i64 {
    0
  }

  fn peek(bag :: borrowed SumParameterDispatchTest.Bag) -> i64 {
    List.length(bag.items)
  }

  fn peek(shelf :: borrowed SumParameterDispatchTest.Shelf) -> i64 {
    Map.size(shelf.counts)
  }

  fn drain_bag(%SumParameterDispatchTest.Bag{items: []} :: unique SumParameterDispatchTest.Bag, total :: i64) -> i64 {
    total
  }

  fn drain_bag(bag :: unique SumParameterDispatchTest.Bag, total :: i64) -> i64 {
    drain_bag(%SumParameterDispatchTest.Bag{items: List.tail(bag.items)}, total + 1)
  }

  fn drain_bag(shelf :: unique SumParameterDispatchTest.Shelf, total :: i64) -> i64 {
    total + Map.size(shelf.counts)
  }

  fn borrowed_last_twig(fork :: borrowed SumParameterDispatchTest.Fork) -> i64 if List.length(fork.items) > 0 {
    borrowed_last_twig(fork.right)
  }

  fn borrowed_last_twig(fork :: borrowed SumParameterDispatchTest.Fork) -> i64 {
    borrowed_last_twig(fork.left)
  }

  fn borrowed_last_twig(twig :: borrowed SumParameterDispatchTest.Twig) -> i64 {
    List.length(twig.items)
  }

  fn borrowed_arm_last_twig(fork :: borrowed SumParameterDispatchTest.Fork) -> i64 if List.length(fork.items) > 0 {
    right = fork.right
    case fork.items {
      [] -> borrowed_arm_last_twig(fork.left)
      _ -> borrowed_arm_last_twig(right)
    }
  }

  fn borrowed_arm_last_twig(fork :: borrowed SumParameterDispatchTest.Fork) -> i64 {
    borrowed_arm_last_twig(fork.left)
  }

  fn borrowed_arm_last_twig(twig :: borrowed SumParameterDispatchTest.Twig) -> i64 {
    List.length(twig.items)
  }

  # The head pattern binds `right` through a field read with no `local_set`,
  # so the field read, the dispatch-union wrap and the self tail call sit in
  # different streams (the read in the entry, the rest in the `if` arm).
  fn borrowed_head_last_twig(%SumParameterDispatchTest.Fork{right: right, items: items} :: borrowed SumParameterDispatchTest.Fork) -> i64 {
    if List.length(items) > 0 {
      borrowed_head_last_twig(right)
    } else {
      0
    }
  }

  fn borrowed_head_last_twig(twig :: borrowed SumParameterDispatchTest.Twig) -> i64 {
    List.length(twig.items)
  }

  fn apply_to_leaf(weigh :: fn(SumParameterDispatchTest.Leaf) -> i64, leaf :: SumParameterDispatchTest.Leaf) -> i64 {
    weigh(leaf)
  }

  fn measure(%SumParameterDispatchTest.Leaf{weight: 0} :: SumParameterDispatchTest.Leaf) -> i64 {
    -1
  }

  fn measure(leaf :: SumParameterDispatchTest.Leaf) -> i64 {
    leaf.weight
  }

  fn measure(node :: SumParameterDispatchTest.Node) -> i64 {
    node.value * 10
  }

  fn measure(%SumParameterDispatchTest.Leaf{weight: 0} :: SumParameterDispatchTest.Leaf, _scale :: i64) -> i64 {
    -1
  }

  fn measure(leaf :: SumParameterDispatchTest.Leaf, scale :: i64) -> i64 {
    leaf.weight * scale
  }

  fn measure(bag :: SumParameterDispatchTest.Bag, scale :: i64) -> i64 {
    List.length(bag.items) * scale
  }
}
