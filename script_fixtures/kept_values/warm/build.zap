pub struct Warm.Builder {
  pub fn manifest(env :: Zap.Env) -> Zap.Manifest {
    case env.target {
      :warm ->
        %Zap.Manifest{
          name: "warm",
          version: "0.1.0",
          kind: :bin,
          root: &Warm.main/1,
          paths: ["lib/**/*.zap"]
        }
      _ ->
        panic("Unknown target")
    }
  }
}
