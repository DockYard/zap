@doc = """
  Two targets whose programs have the same name.
  """

pub struct TwinTargets.Builder {
  @doc = """
    Returns the manifest of a target.
    """

  pub fn manifest(env :: Zap.Env) -> Zap.Manifest {
    case env.target {
      :one ->
        %Zap.Manifest{name: "twin", version: "0.1.0", kind: :bin, root: &TwinTargets.one/1, paths: ["lib/**/*.zap"]}
      :two ->
        %Zap.Manifest{name: "twin", version: "0.1.0", kind: :bin, root: &TwinTargets.two/1, paths: ["lib/**/*.zap"]}
      _ ->
        panic("Unknown target")
    }
  }
}
