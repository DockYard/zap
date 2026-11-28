@doc = """
The P1-PROG-03a relocation-domain proof program: the case dispatcher (shared
bodies and child processes live in `RelocationProof.Support`).

Each case is its own struct under `lib/relocation_proof/` with a `run/0`;
`main/1` runs the case named by the first command-line argument (`s1`, `s2`,
`s3`, `s4`, `s5_legacy`, `s5_arc`, `s6`, `s7`). The manifest is `Memory.ARC` (the
first-party PageBlock relocation domain); the cases spawn children under
`Custom.ForeignRc` (a refcounted manager with its own block format and its
own relocation domain) and `Custom.LegacyRc` (the same, attesting no domain),
and `send_move` large flat lists between them.

A region may only relocate within one relocation domain; every other
`send_move` must deliver an identical copy. `s6` instead sends a Blob to a
`[i64]` receive, and `s7` an 8-byte Blob to a raw `u64` receive; both expect
the located wrong-kind fault at the receive line. Each program prints one result
line (`S<n> ...`) with the data verdict and the `region_move_send_count`
delta, and the fixture managers print their cumulative sentinel counters at
every context teardown.
"""

pub struct RelocationProof {
  @doc = """
    Run the proof case named by the first command-line argument and return its
    exit status.
    """

  pub fn main(_args :: [String]) -> u8 {
    RelocationProof.run_case(System.arg_at(0))
  }

  @doc = """
    Run the proof case named `case_name`; an unknown name exits with status 2.
    """

  pub fn run_case("s1") -> u8 {
    RelocationProof.ArcToForeign.run()
  }

  pub fn run_case("s2") -> u8 {
    RelocationProof.ForeignToArc.run()
  }

  pub fn run_case("s3") -> u8 {
    RelocationProof.ForeignToForeign.run()
  }

  pub fn run_case("s4") -> u8 {
    RelocationProof.ForeignOrphan.run()
  }

  pub fn run_case("s5_legacy") -> u8 {
    RelocationProof.LegacyToLegacy.run()
  }

  pub fn run_case("s5_arc") -> u8 {
    RelocationProof.ArcToLegacy.run()
  }

  pub fn run_case("s6") -> u8 {
    RelocationProof.WrongKindReceive.run()
  }

  pub fn run_case("s7") -> u8 {
    RelocationProof.RawReceiveFlight.run()
  }

  pub fn run_case(case_name :: String) -> u8 {
    IO.puts("unknown relocation proof case: " <> case_name)
    2
  }
}
