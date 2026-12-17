# Setup and compiling

## Setup on a laptop (CPU)

Tested with Julia 1.13.1 on an Apple M3 and on x86 (WSL). The Quick start commands are the whole
setup. `setup_precompile.jl` takes about 2.5 min the first time and seconds when nothing changed. The
first run of a fresh install also downloads the radiation and microphysics lookup tables, once per
Julia depot. To test a restart, run the small test, then set `restart = true` and `stop_time = 1.5hour`
in the copy and run it again.

## Setup on a GPU cluster (CUDA, Slurm)

Commands assume the repository is cloned to `/ceoas/deszoeks/projects/monsoon-breeze` and runs go in a scratch
directory. Replace paths as needed. Use Julia 1.13.x on every machine (juliaup).

**1. Inspect the partition (once).** GPU request syntax, types and limits differ between clusters:

```sh
sinfo -p ceoas-gpu -o "%P %a %l %D %c %m %G"   # time limit, nodes, CPUs, memory, GPUs (GRES)
scontrol show partition ceoas-gpu               # defaults and limits
srun -p ceoas-gpu --gres=gpu:1 -t 0:05:00 nvidia-smi --query-gpu=name,memory.total,driver_version --format=csv
srun -p ceoas-gpu --gres=gpu:1 -t 0:05:00 curl -sI https://github.com | head -1   # internet on compute nodes?
```

- Use a GPU with at least 24 GB (see [domain and resources](reference.md#model-domain-and-resources)). If the
  partition mixes GPU types, request one, e.g. `--gres=gpu:a100:1` (`%G` in `sinfo` lists the names).
  Some clusters use `--gpus=1`.
- **No internet on compute nodes?** The lookup tables and the CUDA runtime download on first use.
  Trigger them once from a node that has internet, in that architecture's environment (step 2): `Pkg.instantiate()`,
  then `julia --project -e 'using CUDA'` after pinning the CUDA runtime (step 3).

**2. Environment and Julia depot (once per architecture, in this order).** The home directory is shared by the
x86_64 and aarch64 nodes, but Julia, its depot and compiled code are per architecture.
[`helpers/arch_env.sh`](../helpers/arch_env.sh) sets them from `uname -m`: juliaup's Julia 1.13 (not the system
1.10), the depot (`~/.julia` on x86_64, `~/.julia-aarch64` on aarch64), `JULIA_CPU_TARGET` (`haswell,-rdrnd` on
x86_64 so that one cache serves every node; unset, i.e. native, on aarch64) and that architecture's Slurm
commands. The batch scripts source it themselves; your shells must too, **before** any `julia` command:

```sh
git clone git@github.com:deszoeke/monsoon-breeze.git /ceoas/deszoeks/projects/monsoon-breeze && cd /ceoas/deszoeks/projects/monsoon-breeze
echo 'source /ceoas/deszoeks/projects/monsoon-breeze/helpers/arch_env.sh' >> ~/.bashrc     # new shells, once
source helpers/arch_env.sh                                            # this shell
julia --version; echo "$JULIA_DEPOT_PATH  ${JULIA_CPU_TARGET:-native}  $(uname -m)"   # check: 1.13.x and the right depot
# download the pinned package versions; skip Pkg's automatic precompile, which would also
# compile CUDA.jl (that can fail on a login node without a GPU driver)
JULIA_PKG_PRECOMPILE_AUTO=0 julia --project -e 'using Pkg; Pkg.instantiate()'
```

Run the instantiate **once on each architecture you will use** (x86_64: the login node, as above; one run covers
`ceoas`, `ceoas-gpu` and the login node, which share `~/.julia`). **aarch64 needs its own run on an `ceoas-arm`
node** (the packages go into `~/.julia-aarch64`; the login node cannot fill it):

```sh
sbatch -p ceoas-arm instantiate_job.sh      # needs internet on the node (check with the `curl` line in step 1)
tail -f slurm-instantiate-<jobid>.out       # ends with "Instantiate done", or the error; squeue -u $USER shows it
```
Do **not** export `JULIA_DEPOT_PATH` or `JULIA_CPU_TARGET` yourself: the shared `~/.bashrc` would apply them to
both architectures (`haswell` is not a valid target on aarch64). A job that sees a different
`JULIA_CPU_TARGET` than the one a cache was built with rejects it and recompiles at startup. Without a tracked
manifest, `Pkg.instantiate` resolves one from the compat bounds. Avoid multi-target `JULIA_CPU_TARGET` strings:
they multiply the memory needed to precompile (five targets ran out of memory even on the login node).

**3. Precompile and check a GPU node.** All compiling happens on a compute node, which has the NVIDIA
driver and enough memory (the precompile needs about 6 GB, more than the login node allows):

```sh
sbatch -p ceoas precompile_job.sh       # x86_64 (for the A100 nodes)
sbatch -p ceoas-arm precompile_job.sh   # aarch64 (for the GH200 nodes)
```

No GPU is needed (32 GB, ≈ 5 min; log in `slurm-precompile-<jobid>.out`), but name a partition of the
architecture you are compiling for: x86_64 and aarch64 have separate Julia depots and caches
(`helpers/arch_env.sh` picks them from the node the job lands on), so run it once per architecture.

The log ends with `Load check: ok`. Then check the GPU interactively:

```sh
srun -p ceoas-gpu --gres=gpu:1 --cpus-per-task=4 --mem=32G --time=1:00:00 --pty bash -l   # or -p ceoas-arm --gres=gpu:gh200_480gb:1
cd /ceoas/deszoeks/projects/monsoon-breeze && source helpers/arch_env.sh   # the interactive shell needs it too (julia --version: 1.13.x)
nvidia-smi                                  # your GPU: ~0 MiB used, no other processes
julia --project check_gpu.jl                # CUDA, GPU context, model compiles and steps on the GPU
julia --project check_gpu.jl --smoke_test   # once before production: adds a 10-min end-to-end run
```

`check_gpu.jl` prints PASS/FAIL per stage and stops at the first failure with the real error. If
stage 1 says "CUDA is not functional", pin the CUDA runtime to the driver's version (stored in the
per-machine, git-ignored `LocalPreferences.toml`):

