## CD-16: every protocol vtable instance carries the runtime's typed box
## header. A boxed protocol value reaches its impl through the instance
## constant `<Protocol>VTable_for_<Target>`, whose `__box_header__` field
## must be built as the runtime header type itself. These cases box a user
## protocol value and an error value and dispatch through the vtable; no
## case raises, so the vtable instance is the only thing they depend on.

@doc = """
  A user protocol dispatched through a boxed value in
  `ProtocolBoxHeaderTest`.
  """

pub protocol ProtocolBoxHeaderLabel {
  fn display_label(labeled) -> String
}

@doc = """
  A value an impl of `ProtocolBoxHeaderLabel` labels.
  """

pub struct ProtocolBoxHeaderBadge {
  name :: String
}

pub impl ProtocolBoxHeaderLabel for ProtocolBoxHeaderBadge {
  pub fn display_label(badge :: ProtocolBoxHeaderBadge) -> String {
    badge.name
  }
}

@doc = """
  An error value boxed as `Error` in `ProtocolBoxHeaderTest`.
  """

@code Z7410
pub error ProtocolBoxHeaderFault {
  message :: String = "header fault"
}

pub struct ProtocolBoxHeaderTest {
  use Zest.Case

  fn label_of(labeled :: ProtocolBoxHeaderLabel) -> String {
    ProtocolBoxHeaderLabel.display_label(labeled)
  }

  fn message_of(failure :: Error) -> String {
    Error.message(failure)
  }

  describe("a boxed protocol value dispatches through its vtable instance") {
    test("a user protocol box calls the impl's method") {
      assert(label_of(%ProtocolBoxHeaderBadge{name: "gold"}) == "gold")
    }

    test("an error box calls the error's message") {
      assert(message_of(%ProtocolBoxHeaderFault{}) == "header fault")
    }
  }
}
