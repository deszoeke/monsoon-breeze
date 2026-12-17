# Running the model

Each experiment has a run directory holding **its own copy** of `monsoon_convection.jl`. The
settings block at the top of that copy (plain Julia assignments) is the whole run configuration:

```sh
mkdir -p run/exp && cp monsoon_convection.jl run/exp/   # then edit the settings in the copy
cd run/exp && julia --project=../.. monsoon_convection.jl
```

A queued batch job reads the copy when it starts, so editing the repository's file never changes
a submitted run, experiments can run side by side, and the run directory keeps the code that ran.
The copy finds `helpers/` and `cm1/` through the project (`--project`), wherever it is.

| Setting | Default | Meaning |
|---|---|---|
| **Run** | | |
| `arch` | `:gpu` | `:gpu` or `:cpu`. `:gpu` is checked (NVIDIA device, CUDA working) before the model loads, and the run stops at once if it fails. |
| `small_test` | `false` | 32×16 columns (16 km × 8 km), 1 h. A check that the code runs, not a scientific configuration. |
| `restart` | `false` | Continue from the latest checkpoint in the run directory (see Restarts). |
| `stop_time` | `7days`; `1hour` with `small_test` | **Total** simulated time, counted from the start of the original run. |
| `checkpoint_interval` | `1hour` (`30minutes` with `small_test`) | Model time between restart files. Only the latest is kept, and none is written when a run ends in NaN. |
| `debug_nan` | `false` | Every iteration, check prognostic **and** diagnostic fields for NaN/Inf and stop at the first, listing each bad field (fewest bad points first: nearest the origin). Every 10 iterations, print field extremes and the location, height and T of each bounds violation. |
| **Model** | | |
| `float_type` | `Float32` | Precision of the model. |
| `microphysics` | `:one_moment` | Mixed-phase one-moment, or `:p3` (not production ready; compiles at startup). |
| `sponge_variables` | `:w` | Upper sponge above 20 km. `:w` damps only w; `:all` also relaxes u, v and θ toward the sounding. |
| `sponge_timescale` | `300seconds` | Sponge damping time scale at the model top (sin² ramp from 20 km). |
| **Output** | | |
| `flux_outputs` | `true` | Vertical-flux diagnostics: resolved covariances (`wu`, `wv`, `wtheta`, `wq*`), closure fluxes (`F_*_sgs`) and sedimentation fluxes (`F_*_sed`) in `_profiles.nc`; surface fluxes (`F_*_sfc`) and bottom-face sedimentation (precipitation) maps in `_surface.nc`. `false` builds none of them, so they cost no compute or memory. |
| **Fixes to Breeze (keep on)** | | |
| `pressure_solver_type` | `Float64` | Precision of the pressure solve. A Float32 solve is unstable on the full 512 km domain ([Changes to Breeze defaults](../notes/breeze_defaults.md), 3). |
| `implicit_rain_sink` | `true` with one-moment | Backward-Euler rain–snow collection sinks, which otherwise drive rain and snow negative (`helpers/implicit_rain_sink_correction.jl`, `issues/breeze_issue_uncapped_collection_sinks.md`). |
| **Stability options** (on in every tested run; not yet tested off with the fixes) | | |
| `sedimentation_cfl` | `true` | Also limit Δt by the hydrometeor fall speeds, so that (w + fall speed) Δt / Δz ≤ 0.7 ([notes](../notes/breeze_defaults.md), 5). |
| `bounded_advection` | `true` | Bounds-preserving WENO for scalars; `false` gives Breeze's plain WENO(5) ([notes](../notes/breeze_defaults.md), 4). |

Durations use `Oceananigans.Units`: `30minutes`, `1hour`, `4days`. Under Slurm the run stops and
checkpoints 10 min before the job's time limit (it reads `SLURM_JOB_END_TIME`); there is no limit
otherwise.

### Output files

Output and checkpoints are written to the run directory (where Julia runs). `<prefix>` is
`monsoon_convection`, or `monsoon_convection_small_test` with `small_test`.

| File | Content |
|---|---|
| `<prefix>_profiles.nc` | Horizontal means, averaged over each hour, (z, time); includes the vertical fluxes |
| `<prefix>_surface.nc` | Hourly snapshots at the lowest model level (z = 25 m), (x, y, 1, time); includes the surface fluxes |
| `<prefix>_fields.nc` | 3D snapshots, daily (every 30 min with `small_test`) |
| `<prefix>_checkpoint_iteration<N>.jld2` | Restart file (Julia format); only the latest is kept |

The NetCDF files have plain-ASCII variable names, with `units` and `long_name` attributes. They open
directly in Python (`xarray.open_dataset`), MATLAB (`ncread`), ncview, etc.

