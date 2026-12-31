# Status (updated 2026-12-29)

Read this first when picking the work back up. Details: `nan_investigation.md` (what failed and
why), `one_moment_microphysics.md` (the switch from P3), `breeze_internals.md` (what we learned in
the Breeze/Oceananigans source), `workflow.md` (commands and conventions), `cm1_migration.md` (the
CM1 case this began from).

## Goal

The CM1 EKAMSAT monsoon-convection case in Breeze.jl: 1024×512×58, Δx = 500 m, 28 km lid,
mixed-phase one-moment microphysics, RRTMGP, 4 days on one A100 (`aerosmith`, partition
`ceoas-gpu`).

## One-moment control run, now `run/one-moment/ekamsat-ctl0` (2026-10-28)

- GH200, Breeze 0.12.1 (our PR branch, includes upstream #1066). Failed twice with NaN at ~12 h
  (iteration ~4767), with and without `sedimentation_cfl`/`bounded_advection`: snow went to
  −2.3 g/kg at 5.25 km, then the whole column went NaN.
- Cause: `implicit_rain_sink` stacked on #1066's own limiter (`nan_investigation.md`). Restarted
  from the 11 h checkpoint with it off: past the failure, near 1 day (2026-10-28).
- `implicit_rain_sink` is retired: Breeze PR #1066 closed the issue (#1072) in 0.12.1, and the
  helper now warns and does nothing there.

## Driver cleanup (2026-10-28)

- `monsoon_convection.jl` 467 → 207 lines; the settings start on line 6, one line each, grouped
  Run / Domain / Sounding and surface / Model / Experiment / Fixes / Stability.
- New settings, formerly buried in the code: `Nx, Ny`, `Δz_top`, `sponge_bottom` (now passed to
  `build_model`), `δθ`, `seed`. `restart_checkpoint` takes `:latest` or another run's directory.
- `debug_nan` and the limiter-bounds check moved to `helpers/run_diagnostics.jl`
  (`add_nan_check!`, `add_limiter_bounds_check!`); log output unchanged.
- Usage text went to README; CM1 history from the driver and README went to `cm1_migration.md`;
  commented-out examples removed (README "Writing a new experiment" has them).
- Old run copies of the driver keep working; new runs need a fresh copy to get the new settings.

## One-moment run plan (2026-10-28; runs now in `run/one-moment/`)

The run drivers are tracked in git (`run/*/monsoon_convection.jl`; the rest of `run/` is
ignored), all in the new driver format with `implicit_rain_sink = false`, `debug_nan = false`,
`sst_offset = 1.0`, `stop_time = 7days` unless noted.

1. **`ekamsat-ctl0`**, control spin-up, `stop_time = 2days`, `restart_checkpoint = :latest`.
   Its running job still reads the old driver (7 days): cancel it after an hourly checkpoint,
   `git pull` on the cluster (the new driver needs `helpers/run_diagnostics.jl`), resubmit; it
   resumes from its latest checkpoint and stops exactly at 2 days. Don't restart ctl0 after that.
2. **When ctl0 has stopped at 2 days**, submit the branches. Each has
   `restart_checkpoint = "../ekamsat-ctl0"`, which takes ctl0's *newest* checkpoint at the
   moment the job starts (ctl0 keeps only one), so they start from 2 days only if ctl0 has
   finished:
   - `ekamsat-ctl2`: control continuation, no source;
   - `ekamsat-moisten1000-850`, `-moisten850-650`, `-moisten650-440`: 1e-3 kg/kg/day vapor in
     (1000, 850), (850, 650), (650, 440) hPa.
3. **After each branch's first start**, set its `restart_checkpoint = :latest` before any
   resubmission; otherwise it restarts from ctl0's 2-day state again.

## P3 runs (2026-10-30)

**Names (2026-12-30):** all experiments now use P3, so `-p3` is dropped: `run/ekamsat-p3-<name>` is now
`run/ekamsat-<name>`. The one-moment runs of the same names are in `run/one-moment/`. Git moves only the drivers;
in each checkout with output, with no job running or queued in these directories, after `git pull`:

    for d in run/ekamsat-p3-*; do mv -n "$d"/* "${d/-p3/}/" && rmdir "$d"; done

The P3 tree is the current experiment; output goes to `run/ekamsat-*` on the cluster.

- `ekamsat-ctl0` finished at 2 days. Its driver now has `restart = true`; don't resubmit it.
- The four branches started from its 2-day checkpoint (GH200) and stopped at the 6 h wall limit,
  checkpointing 10 min before. They were resubmitted with a 12 h limit (`monsoon_job.sh`).
- All four resumed from their own checkpoints (`restart_checkpoint = :latest`).
- 2026-11-13: moisten1000-850 and moisten850-650 restarts failed (`Did not find a Superblock`).
  Their wall-time-stop checkpoints were truncated (2.50 GB and 0.15 GB; a full one is 2.80 GB):
  Slurm killed the jobs mid-write. Cause: the driver set `wall_time_limit` at startup, but
  Oceananigans counts run time from `run!`, so ~8 min of setup used up the 10 min margin. Fixed:
  the driver sets it again just before `run_simulation!`. Recovery: delete the truncated file;
  the restart then uses the previous hourly checkpoint, which is still there.
- **New `ekamsat-ctl2` (2026-12-30):** the flux run `run/test_flux` (no vapor source, 2–7 d, complete) is now
  `run/ekamsat-ctl2`; flux diagnostics are on by default. The earlier ctl2, without fluxes, is kept in
  `run/no-flux/ekamsat-ctl2` (not tracked). moisten1000-850 and moisten650-440
  also have the fluxes, 2–7 d; the Mac copy of moisten850-650 is still the old one (to 3.9 d, no fluxes).
  In each checkout with output, after the `-p3` move above, with no job running or queued there:

      mkdir -p run/no-flux/ekamsat-ctl2
      mv -n run/ekamsat-ctl2/monsoon_convection_* run/no-flux/ekamsat-ctl2/ &&
          mv -n run/test_flux/* run/ekamsat-ctl2/ && rmdir run/test_flux

- P3 output names differ from one-moment: `qcl qr nr qi ni qf bf qwi qv` (plus
  `surface_temperature`); no `qci`, `qsn`. `qi` is total ice, `qf` rime mass, `bf` rime volume,
  `qwi` liquid on ice, `n*` numbers per kg of moist air.

## P3 run plan (2026-10-29)

The experiment tree is redone with P3 microphysics (`microphysics = :p3`), on Breeze 0.13.

- **Why a new tree:** a P3 model can't restart from a one-moment checkpoint. Oceananigans 0.116
  restores by the checkpoint's field names, and the one-moment `ρqᶜⁱ`, `ρqˢⁿ` don't exist in P3
  (`FieldError: type NamedTuple has no field ρqᶜⁱ`, Mac test). P3 also needs `ρnʳ, ρqⁱ, ρnⁱ, ρqᶠ,
  ρbᶠ, ρqʷⁱ`, which the checkpoint lacks. Converting would need assumed particle sizes for the
  number concentrations; not done.
- **Drivers** (tracked): `run/ekamsat-ctl0`, `-ctl2`, `-moisten1000-850`,
  `-moisten850-650`, `-moisten650-440`, copies of the one-moment drivers with
  `microphysics = :p3`; the branches have `restart_checkpoint = "../ekamsat-ctl0"`.
- **Order**, as for the one-moment tree:
  1. `ekamsat-ctl0` from rest (`restart = false`), 2 days. After its first start, set
     `restart = true` so resubmissions continue from its latest checkpoint.
  2. When ctl0 has stopped at 2 days, submit the four branches (7 days), e.g. with
     `sbatch --dependency=afterok:<ctl0 job id>`.
  3. After each branch's first start, set its `restart_checkpoint = :latest`.
- **Test** (Mac CPU, 2026-10-29): a P3 small-test control ran to 1 h, and a moistening branch
  restarted from its checkpoint (iteration 422) and ran to 2 h, no errors. The small test forms no
  condensate in 2 h (its 1 h state matches the one-moment run), so P3's processes are not yet
  exercised; the GPU small test and the first hours of ctl0 are the real check. P3 is still
  marked "not production ready" in the driver.
- **Breeze 0.13 / Oceananigans 0.116.1** (registered; includes our PR #1105): the dev link to
  `../Breeze.jl` is removed from `Project.toml` `[sources]`; `MonsoonConvection/Project.toml`
  compat bounds only Breeze (`"0.13"`); Oceananigans and CloudMicrophysics follow Breeze's own
  bounds. One-moment small test passes on the Mac (max qᵛ 21.35 vs 20.97 g/kg on 0.12.1).
  Cluster: `git pull`, delete the root `Manifest.toml`, `Pkg.instantiate()` on each architecture.
  The one-moment ctl0 ran on 0.12.1; its branches will run 0.13 if submitted after the update.

## Plotting (2026-10-28, updated 2026-12-29)

- Everything is in `plots/`: `plotter.jl` (readers and a few helpers; including it only defines
  them), `plot_profs.ipynb`, `plots.ipynb`, and its own environment (`plots/Project.toml`:
  CairoMakie, PythonPlot, NCDatasets, JLD2, Revise, IJulia; no Breeze),
  `julia --project=plots -e 'using Pkg; Pkg.instantiate()'` once per machine.
- Design (2026-10-30): the readers return plain arrays and the notebooks compute with them
  (`1e3 .* q`, `log10.`, `mean(A; dims = 2)`, anomalies) and plot with `Figure`, `Axis`, `heatmap!`/`lines!`,
  `Colorbar`. The earlier `plot_*(f, rundir, ...)`, `compare_*`, `plot_axes` and `save_plots` were removed:
  they hid the arrays (an elementwise `f` could not take a mean along a dimension).
- Readers: `read_profiles` (hourly-mean profiles, (z, time)), `read_snapshot` (`_fields.nc` 3D or
  `_surface.nc` lowest level; one time or several), `open_output` (a bare `NCDataset`),
  `read_checkpoint` + `checkpoint_snapshot` (latest state; ρᵣ(z) estimated as ⟨ρθ⟩/⟨θ⟩ since the
  checkpoint has no grid or ρᵣ). Helpers: `blank`, `symmetric_range`, `finite_range`;
  `animate_surface(file, x, y, t, A)`. Units stay as in the file (kg/kg, m, days); convert in the notebook.
- Notebook cells define small panel helpers (`th_panel!`) and loop over panels; the P3 runs are compared
  in columns with a shared color scale per row, and as differences from ctl2.
- `qwi` and the P3 number concentrations are not plotted yet.
- Two notebooks: `plots/plot_profs.ipynb` (profile data only: time–height, wind, profiles, P3
  branches) and `plots/plots.ipynb` (surface, 3D, checkpoint).
- On the Mac: `plots/fetch_profiles.sh [run ...]` rsyncs the small `_profiles.nc` (~300 KB) from
  the cluster into the local `run/<name>/` (default: the P3 tree). Read-only, safe while runs write;
  output stays git-ignored.
- **P3 branches, first look** (ctl2 here is the earlier run, now `run/no-flux/ekamsat-ctl2`; time–height sections, 2.04 to ~4 d, changes since 2.04 d; numbers read off
  the plots; `p3_summary` in `plots/plot_profs.ipynb` computes them (max Δqᵛ and its height, ΔT, ice, rime/ice
  at 10–12 km, rain top), run it to replace these):
  - ctl2: qᵛ +0.7 g/kg at 4–8 km, slight drying below 2 km; T +0.5 K at 0–6 km, a cool band at 7–8 km.
  - moisten1000-850: extra vapour stays at 0–1.5 km; mid-levels moisten about as in ctl2.
  - moisten850-650: largest change ~+1.2 g/kg at ~2–3 km.
  - moisten650-440: largest change ~+2 g/kg at 4–7 km; more ice and rime aloft (up to ~0.08 g/kg).
  - Cloud liquid, rain and radiation are much the same in all four. Ice and rime reach the 12 km
    plot top (use `zmax = 16_000`).
  - Open (main session): rime is about half the ice mass at 10–12 km; a little rain sits above
    the 0 °C level, up to ~6 km.
- Used on the one-moment ctl0 (cluster notebook). Snow ~0.04 g/kg above 8 km: units checked (mass fraction
  ρqˢⁿ/ρᵣ, kg/kg moist air, plotted in g/kg); not a #1124 issue (that PR is θˡⁱ thermodynamics).
  Open: compare snow with cloud ice, and check for rain well above 0 °C.
- **Flux and water-budget plots (2026-12-29)** in `plots/plot_profs.ipynb`, "Vertical fluxes and the water budget",
  for `run/ekamsat-ctl2`, formerly `run/test_flux` (run completed, with the flux outputs in `_profiles.nc`). The cells are written but not yet
  recorded as run on its output, so there are no findings yet.
  - Cells: flux profiles averaged over the last ~day (total water, resolved water by species, θ, momentum); budgets of
    total water and vapor (g/kg/day: storage, flux convergences, residual) with the column budget (mm/day);
    time–height resolved water flux and sedimentation (mm/day).
  - Total water is `qv + qcl + qr + qi + qwi` in P3 (`qi` excludes `qwi`; rime `qf` is part of `qi`).
  - Density is hydrostatic from 1010 hPa at z = 0, since the file has none. The lowest cell is left out of the budget
    plot because `F_qv_sfc` is only in `_surface.nc`; evaporation is implied from column storage + precipitation.
  - Check: the total-water residual should be small (`F_*_sed` is an upwind estimate, not Breeze's scheme).
- **CM1 diagnostics ported (2026-11-11, untested on real output)** from `../cm1-out` (PyPlot, CM1 NetCDF),
  plotted with PythonPlot in `plots/diag.ipynb`; computations in `plots/diag.jl`, thermodynamics in
  `plots/thermo.jl` (`qs`, `Nsq_moist_add`, hydrostatic pressure; from cm1-out `Thermo.jl`, no Breeze).
  `plotter.jl` was split: `readers.jl` has the readers and helpers without CairoMakie, so `diag.jl`
  (PythonPlot) and `plotter.jl` (CairoMakie) can each include it. `plots/Project.toml` gains PythonPlot.
  - Cells: lowest-level maps of θ, qv, u, v (the lowest grid level stands in for CM1's u10/v10, which Breeze
    does not output); resolved ⟨w′qₜ′⟩ and ⟨w′θ′⟩ profiles from `_fields.nc` (`resolved_flux`); θ–qv joint
    PDF from `_surface.nc`; time–height qv, qcl, θ; moist N² and Ri (`moist_stability`, pressure
    hydrostatic from 1015 hPa because the files hold none; N² uses θˡⁱ).
  - Gaps: no subgrid flux. The surface-flux outputs now exist (next section) but are untested, so the CM1
    u*–q*, u*–θ* PDFs are not ported yet.
  - cm1-out has no CAPE, cold-pool, mass-flux or budget code; "coldpools" there is a lowest-level map.
- **Separate plotting session.** Plot iteration (color scales, axes, log scales, new panels) runs
  in its own Claude session, started in `plots/` (`claude --model sonnet`), with instructions in
  `plots/CLAUDE.md` (scope, data, conventions, notebook editing with `nb.py`). It owns `plots/`.
  Model, Breeze, run and physical-interpretation questions come back to the main session
  (repository root), which sends lookups to `code-reader`. The user routes between them; the
  sessions share only files and git, so pull and re-read before editing.

## Flux outputs (2026-11-11; compiled and run on sundog CPU small test 2026-11-12)

- **`_profiles.nc`** (`d0e3242`): resolved fluxes `wu`, `wv`, `wtheta`, `wqv` (⟨w′a′⟩ on z faces `z_aaf`, (z, time), hourly
  means of the instantaneous flux). Deviations are about the instantaneous horizontal mean, in two
  passes (`deviation(a) = a - Field(Average(a, dims=(1, 2)))`), because ⟨aw⟩ - ⟨a⟩⟨w⟩ cancels badly for
  θ ≈ 300 K, θ′ ≈ 0.1 K. a is interpolated to the z faces with `@at` (2026-11-12; first written at centers, `d0e3242`). No subgrid flux.
  Tested only as a pattern, on plain Oceananigans CPU fields (0.114, scratch env): θ flux matches an
  offline calculation to 4e-10 (Float32), and the mean fields refresh when the fields change. u needs its
  halos filled, as the model's are after each step.
- **`_surface.nc`** (`a14a3a0`): `F_u_sfc`, `F_v_sfc`, `F_theta_sfc`, `F_qv_sfc`, the bulk surface fluxes
  (upward-positive, kinematic). Breeze never stores them (the bulk boundary conditions are evaluated
  inline in the tendency kernels), so `BoundaryConditionOperation(ρa, :bottom, model)` evaluates the
  same condition and a `KernelFunctionOperation` divides by the lowest-level density. u* = (F_u_sfc² + F_v_sfc²)^¼
  at cell centers, computed offline.
- **Check on the first run** (CPU small test, then GPU): `F_theta_sfc` against the lowest level of `wtheta`;
  signs (a warm sea gives positive `F_theta_sfc`, `F_qv_sfc`; drag gives `F_u_sfc` opposite the wind);
  that `ρ[i, j, 1]` indexing of the reduced density works; and that `F_u_sfc` at the faces is written.
- **Naming and meaning** (2026-11-12), all kinematic, upward-positive, on z faces (`z_aaf`), zero at the bottom and
  top faces except `F_*_sfc`. Per water species `q` (vapor `qv` and every microphysics mass fraction: `qcl`,
  `qr`, `qi`, `qf`, `qwi` in P3; `qcl`, `qci`, `qr`, `qsn` in one-moment), from the model's scheme:
  - `wu`, `wv`, `wtheta`, `wq<species>`: resolved covariances ⟨w′a′⟩ (`_profiles.nc`).
  - `F_u_sgs`, `F_v_sgs`, `F_theta_sgs`, `F_<q>_sgs`: subgrid (closure) flux (`_profiles.nc`). Taken from the
    closure's own interface (`diffusive_flux_z`, `viscous_flux_{u,v}z`, with ExplicitTimeDiscretization,
    because TKEBasedTurbulenceClosure is vertically implicit and its flux is zero at interior faces
    otherwise), so another diffusivity closure works unchanged. A closure that is not an
    `AbstractScalarDiffusivity` (nonlocal, mass flux) raises an error in `subgrid_fluxes` until a method
    for its flux is added; the fallbacks would silently return zero.
  - `F_<q>_sed`: sedimentation flux ⟨q w_fall⟩ (negative downward) of each sedimenting hydrometeor, from
    `model.sedimentation` (fall speeds are advection velocities, no flux is stored). Upwind estimate
    q[k] w_fall[k] (Breeze uses its advection scheme). In `_profiles.nc` as the horizontal mean; in
    `_surface.nc` the bottom face is the precipitation flux map (×ρ for kg m-2 s-1).
  - `F_u_sfc`, `F_v_sfc`, `F_theta_sfc`, `F_qv_sfc` (`_surface.nc`, bottom face): the bulk boundary-condition
    fluxes, not covariances.
  - Total flux of a species at an interior face: `w<q> + F_<q>_sgs + F_<q>_sed`; at z = 0, `F_*_sfc`
    (vapor, θ, momentum) and `F_<q>_sed` (precipitation).
- **Upstream:** Breeze has no standard flux diagnostics (its examples average raw `w*θ` products). Breeze issue #1250 is open
  (2026-11-12); a guide for a Breeze.jl PR is in `issues/breeze_pr_vertical_flux_diagnostics.md`.
- **Output architecture and the `flux_outputs` switch** (decision 2026-11-12). Present architecture: `build_model`
  builds the model; `build_simulation(model; ...)` wraps it in a `Simulation` and creates all the output
  writers (profiles: horizontal means of the output set; surface: its lowest level; fields: 3D; a checkpointer),
  all in `MonsoonConvection.jl`. The standard output set is hard-coded there. The driver can change only the
  intervals (`profiles_interval`, `surface_interval`, `fields_interval`, `checkpoint_interval`; it passes just
  the last) and has no on/off or selection options. Outputs and diagnostics are outside the model: operations
  built from model fields, no model state. `flux_outputs` (driver setting and `build_simulation` keyword,
  default `true`) is therefore an *outputs* option: it configures code that adds fluxes as members of the existing
  profiles and surface files (not new files), external to the model. `false` builds none of the flux
  operations, so they cost no compute or memory. It is a minimal working hack, kept as a simple switch
  pending discussion with the Breeze developers (#1250), not a designed interface. Rejected for now: listing
  every output setting in the driver (verbose) and an output-selection list that treats fluxes as a group
  (fluxes are members of the profiles and surface files, so that would mislead). Preferred direction: one
  outputs object or function holding the output selections, files and frequencies the user configures,
  passed to `build_simulation`, which combines the model and the outputs.
- **Test of the drafted code** (sundog CPU small test, P3, 1 h, scratch dir): compiles and runs; all variables
  written on `z_aaf`. `F_u_sgs` at 50 m = -1.29e-2 vs `F_u_sfc` -1.28e-2; `F_v_sgs` +2.3e-3 vs +2.7e-3;
  `F_qv_sgs` 2.3e-5 vs 2.7e-5: sgs just above the surface matches the boundary-condition flux in sign and size
  and decays upward. The sedimentation and hydrometeor fluxes are all zero (no condensate in 1 h), so those are
  **not tested**. Open: `F_theta_sgs` is +1.3e-4 at 50 m and -2.8e-3 at 124 m, while `F_theta_sfc` is
  +2.7e-3 (stable layer above a freshly heated cell?); check in a long run with the heat budget.
- **Small test result (sundog CPU, 1 h; file times 0 and 3600 s; earlier names `wu_sfc`, ...):** compiles and runs, all flux variables are
  in the files. The first record (t = 0) is exactly zero for every flux, `w` and `w2` (w = 0 initially), so
  ignore it. At 1 h the signs are as expected: `wu_sfc` ≈ -0.013 m²/s² (opposite the wind), `wv_sfc` ≈ 0.003,
  `wtheta_sfc` ≈ 2.7e-3 K m/s, `wqv_sfc` ≈ 2.7e-5 kg/kg m/s (≈ 80 W/m² latent). The resolved `wtheta` at
  the lowest level (7e-5) is much smaller than `wtheta_sfc`: at 1 h the resolved w is ~1e-8 m/s and the
  closure carries the flux, so the two agree only once resolved turbulence is spun up (and the total flux
  is resolved + subgrid). Not yet compared in a long run.
- Both are package edits: recompile (below). CM1 comparisons: `plots/diag.jl` (`resolved_flux`).
- **Compile on sundog** (WSL, 32 cores, 31 GB, RTX A2000; Julia 1.13.1; no Manifest or Breeze in the depot
  yet): `julia --project -e 'using Pkg; Pkg.instantiate()'`, then `julia --project setup_precompile.jl`,
  then the small test in the README Quick start (`arch = :cpu`, `small_test = true`).
- **Graphs** (`helpers/graph_package.sh`, `99b5882`): uses `../Breeze.jl` when it exists, since Breeze is not
  in this depot, and writes a `.graphifyignore` into each copy (graphify honors `.gitignore`, which ignores
  `graphify-*/`). The Oceananigans graph needs Oceananigans installed or a `../Oceananigans.jl` checkout.

## Vapor-source experiments (planned 2026-10-27)

- Control sounding: `IdealizedSounding` (1010–10 hPa, 5 hPa levels put on heights hydrostatically
  in the driver; surface 1010 hPa). Initial wind = sounding wind. Geostrophic wind = sounding wind
  above 900 hPa (~1021 m), held at its 900 hPa value below. SST = lowest air T + `sst_offset`
  (1 K; may be too warm, as in CM1).
- Spin-up: the control runs 2 days with no source (`stop_time = 2days`). Each experiment branches
  from its 2-day checkpoint (`restart_checkpoint = "../ekamsat-ctl0"`, see "One-moment run plan") with
  `vapor_source_rate` (kg/kg/day; vapor only, no heating; constant, horizontally uniform) in one
  `vapor_source_layer`: (1000, 850), (850, 650) or (650, 440) hPa. A new directory starts fresh
  NetCDF files at the restart time.
- Source rate 1e-3 kg/kg/day for the first set. CPU small tests passed (1 h, no NaN): the control sounding, the
  source (1e-3 kg/kg/day, 1010–850 hPa) with the SST offset (SST 303.8 K), and branching from
  another directory's checkpoint (`restart_checkpoint`).

## Breeze 0.12.0 (2026-10-14)

- Upgraded Breeze 0.11.3 → 0.12.0 and CloudMicrophysics 0.40.1 → 0.43.0 (compat in
  `MonsoonConvection/Project.toml`). 10-min `small_test` runs pass on the CPU for one-moment and P3.
- Breeze 0.12 (PR #959) corrects θˡⁱ for sedimentation itself, so `theta_sedimentation_fix` is
  gone from the driver. `helpers/theta_sedimentation_correction.jl` is now a no-op that warns, so an
  old run copy that still sets it runs without correcting twice (2026-10-15; it used to error).
- The collection-sink undershoot is fixed upstream in #1066 (merged 2026-10-22; in Breeze 0.12.1
  and our PR branch), which donor-limits the rain–snow rates. **With Breeze 0.12.1 set
  `implicit_rain_sink = false`**: the helper stacks on #1066 and caused the control's NaN at 12 h
  (off, the run passed 13.3 h; `nan_investigation.md`). On Breeze ≥ 0.12.1 the helper now warns
  and does nothing. With registered Breeze 0.12.0 it is still needed.
- `helpers/pressure_solver_precision.jl`: `dynamics_pressure_solver` is unchanged in 0.12.0.
- Precompiled on the cluster for x86_64 and aarch64 (each architecture's own depot). Old driver
  copies in run directories still run (the θ setting is ignored with a warning).
- Restarting from a 0.11.3 checkpoint should work: Breeze's checkpointing is unchanged and saves
  only named prognostic fields and the clock. Not yet tested; `run/breeze12` will be the test.
- **aerosmith GPU fault (2026-10-14, reported to admins):** Slurm prints "Failed to get device
  handle for GPU 3: Unknown Error" at every job start, and CUDA fails with error 999 at
  `cuDevicePrimaryCtxRetain` on the GPU it assigns (seen on GPU 2). `check_gpu.jl` fails at stage
  2. Until it is reset, run on `ceoas-arm`. `run/breeze12` is queued there, waiting for resources.
- To check: README "Changes to Breeze defaults" describes 0.11.3 behaviour (e.g. AIVA leaving out
  fall speeds, line ~218); #959 changed `implicit_advection_velocities`, so re-verify those notes.

## How runs are configured (since 2026-10-13)

- No command-line flags. Each run directory holds its own copy of `monsoon_convection.jl`, and the
  settings block at its top is the whole configuration. A queued job reads the copy when it
  starts, so editing the repository's driver never changes a submitted run.
- Submit: `sbatch -p ceoas-arm --gres=gpu:gh200_480gb:1 monsoon_job.sh run/<exp>`. The header of
  `monsoon_job.sh` lists the partitions.
- Continue a run by setting `restart = true` in its copy.
- The wall time comes from `SLURM_JOB_END_TIME`: the run stops 10 min before the job's limit.
- On by default:
  - fixes: `pressure_solver_type = Float64`, `implicit_rain_sink`. The θˡⁱ sedimentation fix is
    built into Breeze 0.12 (PR #959), so our `theta_sedimentation_fix` setting is retired;
  - stability: `sedimentation_cfl`, `bounded_advection`, not yet tested off with the fixes;
  - `checkpoint_interval = 1hour`.
- **To do on the cluster:** copy the new driver into `run/one-moment`, set `restart = true` and
  `debug_nan = true`, then submit.

## Current focus: the one-moment run (`run/one-moment`)

- Started from t = 0 on 2026-10-12, with
  our θ sedimentation fix, `sedimentation_cfl` and `debug_nan` on and `checkpoint_interval = 1hour`.
  Mixed precision: Float32 model, Float64 pressure solve (the defaults).
- **Passed 18.5 h (iteration ~8680) with no NaN**, past every P3 failure (17.5–17.6 h). Checkpoint
  at iteration 8980 exists.
- **Open problem: negative rain.** The limiter-bounds warnings (our own check,
  `monsoon_convection.jl:372-401`) show, as specific values q = ρq/ρᵣ:
  - ρqʳ min −3.36 g/kg (max 4.3), almost unchanged from iteration 8660 to 8670. It looks like a
    stuck patch that nothing removes;
  - ρqˢⁿ min −0.19 → −0.05 g/kg, shrinking;
  - ρqᶜⁱ min −2×10⁻⁹, harmless.
  Breeze's mixed-phase one-moment scheme has no negative-moisture correction, and the WENO
  limiter is only guaranteed at Courant ≤ 5/18 (we run at CFL 0.7).
- **Next:** run `helpers/negative_condensate.jl` on the 8980 checkpoint (below), find where the
  negative rain is, then decide on a fix. The likely causes, and how the location tells them apart:
  - bottom 50 m cell: sedimentation outflow;
  - cloud top or the sponge: the advection limiter;
  - isolated points: a microphysics source.
  Possible fixes: clip negatives after the microphysics step (conserving water), or a smaller CFL.
- **Result at checkpoint 63496 (2026-10-12): the run is still alive and the negatives are small.**
  - ρqʳ: min −0.355 g/kg (max 3.73) in 13 cells, one per column, all at k = 18–20
    (4.3–5.25 km). That's the melting level, not the bottom cell and not cloud top. The domain-mean
    negative water is −3.75×10⁻⁷ kg m⁻². The −3.36 g/kg patch from ~8670 is gone.
  - ρqˢⁿ: min −0.0095 g/kg in 4 cells at k = 16–19, just below the snow's lower edge.
  - ρqᶜˡ and ρqᶜⁱ: round-off only.
  - In the column through the minimum (i, j = 294, 503), rain is negative (−0.355) at k = 19.
    Below it rain is 1.9–3.1 g/kg; above it rain is about 0. The same cell has 1.57 g/kg snow and
    1.43 g/kg cloud liquid, so it is saturated and evaporation can't be the cause.
  - Two candidates are left. Neither is decided.
    1. WENO sedimentation overshoot at the sharp rain top. The downward flux reconstructed at the
       k = 18|19 face draws on the large rain in k = 18.
    2. An unlimited rain–snow accretion or freezing sink at T < 0 °C.
  - To tell them apart: T at the minimum, and whether Breeze's sedimentation uses the bounded
    WENO.
- **What the code says (code-reader, 2026-10-12; installed Breeze/CloudMicrophysics):**
  - Sedimentation is not a separate flux. Each scalar is advected with w + w_fall through our
    bounded WENO5 (`MonsoonConvection.jl:337-343`), which keeps the specific q in (0, 1).
  - That bound holds only for Courant ≤ 5/18. Our wizard runs at CFL 0.7 of the tightest cell,
    usually the 50 m bottom cell.
  - `terminal_velocity` is 0 wherever q ≤ ε. No outflow cap.
  - Mixed-phase one-moment (`mpne1m_tendencies`, `ext/BreezeCloudMicrophysicsExt/one_moment_microphysics.jl:1119-1311`)
    is explicit, inside the RK stages.
    - Below Tᶠ = 273.15 K, rain is removed by Sʳˢⁿ (snow collects rain) and Sᵃᶜᶜʳⁱ (ice–rain).
      Both are uncapped and gated only by q > ε.
    - Evaporation and melt are capped at q/10 s. There is no rain-freezing term.
    - The only negative guard sets a negative species' microphysics tendency to −ρq/10 s and
      takes the water from a partner. There is no post-step clip.
    - `negative_moisture_correction` is not implemented for mixed phase (EXT:542).
  - Defaults throughout: E(rain–snow) = 1, E(ice–rain) = 1. The driver overrides nothing.
  - My assessment: an uncapped sink switches off as q → 0, so explicit overshoot from it should
    give only small negatives. −0.355 g/kg more likely comes from the bounded-WENO bound breaking
    at Courant > 5/18 at a sharp edge (rain top, snow bottom), possibly as the sum over x, y, z.
    Two things weren't read yet: how θ is computed in Oceananigans
    `bounds_preserving_tracer_advection_operators.jl`, and how the center-located wʳ reaches the
    z-faces.
  - **Superseded by the numbers below:** the cold rain–snow sink is stiff and does overshoot.
- **T and rain-loss timescale at the minimum (computed with Breeze's own functions, 2026-10-12).**
  The cell is (294, 503, 19), with ρᵣ = 0.7356 and pᵣ = 572.2 hPa.
  - T = 273.34 K (+0.19 °C) with the stored values, and 274.27 K with qʳ clipped to 0. The cell
    is just above Tᶠ = 273.15 K.
  - The timescale for snow (1.57 g/kg) collecting rain, Sʳˢⁿ in the cold branch with defaults:
    τ = 0.6 s at qʳ = 2 g/kg, 1.1 s at 0.5, 2 s at 0.1, 4.3 s at 0.01. Ice–rain τ is ≥ 11 s.
  - Δt is about 4 s, so Δt/τ is about 2–7. The explicit step overshoots badly: a forward-Euler
    step leaves qʳ(1 − Δt/τ).
  - Freezing rain into snow warms the cell by ℒf Δq/cᵖ at fixed θˡⁱ, about 0.33 K per g/kg. That
    can lift it above Tᶠ, where the sink switches off. This fits the cell sitting at +0.19 °C with
    negative rain and plenty of snow.
  - Hand check (`helpers/rain_snow_accretion_check.jl`): re-deriving the collection integral from
    the CloudMicrophysics parameters reproduces the code's rate exactly. **Not a code bug.**
  - It is 11–27× faster than Lin, Farley & Orville (1983) PSACR at the same q. Lin's τ is 6 s at
    2 g/kg rain and 32 s at 0.1 g/kg.
  - Most of the gap is the snow size distribution. ClimaParams gives n₀ˢⁿ = 4.36×10⁹ (ρqˢⁿ)^0.63,
    which is 3.1×10⁷ m⁻⁴ per diameter here, against Lin's fixed 3×10⁶. That means many more,
    smaller flakes (mean radius 0.46 mm). E(rain–snow) = 1 in both.
  - Even Lin's τ is about Δt at high rain, so any explicit, uncapped version of this process is
    marginal at Δt ≈ 4 s.
  - Literature (Consensus search):
    - Gaudet & Schmidt (2007, JAMC, doi:10.1175/jam2442.1) show the explicit bulk collection
      equation can deplete more than 100% of the collected species in one step, under plausible
      conditions. Schemes have to normalize or bound it.
    - Ferrier (1994, JAS) reformulates collection to avoid unrealistically large accretion rates.
    - Heymsfield et al. (2008, JAS) find exponential snow N₀ 5–30× larger than earlier
      assumptions (Lin's 3×10⁶). So the ClimaParams snow N₀ isn't unreasonable.
    - The fault is the missing cap, not the parameters.
- **Fix: `implicit_rain_sink` (`helpers/implicit_rain_sink_correction.jl`, 2026-10-12).**
  - A TendencyCallsite callback turns the rain sinks into backward-Euler: the cold-branch Sʳˢⁿ
    and Sᵃᶜᶜʳⁱ become S/(1 + Δt S/qʳ). The difference moves from snow back to rain, so water is
    conserved and θˡⁱ is unchanged.
  - Kernel check at the 63496 cell (Δt = 4 s, 272 K): one explicit step takes 2 / 0.5 / 0.1 g/kg
    of rain to −12.3 / −1.41 / −0.10 g/kg. The corrected step gives 0.25 / 0.10 / 0.033 g/kg,
    exactly qʳ/(1 + Δt/τ).
  - A 2-minute `small_test` on the CPU runs. It had no rain yet, so the correction wasn't
    exercised in a model.
- **First run with the fix (GH200 youmu, restart from 63496, iterations 63500–64170, 2026-10-13).**
  - The log from before the fix (iterations 63100–63490) had rain minima of −0.03 to −2.05 g/kg
    and snow minima of −0.002 to −0.04 g/kg.
  - **Rain is fixed.** 13 violations, all at 4–5 km. The worst is −0.0073 g/kg, about 300× smaller
    than before.
  - **Snow got worse.** 68 violations, 57 of them at 4–5 km and 56 with T ≥ 273.15 K. The worst is
    −0.34 g/kg at (461, 232, 19), T = 272.87 K.
  - Cloud ice: −5×10⁻⁹, round-off. No NaN.
  - Cause: the warm-branch mirror of the rain problem. Above Tᶠ, rain collecting snow (Sˢⁿʳ) plus
    the melt terms α(Sʳˢⁿ + Sᵃᶜᶜˡˢⁿ) remove snow explicitly, with no cap
    (`one_moment_microphysics.jl:1287-1292`). Keeping rain positive leaves more rain at the
    melting level, which feeds this sink.
- **Fix extended (2026-10-13).** `implicit_rain_sink` now also makes the warm snow sink
  backward-Euler. The correction moves Δ = δʳ − δˢⁿ from snow to rain.
  - Kernel check at Δt = 5 s, 274 K, 2 g/kg rain and 1.57 g/kg snow: an explicit step leaves snow
    at −0.147 g/kg, the corrected step at 1.21 g/kg. The cold cases are unchanged, and water is
    conserved exactly.
- **Second run, with the extended fix (GH200, iterations 64180–64780).**
  - Snow: worst −0.036 g/kg, 10× better than −0.34. 61 violations; 60 of them warm, 44 at 3–4 km,
    just below the melting level.
  - Rain: worst −0.018 g/kg. 36 violations, all at 4–5 km, at about Tᶠ.
  - Cloud ice: round-off. No NaN.
  - The negatives are now about 0.3–0.4% of each field's maximum.
  - The likely remainder: each sink is limited on its own, but not their sum. Snow melt (capped at
    qˢⁿ/10 s, about half the snow per 5 s step) plus the implicit collection sink can together
    exceed qˢⁿ where snow melts below the melting level. Cells crossing Tᶠ between RK stages could
    also contribute.
  - Judgment: small enough to carry on. A complete fix would limit each species' total sink to
    q/Δt, which is a Breeze-level change and could be reported upstream along with the uncapped
    collection sinks.
- **Log workflow:** don't paste raw logs. Paste the `helpers/log_summary.sh` output: the last
  progress line, NaN/errors, and per field the count, worst value, and where the extremes are by
  height and temperature.

## Tools added 2026-10-12

- `helpers/negative_condensate.jl` (committed and pushed). It runs on the CPU and reads a
  checkpoint directly, without building the model. Run it where the checkpoint is (aerosmith's
  login node is fine; no GPU or srun needed):
  `julia --project helpers/negative_condensate.jl run/one-moment/monsoon_convection_checkpoint_iteration8980.jld2`.
  - Prints, per condensate field: the minimum and its location, the negative-cell count, the
    negatives by level, and the column through the rain minimum.
  - Worked on the real checkpoint 63496.
  - It has a copy of the driver's `stretched_top_faces`; keep the two the same.
- Checkpoint layout (Oceananigans `Checkpointer`): `simulation/model/fields/<name>/data` is the
  CPU parent array **including halos** (H = 5); the clock is at `simulation/model/clock/{iteration,time}`.
- `monsoon_job.sh` runs Julia as `srun --unbuffered env CUDA_VISIBLE_DEVICES=$gpu ...`. Output
  reaches the log at once, and the idle GPU is chosen again inside the step. Not yet confirmed on a
  run: check that the log's GPU number matches what Julia uses.
- With `debug_nan`, the bounds check warns every 10 iterations (otherwise once per field). The
  comment is now fixed, and each violation prints its location, height and temperature.

## Grace Hopper (ARM) setup, 2026-10-13

- GH200 nodes (aarch64 Grace CPU with 480 GB, one 96 GB Hopper GPU each) are in partition `ceoas-arm` (rime, youmu).
  Avoid `ceoas-arm-lowprio`: it requeues preempted jobs with their first arguments.
- `monsoon_job.sh` names no hardware, so the partition and GPU go on the sbatch line:
  - `sbatch -p ceoas-gpu --gres=gpu:a100:1 monsoon_job.sh ...` for an A100;
  - `sbatch -p ceoas-arm --gres=gpu:gh200_480gb:1 monsoon_job.sh ...` for a GH200.
- `helpers/arch_env.sh` sets everything for the architecture `uname -m` reports: juliaup,
  `JULIAUP_DEPOT_PATH`, `JULIA_DEPOT_PATH`, `JULIA_CPU_TARGET` and the Slurm commands. It also
  removes the other architectures' directories from `PATH`.
  - x86_64 uses `~/.juliaup` and `~/.julia`, with `/local/cluster/slurm/bin`.
  - aarch64 uses `~/.juliaup-aarch64` and `~/.julia-aarch64`, with
    `/local/cluster/aarch64/slurm/bin`.
  - The job script sources it, and `~/.bashrc` should too.
  - Tested on both architectures, each with the other's settings leaked in: julia, srun and sbatch
    resolve correctly, and the precompiled caches stay valid.
- Julia 1.13.1 for aarch64 is installed, and the project is precompiled in `~/.julia-aarch64`
  (about 5 min on rime).
- CUDA runtime pinned to 12.9 in the cluster's `LocalPreferences.toml`, which is gitignored and
  shared by both architectures. The GH200 driver supports CUDA ≤ 12.9, and 13.2 failed there
  (job 5780041). The A100 driver runs 12.9 too. The 13.2 file is kept as
  `LocalPreferences.toml.bak-13.2`.
  - After the pin, precompiling passed `Load check: ok` on x86_64 (5780151) and aarch64 (5780152).
- Not yet tested: a model run on the GH200, or on the A100 with runtime 12.9.

## Earlier runs (P3, abandoned) on the cluster (`/ceoas/deszoeks/projects/monsoon-breeze/run/`)

| Run | Setup | Result |
|---|---|---|
| (≥ 2 earlier runs) | mixed precision, unbounded advection | NaN ~iteration 8000 (17.5 h) |
| `adv_bounded` | restart from 7699, bounded advection, `debug_nan` | NaN at 7934; ice number first |
| `conv_64` | all-Float64 | passed 8243 (2026-10-11); later status unknown |
| `p3_fixes` | restart from 7699 + θ fix + sedimentation CFL | NaN at 8326 (17.64 h), P3 ice number again |
| `sed_cfl` | restart from 7699 + `sedimentation_cfl` | outcome unknown, superseded |

P3's ice number caused those failures, so P3 is dropped. It's still available with
`microphysics = :p3`.

## Other open items

- Draft not yet filed: `breeze_issue_pressure_precision.md`.
- P3 on GPU: filed as Breeze #1051; fixed on main by PR #1076 (2026-10-14), not yet in a release
  (0.12.0 still has the bug). Keep our `on_architecture` workaround until a release includes it.
- Optional Breeze issue: AIVA leaves out fall speeds on the anelastic path (`breeze_internals.md`).
- A colleague runs one-moment fully in Float32, including the pressure solve, on different
  levels. If ours stays stable, try `pressure_solver_type = Float32`.
