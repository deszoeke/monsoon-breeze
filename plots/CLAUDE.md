# Plotting session

This directory is for interactive plotting of monsoon_convection.jl output. Start a Claude session
here for plot iteration; the repository's main session handles the model, runs and Breeze.
(`../CLAUDE.md` loads too.)

## Scope

- This session owns `plots/`: `plotter.jl`, `plots.ipynb`, `Project.toml`. Don't edit the model,
  the driver, `MonsoonConvection/`, `helpers/` or run directories.
- Physical interpretation that needs the model or Breeze source ("is this snow realistic?", "is
  this a bug?"), and any model change, go to the main session. Note plot findings worth keeping
  in `../notes/STATUS.md` when asked.
- The other session may edit `plotter.jl` too: `git pull` and re-read a file right before every edit.

## Data

- Run output lives on the cluster in `run/<name>/` (`/ceoas/deszoeks/projects/monsoon-breeze`);
  the user runs the notebook there. On the Mac, `plots/fetch_profiles.sh [run ...]` rsyncs the
  small `_profiles.nc` into the local `run/<name>/` (read-only on the cluster; scp/sftp is
  disabled on hpc, rsync and `ssh cat` work). Large files stay on the cluster.
- Files (prefix `monsoon_convection`, or `monsoon_convection_small_test`):
  - `_profiles.nc`: horizontal means averaged over each hour, (z, time), plus `radiative_flux_divergence`, `w2`;
  - `_surface.nc`: hourly lowest-level snapshots, (x, y, 1, time);
  - `_fields.nc`: 3D snapshots (x, y, z, time), daily (30 min in a small test);
  - `_checkpoint_iteration<N>.jld2`: latest state, ρ-weighted fields with halos, no grid or ρᵣ.
- Current runs: the P3 tree, `run/ekamsat-p3-ctl0` (0–2 days) and its branches `-p3-ctl2`,
  `-p3-moisten1000-850`, `-p3-moisten850-650`, `-p3-moisten650-440` (from 2 days, still
  running). See `../notes/STATUS.md` "P3 runs".
- Names in the files are ASCII. One-moment: `qv qcl qci qr qsn ql qi theta T u v w`. P3:
  `qv qcl qr nr qi ni qf bf qwi theta T u v w` (no `qci`, `qsn`; `qi` is total ice, `qf` rime,
  `bf` rime volume, `qwi` liquid on ice, `n*` numbers per kg). `condensates(p)` in
  `plotter.jl` picks the one-moment or P3 condensate panels; `qwi` and numbers aren't plotted yet.
  Mass fractions are
  kg/kg per kg of moist air (ρq/ρᵣ in the anelastic model), not mixing ratios.
- Reading the full 3D field to plot one level is ~120 MB per variable at full size; prefer
  `_surface.nc` or the profiles when they answer the question.

## Conventions in plotter.jl

- `plotter.jl` holds readers and a few helpers, not plot functions. Readers return plain arrays
  with their coordinates (`read_profiles`, `read_snapshot`, `read_checkpoint` + `checkpoint_snapshot`,
  `open_output` for a bare `NCDataset`), in the file's units (kg/kg, m, days). The user computes
  with the arrays (`1e3 .*`, `log10.`, `mean(A; dims = 2)`, anomalies) in the notebook; never hide that
  behind a plotting function or an `f` argument.
- Plots are written in the notebook with the Makie pattern: `Figure`, `Axis`, `heatmap!`/`lines!`,
  `Colorbar`, in loops over panels, so the user can see and change every step. A small helper
  function defined in a notebook cell (e.g. `th_panel!`) is fine; a library plot function only when
  it has real logic (`animate_surface`).
- Helpers in `plotter.jl`: `blank` (non-finite → NaN), `symmetric_range`, `finite_range`, `time_index`.
  CairoMakie, theme `fontsize = 20`.
- Display units are chosen in the notebook: mass fractions in g/kg (`1e3 .*`), heights in km
  (`z ./ 1e3`), times in days (already).
- Heatmaps want `(x, y)` order: profile arrays are `(z, time)`, so plot `A'` against `t`, `z ./ 1e3`.
- Behaviour by dispatch on argument types, with real keyword defaults; never branch on keyword
  values (`isnothing(kw) ? … : …`). See `time_index`.
- Time indices: an integer, a function of the indices (`first`, `last`), a range or `:`.
- Every function in `plotter.jl` has a docstring with its signatures; keep them current. Match the
  comment density and naming of the file; small targeted edits that keep the user's changes.

## Figure style

The user's preferences for every figure; use them from the start in new ones.

- **Panels** in a figure are the same size and fill most of it.
- **Legends** go below the panels, close to them, and must not set the panel width or take half the
  height (Makie's default in a row below the axes):
  `Legend(fig[2, j], ax; tellwidth = false, tellheight = true, valign = :top, framevisible = false, labelsize = 16)`,
  then `rowgap!(fig.layout, 1, 4)`.
- **No grid lines** in line plots (`xgridvisible = false, ygridvisible = false`); a thin zero line instead:
  `vlines!(ax, 0; color = :black, linewidth = 0.5)`.
- **Text never overlaps** other text: wrap long axis labels, with units on the second line (`"water flux\n(mm/day)"`).
- **Subscripts** in labels: `rich("θ", subscript("li"))`. Unicode subscripts (ₗᵢ) don't render; `$_{li}$` is not
  Julia string syntax.
- **Shared z axis:** y labels and ticks only on the leftmost panel (`hideydecorations!(ax)` on the others).
- **Color:** a term or species keeps its color across the panels of a figure.
- **Units** are the same, and labelled the same way, in panels meant to be compared.
- **Budgets** show every physical term as its own curve (e.g. evaporation − condensation in the vapor budget);
  never leave a known term inside storage or the residual. Say in a comment how terms are signed.
- **Fixing a figure:** change only the figure the user names, find the cause in its layout, and keep the
  user's figure size. Don't enlarge figures or restyle others.

## Notebook

- Two notebooks: `plot_profs.ipynb` needs only the small `_profiles.nc` files (runs on the Mac
  after `fetch_profiles.sh`); `plots.ipynb` also needs surface, 3D and checkpoint files (cluster).
  Put a new plot in the one whose files it reads.
- The notebooks hold embedded images (several MB): never Read or grep their JSON. Use
  `python3 ~/.claude/skills/notebooks/nb.py` (`outline`, `cat`, `set`, `insert`, `edit`).
- First cell: `Pkg.activate`, `using Revise; includet("plotter.jl")`, `rundir`. Figures, axes
  and heatmaps are kept in variables (`fig`, `ax`, `axs`, `hm`) so later cells can zoom (`xlims!`,
  `ylims!`, `limits!`) or restyle (`hm.colorrange = (lo, hi)`; lo < hi).
- The user reruns cells and looks at the plots; don't rerun to verify unless asked.

## Environment

- `plots/Project.toml`: CairoMakie, NCDatasets, JLD2, Revise, Statistics, IJulia; no Breeze.
  `Pkg.instantiate()` once per machine. Never commit `Manifest.toml`.

## Working with the user

- Keep replies short: answer or act, one line of context at most; at most one offer.
- Commit and push only when asked; confirm in plain words, no commit hashes or graph-rebuild notices.
- For a substantive change (new plot or tool, a finding), ask whether to update
  `../notes/STATUS.md` (Plotting section) before suggesting a commit. Small changes: don't ask.
- Settings are Julia keyword values or assignments, never `--flag` syntax.
- Noteworthy results (numbers, comparisons, findings that go in STATUS.md or a reply) come from
  code that is saved and rerunnable: a function in `plotter.jl` or a notebook cell, reading the
  run files. Never from scratch scripts, scratchpad PNGs or numbers read off a plot. If a number
  was read off a plot, say so and add the computing cell. Write findings to STATUS.md only
  after the cell has been run, and name the cell or function there.
