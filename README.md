# Monsoon convection in Breeze.jl

EKAMSAT Arabian Sea monsoon convection in [Breeze.jl](https://github.com/NumericalEarth/Breeze.jl),
started from an idealized sounding. The project began as a translation of a CM1 case
(`cm1/`; see `notes/cm1_migration.md`).

## Quick start

```sh
julia --project -e 'using Pkg; Pkg.instantiate()'
julia --project setup_precompile.jl
mkdir -p run/exp && cp monsoon_convection.jl run/exp/   # edit the settings at the top of the copy
cd run/exp && julia --project=../.. monsoon_convection.jl
```

Each experiment runs from its own copy of `monsoon_convection.jl`; its settings block is the whole
configuration. On a GPU cluster, submit with `sbatch monsoon_job.sh run/exp` after the one-time setup.

## Documentation

- [Setup and compiling](docs/setup.md): laptop and cluster
- [Running the model](docs/running.md): settings, output, restarts, new experiments
- [Troubleshooting](docs/troubleshooting.md)
- [Reference](docs/reference.md): files, domain and resources, changes to Breeze defaults, glossary
- [`notes/`](notes/): status and design notes
