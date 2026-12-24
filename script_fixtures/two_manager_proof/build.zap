## Build manifest for the two-manager proof (`script_fixtures/
## run_two_manager_proof.sh`). The script adds `Custom.BulkArena` from
## `custom_manager_proof` to a copy of this project and selects the manifest's
## manager with `-Dmemory=`.
pub struct TwoManagerProof.Builder {
  pub fn manifest(env :: Zap.Env) -> Zap.Manifest {
    case env.target {
      :witness_child ->
        %Zap.Manifest{
          name: "witness_child",
          version: "0.1.0",
          kind: :bin,
          root: &TwoManagerProof.witness_child/1,
          paths: ["lib/**/*.zap"]
        }
      :first_party_children ->
        %Zap.Manifest{
          name: "first_party_children",
          version: "0.1.0",
          kind: :bin,
          root: &TwoManagerProof.first_party_children/1,
          paths: ["lib/**/*.zap"]
        }
      :splitting_child ->
        %Zap.Manifest{
          name: "splitting_child",
          version: "0.1.0",
          kind: :bin,
          root: &TwoManagerProof.splitting_child/1,
          paths: ["lib/**/*.zap"]
        }
      _ ->
        panic("Unknown target: use 'witness_child', 'splitting_child' or 'first_party_children'")
    }
  }
}
