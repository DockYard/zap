## The vtable helpers that build a `zap_runtime.ProtocolBox` value build it
## as that type. An anonymous struct literal has its own struct type, which
## does not coerce to `ProtocolBox` (the CD-16 rule), so a helper returning
## one failed to build:
##   * `clone`, which `share` calls when the memory model reclaims each value
##     individually: reached by a second owner of a boxed value;
##   * the adapter of a consuming-receiver method returning its receiver's
##     protocol, which re-wraps the receiver's own cell.

@doc = """
  A bare protocol whose boxed values `ProtocolBoxValueInitTest` shares.
  """

pub protocol ProtocolBoxValueInitLabel {
  fn display_label(labeled) -> String
}

@doc = """
  A value `ProtocolBoxValueInitLabel` labels.
  """

pub struct ProtocolBoxValueInitBadge {
  name :: String
}

pub impl ProtocolBoxValueInitLabel for ProtocolBoxValueInitBadge {
  pub fn display_label(badge :: ProtocolBoxValueInitBadge) -> String {
    badge.name
  }
}

@doc = """
  A parametric protocol with a consuming receiver whose method returns the
  protocol: the next state reuses the receiver's cell.
  """

pub protocol ProtocolBoxValueInitTicker(value) {
  fn advance(ticker :: unique ProtocolBoxValueInitTicker(value)) -> ProtocolBoxValueInitTicker(value)
  fn reading(ticker :: ProtocolBoxValueInitTicker(value)) -> value
}

@doc = """
  A countdown `ProtocolBoxValueInitTicker(i64)` advances.
  """

pub struct ProtocolBoxValueInitCountdown {
  remaining :: i64
}

pub impl ProtocolBoxValueInitTicker(i64) for ProtocolBoxValueInitCountdown {
  pub fn advance(countdown :: unique ProtocolBoxValueInitCountdown) -> ProtocolBoxValueInitCountdown {
    %ProtocolBoxValueInitCountdown{remaining: countdown.remaining - 1}
  }

  pub fn reading(countdown :: ProtocolBoxValueInitCountdown) -> i64 {
    countdown.remaining
  }
}

pub struct ProtocolBoxValueInitTest {
  use Zest.Case

  fn label_twice(labeled :: ProtocolBoxValueInitLabel) -> String {
    second_owner = labeled
    ProtocolBoxValueInitLabel.display_label(second_owner) <> ProtocolBoxValueInitLabel.display_label(labeled)
  }

  fn advanced_reading(ticker :: unique ProtocolBoxValueInitTicker(i64)) -> i64 {
    ProtocolBoxValueInitTicker.reading(ProtocolBoxValueInitTicker.advance(ticker))
  }

  describe("a vtable helper builds a ProtocolBox value as the runtime box type") {
    test("a second owner of a boxed value shares it through clone") {
      assert(label_twice(%ProtocolBoxValueInitBadge{name: "ab"}) == "abab")
    }

    test("a consuming receiver's returned state reuses its cell") {
      assert(advanced_reading(%ProtocolBoxValueInitCountdown{remaining: 3}) == 2)
    }
  }
}
