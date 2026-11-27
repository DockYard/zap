## Build manifest for the manifest-mode optimize-mode probe (CD-21).
##
## `run_optimize_propagation_acceptance.sh` copies this project to a
## private directory and runs `zap run optimize_probe -Doptimize=<mode>`
## there, asserting that the requested mode reaches the emitted program
## (see `lib/optimize_probe.zap` for the discriminator).
pub struct OptimizeProbe.Builder {
  pub fn manifest(env :: Zap.Env) -> Zap.Manifest {
    case env.target {
      :optimize_probe ->
        %Zap.Manifest{
          name: "optimize_probe",
          version: "0.1.0",
          kind: :bin,
          root: &OptimizeProbe.main/1,
          paths: ["lib/**/*.zap"]
        }
      _ ->
        panic("Unknown target")
    }
  }
}
