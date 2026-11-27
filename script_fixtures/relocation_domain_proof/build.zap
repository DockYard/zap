## Build manifest for the P1-PROG-03a relocation-domain proof.
##
## The program runs under the `Memory.ARC` manifest (the PageBlock relocation
## domain) and spawns processes under the two fixture managers this package
## ships: `Custom.ForeignRc` (REFCOUNT_V1 v1.2, its own block format, its own
## RLOC domain) and `Custom.LegacyRc` (the same, with no RLOC attestation).
## One binary holds every case; `script_fixtures/run_relocation_domain_proof.sh`
## runs it once per case (`relocation_proof s1`, ...) and asserts the post-fix
## contract.
pub struct RelocationProof.Builder {
  pub fn manifest(env :: Zap.Env) -> Zap.Manifest {
    case env.target {
      :proof ->
        %Zap.Manifest{
          name: "relocation_proof",
          version: "0.1.0",
          kind: :bin,
          root: &RelocationProof.main/1,
          paths: ["lib/**/*.zap"],
          memory: Memory.ARC,
          runtime_concurrency: true
        }
      _ ->
        panic("Unknown target: use :proof")
    }
  }
}
