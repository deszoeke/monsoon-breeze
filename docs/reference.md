# Reference


## Files

| File | Purpose |
|---|---|
| `monsoon_convection.jl` | Experiment driver: sounding, initial conditions, grid size, run settings. Edit freely. |
| `MonsoonConvection/` | Local package with the model setup, output and restart logic. Precompiled. |
| `setup_precompile.jl` | Precompiles `MonsoonConvection` (CPU warm-up run) and checks that it loads. Same on every machine. |
| `instantiate_job.sh` | Slurm batch job that downloads the pinned packages (`Pkg.instantiate`) into the depot of the node's architecture; run once per architecture (`-p ceoas-arm` for aarch64). |
| `precompile_job.sh` | Slurm batch job that runs `setup_precompile.jl` on a compute node with enough memory; no GPU needed, but name a partition of the architecture to compile for (`-p ceoas` x86_64, `-p ceoas-arm` aarch64). |
| `check_gpu.jl` | Staged check that a GPU node can run the model; `--smoke_test` adds a 10-min run, `--cpu` tests the script without a GPU. |
| `monsoon_job.sh` | Slurm batch script for GPU runs: `sbatch -p <partition> --gres=<gpu> monsoon_job.sh <run directory>`. |
| `helpers/` | `preflight.jl` (flags and the GPU check, before any package loads), `pressure_solver_precision.jl` (run-time override giving the pressure solve its own precision; a stopgap until Breeze offers this), `arch_env.sh`, soundings and graph helpers. |
| `Project.toml` | Julia environment. Package versions are bounded by the compat entries in `MonsoonConvection/Project.toml`; each machine keeps its own untracked `Manifest.toml`. |
| `LocalPreferences.toml` | Per-machine settings, e.g. the pinned CUDA runtime version on the cluster (git-ignored). |
| `run/` | Run directories for output and checkpoints (git-ignored except each run's driver copy). |
| `plots/` | Readers, diagnostics and notebooks for the output (CairoMakie, PythonPlot). |
| `notes/`, `issues/` | Status, design notes, Breeze issues and the flux-diagnostics PR guide. |
| `cm1/` | Original CM1 namelist, sounding and log. |

## Model domain and resources

| | Full run | `small_test = true` |
|---|---|---|
| Columns (Nx × Ny) | 1024 × 512 | 32 × 16 |
| Horizontal extent | 512 km × 256 km, Δx = Δy = 500 m | 16 km × 8 km |
| Vertical | 58 levels to 28 km: Δz = 50 m at the surface, stretching linearly to 500 m at 5 km, 500 m to 18 km, then stretching to ~1 km at the lid | same |
| Grid cells | 30.4 million | 29,696 |
| Boundaries | periodic in x and y; rigid lid with a sponge above 20 km | same |
| Rotation | f-plane, f = 2.53 × 10⁻⁵ s⁻¹ (10°N) | same |
| Simulated time | `stop_time` | 1 h |
| Time step | adaptive, CFL 0.7, at most 15 s (≈ 8 s in the 1 h tests, before deep convection) | same |
| Time steps | roughly 25,000–45,000 | ≈ 570 |

**Memory** (estimates from `Base.summarysize` at 32×16 and 64×64, extrapolated linearly; check with
`nvidia-smi` in the first GPU run). The model plus simulation state is about 111 3D arrays, about 444 bytes
per grid cell including halos in Float32 (the GPU default), twice that in Float64:

| Configuration | Model state |
|---|---|
| Full run, Float32 model + Float64 pressure solve (GPU default) | **≈ 15 GiB**, plus a few GB of Float64 pressure-solve arrays |
| Full run, all Float64 | ≈ 30 GiB |
| `small_test`, Float32 (measured) | ≈ 54 MiB |

Allow headroom for the CUDA context and temporary arrays: the full domain needs a GPU with **at least
24 GB** in the default mixed precision, or 48 GB all-Float64; the A100 80 GB is comfortable either way.
Host memory needs are modest (output is copied to the host, ≈ 2 GB per 3D snapshot; 32–64 GB is ample).

**Disk** (estimates for the full run, per experiment):

| File | Size |
|---|---|
| `_fields.nc`: 14 variables × 30.4 M cells × 4 B per daily snapshot, 5 snapshots | ≈ 2 GB each, ≈ 10 GB total |
| `_surface.nc`: hourly, about 96 snapshots | ≈ 3 GB (more with the surface-flux and sedimentation variables) |
| `_profiles.nc` | < 10 MB (more with the flux profiles) |
| Checkpoint (JLD2, only the latest kept) | a few GB |

**Wall-clock time.** GPU throughput on the full domain is about 0.67 s per step in the default mixed
precision on an A100, 1.3 s all-Float64 (see [Changes to Breeze defaults](../notes/breeze_defaults.md), 3).
On a laptop CPU the small test runs at about 0.27 s per step. Time a short full-size GPU run first
(step 4 of the HPC setup) to choose the job's `--time`.

## Changes to Breeze defaults

`MonsoonConvection` departs from Breeze's defaults or usual practice in the places below. Keep them in mind when
interpreting results or comparing with other Breeze runs. The reasons, evidence and effects are in
**[`notes/breeze_defaults.md`](../notes/breeze_defaults.md)**.

1. **TKE closure diffusivities capped at 100 m² s⁻¹** (safeguard; changes the physics only where K would
   exceed the cap). `maximum_diffusivity` in `build_model`; `Inf` restores Breeze's default.
2. **Microphysics built on the target architecture** (bug workaround, no physics change; Breeze #1051, fixed on main
   by #1076). The default microphysics is the mixed-phase one-moment scheme, not P3 (`microphysics = :p3`).
   The vertical grid above 18 km (`Δz_top`) is also in the driver.
3. **Float64 pressure solve** (`pressure_solver_type`, default `Float64`): a Float32 solve is unstable on the full
   512 × 256 km domain. On GPU the rest of the model runs in Float32 (about 2× faster than all-Float64); on CPU
   everything is Float64.
4. **Bounded (positivity-preserving) WENO** for every advected scalar (`bounded_advection`), so that
   moisture, hydrometeors and numbers cannot go negative (negative values can make P3 return NaN).
5. **Fall speeds in the time-step limit** (`sedimentation_cfl`): Breeze's time-step wizard ignores hydrometeor fall
   speeds, which exceed the CFL limit in the 50 m lowest cell.

## Glossary

- **Precompilation**: Julia compiles a package ahead of time and stores the result (a *package image*) in the
  depot, so later sessions load compiled code.
- **Warm-up run**: a short model run executed *during* precompilation so that the code it exercises is
  compiled and cached; it is about which code gets cached, not about hardware.
- **Compile cache / depot**: where precompiled packages live (`~/.julia` by default; `JULIA_DEPOT_PATH` to
  change). Caches are specific to the Julia version, package versions, CPU type and preferences.
- **Preference** (`LocalPreferences.toml`): a per-machine setting read at compile time, e.g. CUDA's pinned
  runtime version.
- **CUDA context**: the per-process state CUDA creates on the GPU at the first GPU operation; creating it
  fails if the GPU is busy or not allocated to you.
- **Checkpoint**: a file with the full model state, used to restart a run.
