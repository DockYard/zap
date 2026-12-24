## Build manifest of the project for `run_cached_program_inputs_acceptance.sh`.
##
## The program prints one line for each kind of input that it was compiled
## from, so a cached program that no longer fits its inputs shows itself. The
## manifest has inputs of its own: it reads an environment variable, and one
## of its sources comes from a path dependency.
pub struct CachedInputs.Builder {
  pub fn manifest(env :: Zap.Env) -> Zap.Manifest {
    case env.target {
      :cached_inputs ->
        %Zap.Manifest{
          name: "cached_inputs",
          version: "0.1.0",
          kind: :bin,
          root: case System.get_env("CACHED_INPUTS_ENTRY") {
            "short" -> &CachedInputs.short/1
            _ -> &CachedInputs.main/1
          },
          paths: ["lib/**/*.zap"],
          deps: [%Zap.Dep{name: "neighbor", path: "dep"}]
        }
      _ ->
        panic("Unknown target")
    }
  }
}
