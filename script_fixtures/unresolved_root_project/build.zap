## Build manifest whose executable root names no function.
##
## `run_compile_failure_report_acceptance.sh` copies this project to a
## private directory and runs `zap build unresolved_root` there. The root
## `UnresolvedRoot.mian/1` is a typo for `main/1`: the build must name the
## root and the file that declared it, then exit 1 with nothing more, never
## a Zig error-return trace from the CLI.
pub struct UnresolvedRoot.Builder {
  pub fn manifest(env :: Zap.Env) -> Zap.Manifest {
    case env.target {
      :unresolved_root ->
        %Zap.Manifest{
          name: "unresolved_root",
          version: "0.1.0",
          kind: :bin,
          root: &UnresolvedRoot.mian/1,
          paths: ["lib/**/*.zap"]
        }
      _ ->
        panic("Unknown target")
    }
  }
}