```sh
julia --project -e 'using CUDA; CUDA.set_runtime_version!(v"12.8")'   # version from nvidia-smi
```

For stage 2 ("GPU busy or not allocated to you") see [Troubleshooting](troubleshooting.md). Rerun
the precompile (for each architecture) and `check_gpu.jl` after every `git pull` that changes `MonsoonConvection/src`,
and after package updates.

**4. Measure throughput (optional).** Run the full domain for one simulated hour in an interactive GPU session:

```sh
mkdir -p run/gpu_1h && cp monsoon_convection.jl run/gpu_1h/   # set stop_time = 1hour in the copy
cd run/gpu_1h && julia --project=../.. monsoon_convection.jl 2>&1 | tee gpu_1h.log
```

Watch memory with `nvidia-smi` in a second shell. The progress lines show wall time per 100 steps;
multiply by the expected number of steps (25,000–45,000) to estimate the full run.

**5. Production runs (batch).** Make the run directory with its copy of the driver, edit the copy's
settings, then submit [`monsoon_job.sh`](../monsoon_job.sh) from the **repository directory** on the
**login node**. It takes only the run directory; the partition and GPU go on the `sbatch` line (its
header lists the partitions and working `sbatch` and `srun` lines):

```sh
cd /ceoas/deszoeks/projects/monsoon-breeze
mkdir -p run/exp && cp monsoon_convection.jl run/exp/          # edit run/exp/monsoon_convection.jl
sbatch -p ceoas-arm --gres=gpu:gh200_480gb:1 monsoon_job.sh run/exp   # GH200 (aarch64), 96 GB GPU
sbatch -p ceoas-gpu --gres=gpu:a100:1 monsoon_job.sh run/exp          # A100 (x86_64), 80 GB
# continue: set restart = true in run/exp/monsoon_convection.jl, then submit again
```

The script requests 2 CPUs, 32 GB and 2 h (for long runs pass `--time`, e.g. `sbatch --time=48:00:00 ...`),
sources [`helpers/arch_env.sh`](../helpers/arch_env.sh) (juliaup's Julia 1.13 rather than the system 1.10,
that architecture's depot, `JULIA_CPU_TARGET` and Slurm commands; add it to `~/.bashrc` so interactive
shells match), stops at once if the allocated GPU has less than 40 GB free, and writes the log to
`<run directory>/slurm-<jobid>.out` (node, GPU, Julia version and the copy's settings, ending with
"Reached stop time …" or "Wall-time limit reached …").

- **Avoid `ceoas-arm-lowprio`.** A preempted job is requeued and reruns the copy as it is, from
  t = 0 unless `restart = true` is already set there.
- **Chained continuations** (`sbatch --dependency=afterok:$jid ...`) read the copy when they
  start, so set `restart = true` before the first job finishes.
- **The run stops 10 min before the job's time limit** and writes a checkpoint. Startup (compiling
  the GPU code, a few minutes) is inside the job's time.
- **Submit from the login node,** not from inside an interactive `srun` session, whose Slurm
  settings the job would inherit.

## Compiling

Julia compiles code the first time it runs; for this model that cost about 2.5 min before the first
time step. The setup:

- **Precompiled package, CPU warm-up.** All model and simulation setup lives in the package
  `MonsoonConvection`. During precompilation it runs a short warm-up on CPU (a 32×16×65 model: 3 steps,
  output, a checkpoint, a restart), so a CPU test starts in about 25 s instead of 154 s.
  `setup_precompile.jl` is the same on every machine.
- **GPU code compiles at startup.** There is deliberately no GPU precompile (an earlier version failed in
  hard-to-see ways and could not be tested without a GPU). A few minutes of compiling costs under 0.5% of
  a 47 h job. `check_gpu.jl` builds the model on the GPU and takes steps, reporting PASS/FAIL per stage.
- **Experiments are values, not code.** Compiled code depends on the *types* of the inputs, not their
  *values*: the sounding is plain vectors (`Sounding`), the geostrophic wind a precomputed field. Changing
  the sounding, initial conditions, grid size or parameters reuses the cache.
- **Hardware is requested, never auto-detected** (`arch = :cpu | :gpu`). A `:gpu` request halts before any
  package loads if no working GPU is present. CUDA is loaded only for `gpu`, and never by `setup_precompile.jl`.
- **Compile on a compute node,** with the one portable CPU target. The login node only does `git pull`
  and downloads. Both setup scripts end with a fresh-process load check and exit non-zero on failure, since
  Pkg's summary can report "✗" and still succeed.

| Change | Recompile? |
|---|---|
| Sounding values or levels, initial conditions, perturbations | No |
| Grid size, parameter values passed to `build_model` / `build_simulation`, run flags (e.g. `flux_outputs`) | No (a full-size grid compiles a few extra kernels at run time) |
| Editing `MonsoonConvection/src`, even comments | Yes, the package (≈ 2 min) |
| Microphysics or turbulence-closure *type*, new forcing kinds (edits in the package) | Yes, the package |
| Package updates (`Pkg.update`) or a new Julia version | Yes |
| A different CPU type (laptop vs. HPC node) | Separate cache per CPU type; they coexist |

After any change that recompiles, run `setup_precompile.jl` again (and `check_gpu.jl` on the cluster)
before production runs.

