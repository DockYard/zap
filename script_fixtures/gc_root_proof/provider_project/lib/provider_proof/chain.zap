@doc = """
  A chain of heap-allocated nodes, so that a program which builds one
  allocates from the memory manager under test.
  """

pub struct ProviderProof.Chain {
  value :: i64
  next :: ProviderProof.Chain | nil

  @doc = """
    Builds the chain 1, 2, 3, 4 and returns its sum.
    """

  pub fn sum_of_four() -> i64 {
    last = %ProviderProof.Chain{value: 4, next: nil}
    third = %ProviderProof.Chain{value: 3, next: last}
    second = %ProviderProof.Chain{value: 2, next: third}
    ProviderProof.Chain.sum(%ProviderProof.Chain{value: 1, next: second})
  }

  @doc = """
    Adds up the values of a chain.
    """

  pub fn sum(nil) -> i64 {
    0 :: i64
  }

  pub fn sum(chain :: ProviderProof.Chain) -> i64 {
    chain.value + ProviderProof.Chain.sum(chain.next)
  }
}
