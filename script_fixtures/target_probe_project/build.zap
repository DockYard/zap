## Build manifest of a program that asks for its target, for
## `run_manifest_daemon_identity_acceptance.sh`.
##
## The name of a manifest target says nothing about what the program is
## compiled for. That is this machine, unless `-Dtarget=` or the manifest's
## `target:` names something else, as it does here for `:for_musl`.
pub struct TargetProbe.Builder {
  pub fn manifest(env :: Zap.Env) -> Zap.Manifest {
    %Zap.Manifest{
      name: "target_probe",
      version: "0.1.0",
      kind: :bin,
      target: case env.target {
        :for_musl -> :"aarch64-linux-musl"
        _ -> :native
      },
      root: &TargetProbe.main/1,
      paths: ["lib/**/*.zap"]
    }
  }
}
