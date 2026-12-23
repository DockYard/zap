## Build manifest for the P0-09 S5 daemon-incremental admission cell.
##
## `script_fixtures/run_gc_root_proof.sh` copies this project to a private
## directory, builds it once (warming the manifest daemon), then edits
## `lib/gc_daemon_proof.zap` so its spawn site selects `Memory.GC` and builds
## again through the warm daemon: the traced selection must be rejected at
## the spawn site exactly as a clean build rejects it. Reverting the edit must
## build again.
pub struct GcDaemonProof.Builder {
  pub fn manifest(env :: Zap.Env) -> Zap.Manifest {
    case env.target {
      :gc_daemon_proof ->
        %Zap.Manifest{
          name: "gc_daemon_proof",
          version: "0.1.0",
          kind: :bin,
          root: &GcDaemonProof.main/1,
          paths: ["lib/**/*.zap"],
          memory: Memory.ARC,
          runtime_concurrency: true
        }
      _ ->
        panic("Unknown target: use :gc_daemon_proof")
    }
  }
}
