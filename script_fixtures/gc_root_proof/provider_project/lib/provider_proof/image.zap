@doc = """
  The image half of the root-provider proof: with concurrency off, the probe
  owns the image heap and the main thread allocates from it.
  """

pub struct ProviderProof.Image {
  @doc = """
    Allocates a chain and prints its sum.
    """

  pub fn main(_args :: [String]) -> u8 {
    IO.puts("image sum=" <> Integer.to_string(ProviderProof.Chain.sum_of_four()))
    0
  }
}
