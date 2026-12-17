# Troubleshooting


Failures met while setting up the cluster, with causes and fixes:

- **"GPU requested, but no NVIDIA GPU was found"**: you're on a node without a GPU (e.g. the login node).
  Move to a GPU allocation (`srun ... --gres=gpu:1`) or set `arch = :cpu`. Nothing was changed.
- **"CUDA is not functional"** (or "CUDA.jl could not find an appropriate CUDA runtime"): CUDA's runtime
  package was compiled on a node without a driver (the login node) and recorded "no runtime". Pin the
  runtime version on the GPU node as `check_gpu.jl` instructs. Avoid it by never precompiling on the login
  node; install there with `JULIA_PKG_PRECOMPILE_AUTO=0 julia --project -e 'using Pkg; Pkg.instantiate()'`.
- **"Out of GPU memory" while creating a context** (stack trace through `cuDevicePrimaryCtxRetain`), even
  for a tiny model: the GPU is in use by another process, or your shell has no GPU allocated. Check
  `echo $SLURM_JOB_GPUS $CUDA_VISIBLE_DEVICES` (empty means no allocation), `nvidia-smi` and
  `ps -u $USER -f | grep julia` (leftover sessions). Start a fresh `srun ... --gres=gpu:1`.
- **LLVM "out of memory" or `ProcessSignaled(9)` while precompiling**: the precompile needs about 6 GB;
  login nodes usually allow less, and a multi-target `JULIA_CPU_TARGET` multiplies the need. Use
  `sbatch -p ceoas precompile_job.sh` (32 GB; `-p ceoas-arm` for aarch64) and, on x86_64, the single target
  `JULIA_CPU_TARGET="haswell,-rdrnd"` (aarch64 uses the native target).
- **NaN in P3 ice number above 23 km after ~15 min (or later), preceded by a growing top-cell temperature
  spread and max `Kᵘ` at the cap at 27.5 km** (`debug_nan = true`): the Float32 instability from a
  Float32 pressure solve. Keep the default `pressure_solver_type = Float64` (check that the run's copy
  doesn't set Float32). See [Changes to Breeze defaults](../notes/breeze_defaults.md), 3.
- **CUDA out of memory during a full-size run** (not at context creation): the GPU is too small for the full
  domain (≈ 15 GiB in the default mixed precision, ≈ 30 GiB all-Float64). Request a larger GPU type, or
  reduce `Nx`, `Ny` in the driver.
- **Wrong Julia, depot or CPU target in a login or interactive shell** (`julia --version` says 1.10, or `JULIA_DEPOT_PATH`
  or `JULIA_CPU_TARGET` is not what `helpers/arch_env.sh` sets): `source helpers/arch_env.sh` (it belongs in
  `~/.bashrc`). Work done in such a shell compiles for the wrong version or target. It writes extra cache
  entries that the jobs do not use, so they recompile at startup, but it does not corrupt the correct ones.
- **"Precompiling MonsoonConvection" appears on every run**: `JULIA_CPU_TARGET` and `JULIA_DEPOT_PATH` must be
  identical at precompile time and run time. Source `helpers/arch_env.sh` in every shell (the batch scripts do),
  and make sure nothing edits `MonsoonConvection/src`.
- **Leftover `[MonsoonConvection] precompile_gpu` in `LocalPreferences.toml`**: from an earlier version;
  nothing reads it now. Delete that section, and keep the `CUDA_Runtime_jll` entry.