| Variable | Meaning | Units |
|---|---|---|
| `u`, `v`, `w` | wind components | m s⁻¹ |
| `theta` | liquid-ice potential temperature (equals θ in unsaturated air) | K |
| `T` | temperature | K |
| `qv` | specific humidity | kg kg⁻¹ |
| `qcl`, `qci`, `qr`, `qsn` | one-moment: cloud liquid, cloud ice, rain, snow mass fractions | kg kg⁻¹ |
| `ql`, `qi` | one-moment: total liquid and total ice mass fractions | kg kg⁻¹ |
| `qcl`, `qr`, `qi` | P3: cloud liquid, rain, total ice mass fractions | kg kg⁻¹ |
| `qf`, `qwi` | P3: rime mass and liquid water on ice, mass fractions | kg kg⁻¹ |
| `nr`, `ni` | P3: rain and ice number per mass of air | kg⁻¹ |
| `bf` | P3: rime volume per mass of air | m³ kg⁻¹ |
| `radiative_flux_divergence` | (profiles only) radiative heating × ρ cₚ | W m⁻³ |
| `w2` | (profiles only) vertical velocity variance | m² s⁻² |
| `wu`, `wv`, `wtheta`, `wq<species>` | (profiles) resolved vertical flux ⟨w′a′⟩, deviations from the horizontal mean, on z faces (`z_aaf`) | a × m s⁻¹ |
| `F_u_sgs`, `F_v_sgs`, `F_theta_sgs`, `F_<q>_sgs` | (profiles) subgrid (closure) vertical flux, on z faces | a × m s⁻¹ |
| `F_<q>_sed` | sedimentation flux ⟨q w_fall⟩ (negative downward); profiles, and at the bottom face (precipitation) in the surface file | kg kg⁻¹ m s⁻¹ |
| `F_u_sfc`, `F_v_sfc`, `F_theta_sfc`, `F_qv_sfc` | (surface) bulk boundary-condition fluxes, not covariances | a × m s⁻¹ |

All fluxes are kinematic and upward-positive; the resolved flux is zero at the bottom and top faces. The
total flux of a species at an interior face is `w<q> + F_<q>_sgs + F_<q>_sed`; at z = 0 it is `F_*_sfc`
(vapor, θ, momentum) and `F_<q>_sed` (precipitation). Details: `notes/STATUS.md`, "Flux outputs".

### Restarts

- A checkpoint is written every `checkpoint_interval` of model time, and whenever a run ends,
  at the stop time or 10 min before the Slurm job's time limit.
- `restart = true` resumes from the latest checkpoint in the run directory. Set it in the run's
  copy after the first job. The time step is recomputed from the CFL condition.
- `stop_time` is the **total** simulated time, not additional time. A run checkpointed at 24 h
  with `stop_time = 48hours` runs 24 more hours.
- On restart, output is **appended** to the existing NetCDF files (Oceananigans warns "already exists …
  Mode will be set to append"; expected). Appending to files from an older version that lack the
  flux variables may fail: restart into a fresh run directory instead.


## Writing a new experiment


Copy `monsoon_convection.jl` and edit only the driver: its settings block, and the sounding section for a
new sounding.

- **Sounding.** For the EKAMSAT experiments, build the sounding from the control with the
  functions in `helpers/ekamsat_soundings.jl`; the driver shows how, and
  `cm1/soundings/README.md` describes each experiment. Otherwise read a CM1-format file, or write
  profiles as anonymous functions of height and *evaluate* them on a vector of heights:

  ```julia
  sounding = read_cm1_sounding("path/to/input_sounding")       # CM1 isnd = 7 format
  z = collect(0.0:100.0:40000.0)
  θ = z -> 300 + 4e-3z;  r = z -> 0.018exp(-z / 2500);  u = z -> -5.0;  v = z -> 0.0
  sounding = Sounding(101000.0, z, θ.(z), r.(z), u.(z), v.(z))  # r = vapor MIXING RATIO (kg/kg)
  ```

- **Grid and physical parameters** are keyword values of `build_model`, e.g.
  `build_model(sounding; arch, Nx, Ny, Δx = 250, sea_surface_temperature = 302, CO₂ = 420e-6)`.
  Pass `z_faces` as a `Vector` (`collect(...)`), not a range.
- **Initial conditions.** Use `set_initial_conditions!(model, sounding)`, or `set!` with functions of
  `(x, y, z)`. `set!` expects `θ` (liquid-ice potential temperature), `qᵗ` (total-water **specific
  humidity**, qᵗ = r / (1 + r)), `u` and `v`.

None of these recompile the package. Changing a physics *scheme* is done in the "Model" section of
`MonsoonConvection/src/MonsoonConvection.jl` and does recompile.

