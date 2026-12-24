## Build manifest of a project with a memory manager of its own, for
## `run_cached_program_inputs_acceptance.sh`.
##
## A process runs under that manager, and the manager prints a label that its
## backend was compiled from. So a program that no longer fits the backend
## shows itself.
pub struct SpawnedManager.Builder {
  pub fn manifest(env :: Zap.Env) -> Zap.Manifest {
    case env.target {
      :spawned_manager ->
        %Zap.Manifest{
          name: "spawned_manager",
          version: "0.1.0",
          kind: :bin,
          root: &SpawnedManager.main/1,
          paths: ["lib/**/*.zap"],
          runtime_concurrency: true
        }
      _ ->
        panic("Unknown target")
    }
  }
}
