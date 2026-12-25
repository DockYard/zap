## Build manifest of a project with three editions, for
## `run_cached_program_inputs_acceptance.sh`.
##
## `manifest/1` asks other functions which edition to build: one of its own
## struct, and one of a struct in the library. The program prints its edition,
## so a stored manifest that no longer fits these functions shows itself.
pub struct EditionsProject.Builder {
  pub fn manifest(env :: Zap.Env) -> Zap.Manifest {
    case env.target {
      :editions ->
        %Zap.Manifest{
          name: "editions",
          version: "0.1.0",
          kind: :bin,
          root: case EditionsProject.Builder.edition() {
            "trial" -> &EditionsProject.trial/1
            "student" -> &EditionsProject.student/1
            _ -> &EditionsProject.main/1
          },
          paths: ["lib/**/*.zap"]
        }
      _ ->
        panic("Unknown target")
    }
  }

  pub fn edition() -> String {
    case System.get_build_opt("edition") {
      "trial" -> "trial"
      "full" -> "full"
      _ -> Editions.current()
    }
  }
}
