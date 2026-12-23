## Build manifest for the root-provider proof (P0-09 CP3).
##
## `Custom.ProviderProbe` is a memory manager that asks the runtime's root
## provider for its roots at every allocation and checks them, as a tracing
## collector would. `script_fixtures/run_gc_root_proof.sh` copies this project
## to a private directory and builds:
##
##   :provider_processes  concurrency on. The root process runs under
##                        `Memory.ARC` and spawns children under the probe.
##   :provider_image      concurrency off. The probe owns the image heap.
pub struct ProviderProof.Builder {
  pub fn manifest(env :: Zap.Env) -> Zap.Manifest {
    case env.target {
      :provider_processes ->
        %Zap.Manifest{
          name: "provider_processes",
          version: "0.1.0",
          kind: :bin,
          root: &ProviderProof.Processes.main/1,
          paths: ["lib/**/*.zap"],
          memory: Memory.ARC,
          runtime_concurrency: true
        }
      :provider_image ->
        %Zap.Manifest{
          name: "provider_image",
          version: "0.1.0",
          kind: :bin,
          root: &ProviderProof.Image.main/1,
          paths: ["lib/custom/*.zap", "lib/provider_proof/chain.zap", "lib/provider_proof/image.zap"],
          memory: Custom.ProviderProbe,
          runtime_concurrency: false
        }
      _ ->
        panic("Unknown target: use :provider_processes or :provider_image")
    }
  }
}
