@doc = """
  A memory manager that prints a label when a heap begins.

  Its backend is `src/spawned_manager/labelled/manager.zig`.
  """

pub struct SpawnedManager.Labelled {
}

pub impl Memory.Manager for SpawnedManager.Labelled {}
