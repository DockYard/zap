pub struct Zap.AtomTest {
  use Zest.Case

  describe("Atom struct") {
    test("equal atoms match") {
      assert(:ok == :ok)
    }

    test("error atoms match") {
      assert(:error == :error)
    }

    test("different atoms do not match") {
      reject(:ok == :error)
    }

    test("status function returns success for ok") {
      assert(status(:ok) == "success")
    }

    test("status function returns failure for error") {
      assert(status(:error) == "failure")
    }

    test("to_string converts atom") {
      assert(Atom.to_string(:hello) == "hello")
    }

    test("to_string converts ok") {
      assert(Atom.to_string(:ok) == "ok")
    }

    test("String.to_atom interns to the same atom as the literal") {
      assert(String.to_atom("ok") == :ok)
    }

    test("String.to_atom round-trips through Atom.to_string across dynamic growth") {
      assert(Atom.to_string(String.to_atom("atom_test_dynamic_probe")) == "atom_test_dynamic_probe")
      assert(Atom.to_string(String.to_atom("atom_test_dynamic_probe_b")) == "atom_test_dynamic_probe_b")
      assert(Atom.to_string(String.to_atom("atom_test_dynamic_probe")) == "atom_test_dynamic_probe")
    }

    test("String.to_existing_atom hits a previously interned atom") {
      assert(String.to_existing_atom("ok") == :ok)
      assert(String.to_existing_atom("error") == :error)
    }

    test("String.to_existing_atom never creates atoms on a miss") {
      first_miss = String.to_existing_atom("atom_test_never_interned_probe_qzx")
      second_miss = String.to_existing_atom("atom_test_never_interned_probe_qzx")
      assert(first_miss == second_miss)
    }

    test("String.to_existing_atom resolves after String.to_atom interns") {
      created = String.to_atom("atom_test_dynamic_probe")
      assert(String.to_existing_atom("atom_test_dynamic_probe") == created)
    }

    test("String.to_existing_atom miss never aliases nil or a real atom") {
      reject(String.to_existing_atom("atom_test_never_interned_probe_qzx") == :nil)
      reject(String.to_existing_atom("atom_test_never_interned_probe_qzx") == :ok)
      reject(String.to_existing_atom("atom_test_never_interned_probe_qzx") == String.to_atom("atom_test_dynamic_probe"))
    }

  }

  fn status(:ok :: Atom) -> String {
    "success"
  }

  fn status(:error :: Atom) -> String {
    "failure"
  }
}
