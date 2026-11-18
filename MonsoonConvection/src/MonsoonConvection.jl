"""
    MonsoonConvection

Reusable machinery for the Breeze.jl translation of the CM1 (r21.1) EKAMSAT Arabian Sea
monsoon-convection case (adapted from CM1 `cpm_RadConvEquil`). See `../monsoon_convection.jl`
for the CM1 → Breeze mapping.

Everything that is experiment-specific (the sounding, initial conditions, grid size, run
length) is passed in as *values*, so that new experiments reuse this package's precompiled
code. In particular the sounding is a [`Sounding`](@ref) of `Vector{Float64}`s: its length and
values never change any type, and the forcing kernels read the geostrophic wind from a
precomputed `Field`, never from the sounding itself.
"""
module MonsoonConvection

export Sounding, read_cm1_sounding, build_model, set_initial_conditions!,
       build_simulation, restore_latest_checkpoint!, run_simulation!,
       sedimentation_rate_profile

using Breeze
using Breeze: BulkDrag, BulkSensibleHeatFlux, BulkVaporFlux
using Oceananigans
using Oceananigans.Units
using Oceananigans.Grids: znodes, znode
using Oceananigans.TimeSteppers: update_state!
using Oceananigans.Architectures: on_architecture
using Oceananigans.TurbulenceClosures: closure_required_tracers
using Oceananigans.AbstractOperations: KernelFunctionOperation, @at
using Oceananigans.Advection: cell_advection_timescale
using Oceananigans.Operators: Δzᶜᶜᶠ
using Breeze.AtmosphereModels: moisture_prognostic_name, prognostic_field_names,
                               dynamics_density, thermodynamic_density, specific_field_name
using Oceananigans.TurbulenceClosures: AbstractScalarDiffusivity, ExplicitTimeDiscretization,
                                       diffusive_flux_z, viscous_flux_uz, viscous_flux_vz
using Oceananigans.Models: BoundaryConditionOperation

using NCDatasets  # required for RRTMGP lookup tables
using RRTMGP
using CloudMicrophysics   # with SpecialFunctions, loads Breeze's one-moment microphysics extension
using CloudMicrophysics.Parameters: CloudLiquid, CloudIce
using SpecialFunctions

using Logging
using PrecompileTools
using Printf
using Random
using Statistics

#####
##### Sounding
#####

"""
    Sounding(p₀, z, θ, r, u, v)

Environmental profile on heights `z` (m, increasing) of potential temperature `θ` (K),
water-vapor mixing ratio `r` (kg/kg) and wind `u`, `v` (m/s), with surface pressure `p₀` (Pa).
Profiles are interpolated linearly in `z` and held constant beyond the end points, as CM1 does.
"""
struct Sounding
    p₀ :: Float64
    z  :: Vector{Float64}
    θ  :: Vector{Float64}
    r  :: Vector{Float64}
    u  :: Vector{Float64}
    v  :: Vector{Float64}

    function Sounding(p₀, z, θ, r, u, v)
        n = length(z)
        all(length(q) == n for q in (θ, r, u, v)) ||
            throw(ArgumentError("sounding profiles must all have the same length as z"))
        issorted(z) || throw(ArgumentError("sounding heights z must be increasing"))
        return new(p₀, z, θ, r, u, v)
    end
end

function interpolate_profile(zs, vs, z)
    z ≤ zs[1] && return vs[1]
    for n in 1:length(zs)-1
        if z ≤ zs[n+1]
            return vs[n] + (vs[n+1] - vs[n]) * (z - zs[n]) / (zs[n+1] - zs[n])
        end
    end
    return vs[end]
end

θ̄(s::Sounding, z) = interpolate_profile(s.z, s.θ, z)
q̄ᵗ(s::Sounding, z) = (r = interpolate_profile(s.z, s.r, z); r / (1 + r)) # mixing ratio → specific humidity
ū(s::Sounding, z) = interpolate_profile(s.z, s.u, z)
v̄(s::Sounding, z) = interpolate_profile(s.z, s.v, z)

"""
    read_cm1_sounding(path)

Read a CM1 `isnd = 7` `input_sounding` file. The first line holds surface pressure (hPa),
θ (K) and qv (g/kg); the remaining lines hold z (m), θ (K), qv (g/kg), u and v (m/s).
The surface values are prepended at z = 0, with the wind of the lowest level.
"""
function read_cm1_sounding(path)
    rows = [parse.(Float64, split(line)) for line in eachline(path) if !isempty(strip(line))]
    p_hPa, θ₀, qv₀ = rows[1]
    levels = rows[2:end]
    z = [0.0; [row[1] for row in levels]]
    θ = [θ₀;  [row[2] for row in levels]]
    r = [qv₀; [row[3] for row in levels]] ./ 1000
    u = [levels[1][4]; [row[4] for row in levels]]
    v = [levels[1][5]; [row[5] for row in levels]]
    return Sounding(100p_hPa, z, θ, r, u, v)
end

#####
##### Grid
#####

"""
    cm1_z_faces()

CM1 `stretch_z = 1` with `dz_bot = 50`, `dz_top = 500`, `ztop = 28000`: Δz grows linearly
from 50 m at the surface to 500 m at 5 km (19 cells), then is uniform 500 m to 28 km
(46 cells). Reproduces the `zf` column of `cm1.print.out` exactly.
"""
function cm1_z_faces()
    Δz_stretched = range(50, 500, length=20)[1:19]
    return vcat(0, cumsum(Δz_stretched), 5500:500:28000)
end

#####
##### Forcing kernels
#####

# CM1 lspgrad = 1: pressure gradient in geostrophic balance with the initial wind,
#   ∂u/∂t = … + f (v - vᵍ),   ∂v/∂t = … - f (u - uᵍ).
@inline geostrophic_u_forcing(i, j, k, grid, clock, model_fields, p) =
    @inbounds - p.ρᵣ[i, j, k] * p.f * p.vᵍ[1, 1, k]

@inline geostrophic_v_forcing(i, j, k, grid, clock, model_fields, p) =
    @inbounds + p.ρᵣ[i, j, k] * p.f * p.uᵍ[1, 1, k]

# External vapor source, Sᵛ(z) in kg kg⁻¹ s⁻¹: ∂(ρqᵛ)/∂t = … + ρᵣ Sᵛ, with no heating.
@inline vapor_source_forcing(i, j, k, grid, clock, model_fields, p) =
    @inbounds p.ρᵣ[i, j, k] * p.Sᵛ[1, 1, k]

"""
CM1 `irdamp` damping profile: sin²(π/2 × (z - bottom) / (top - bottom)) above `bottom`.
"""
struct SinSquaredMask{FT}
    bottom :: FT
    top :: FT
end

@inline (m::SinSquaredMask)(x, y, z) =
    ifelse(z > m.bottom, sin(π / 2 * (z - m.bottom) / (m.top - m.bottom))^2, zero(z))

# Sponge relaxation of ρu, ρv, ρθ toward the initial state (CM1 irdamp = 1), used when
# sponge_variables = :all. p.target is a (Nothing, Nothing, Center) column of the initial values.
@inline sponge_strength(i, j, k, grid, p) = p.rate * p.mask(0, 0, znode(i, j, k, grid, Center(), Center(), Center()))

@inline sponge_ρu(i, j, k, grid, clock, model_fields, p) =
    @inbounds - sponge_strength(i, j, k, grid, p) * (model_fields.ρu[i, j, k] - p.target[1, 1, k])

@inline sponge_ρv(i, j, k, grid, clock, model_fields, p) =
    @inbounds - sponge_strength(i, j, k, grid, p) * (model_fields.ρv[i, j, k] - p.target[1, 1, k])

@inline sponge_ρθ(i, j, k, grid, clock, model_fields, p) =
    @inbounds - sponge_strength(i, j, k, grid, p) * (model_fields.ρθ[i, j, k] - p.target[1, 1, k])

@inline function tropical_ozone(z)
    troposphere_O₃ = 30e-9 * (1 + 0.5 * z / 10_000)
    zˢᵗ = 25e3
    Hˢᵗ = 5e3
    stratosphere_O₃ = 8e-6 * exp(-((z - zˢᵗ) / Hˢᵗ)^2)
    χˢᵗ = 1 / (1 + exp(-(z - 15e3) / 2))
    return troposphere_O₃ * (1 - χˢᵗ) + stratosphere_O₃ * χˢᵗ
end

#####
##### Model
#####
#
# Where the grid and physics are specified
# -----------------------------------------
# build_model below is the one place that defines the grid and the physics:
#   GRID SPECIFICATION     RectilinearGrid: size, extent, halo, vertical faces,
#                          topology (periodic laterally, bounded vertically)
#   PHYSICS SPECIFICATION  reference state, Coriolis + geostrophic forcing, sponge,
#                          surface fluxes, radiation, microphysics, turbulence closure,
#                          advection schemes
#
# Two kinds of change:
#  • Parameter values (Δx, z_faces, SST, CO₂, sponge depth, ...) are keyword arguments
#    of build_model. Set them from the driver (monsoon_convection.jl); no recompile.
#    To expose a new parameter, add a keyword here once (one recompile), then vary it
#    freely from the driver.
#  • Changing a scheme or its type (e.g. a new microphysics option, a different closure
#    or advection scheme, a new forcing function) means editing
#    this file. That recompiles the package: rerun
#        julia --project setup_precompile.jl
#    so the precompile workload is rebuilt before the next production run.
#
# Experiment inputs (sounding, initial conditions) do NOT go here; they belong in the
# driver. See the comments there.

"""
    build_model(sounding::Sounding; arch=CPU(), Nx, Ny, kw...)

Build the `AtmosphereModel` for the CM1 monsoon-convection case. The float type is
`Oceananigans.defaults.FloatType` at call time. Keyword arguments (CM1 namelist values
by default) are values, not types, so changing them reuses the precompiled code.
"""
function build_model(sounding::Sounding;
                     arch = CPU(),
                     Nx, Ny,
                     Δx = 500, Δy = Δx,                 # CM1 dx, dy
                     z_faces = cm1_z_faces(),           # CM1 stretch_z = 1
                     sea_surface_temperature = 301.0,   # CM1 tsk0 (oceanmodel = 1: fixed SST)
                     gustiness = 1,
                     coriolis_parameter = 2.53252496e-5, # CM1 fcor (10°N)
                     geostrophic_bottom = 0.0,          # m; below it the geostrophic wind (the pressure
                                                        # gradient) is held at its value there
                     vapor_source_rate = 0.0,           # kg kg⁻¹ s⁻¹, constant and horizontally uniform,
                     vapor_source_layer = (0.0, 0.0),   # between these heights (m); vapor only, no heating
                     sponge_bottom = 20000,             # CM1 zd
                     sponge_rate = 1/300,               # CM1 rdalpha, s⁻¹
                     sponge_variables = :w,             # :w (CM1 irdamp = 2) or :all (u, v, w, θ; irdamp = 1)
                     surface_albedo = 0.08,             # from cm1.print.out
                     solar_constant = 650.83,           # perpetual sun, from cm1.print.out
                     cos_zenith = 0.6360782,
                     CO₂ = 387.75e-6,
                     radiation_interval = 300,          # CM1 dtrad
                     maximum_diffusivity = 100,         # m² s⁻¹, cap on the TKE closure's K (see below)
                     bounded_scalar_advection = true,   # bounds-preserving WENO for all scalars (see below)
                     microphysics = :one_moment,        # :one_moment or :p3 (see below)
                     pressure_solver_float_type = nothing) # precision of the pressure solve, for a Breeze
                                                        # with AnelasticDynamics(...; pressure_solver_float_type);
                                                        # nothing: Breeze's default

    FT = Oceananigans.defaults.FloatType
    s = sounding
    Nz = length(z_faces) - 1

    #####
    ##### GRID SPECIFICATION (CM1 &param0, &param1, &param6, wbc/ebc/sbc/nbc = 1)
    #####

    grid = RectilinearGrid(arch; size = (Nx, Ny, Nz), halo = (5, 5, 5),
                           x = (0, Nx * Δx), y = (0, Ny * Δy), z = z_faces,
                           topology = (Periodic, Periodic, Bounded))

    #####
    ##### PHYSICS SPECIFICATION (everything from here to the AtmosphereModel call)
    #####

    constants = ThermodynamicConstants()

    # Hydrostatic reference state from the sounding's θ and qᵛ
    reference_state = ReferenceState(grid, constants;
                                     base_pressure = s.p₀,
                                     potential_temperature = z -> θ̄(s, z),
                                     vapor_mass_fraction = z -> q̄ᵗ(s, z))

    dynamics = isnothing(pressure_solver_float_type) ? AnelasticDynamics(reference_state) :
               AnelasticDynamics(reference_state; pressure_solver_float_type)

    # Coriolis and geostrophic forcing (CM1 icor = 1, lspgrad = 1)
    coriolis = FPlane(f = coriolis_parameter)

    zᶜ = Array(znodes(grid, Center()))
    uᵍ = Field{Nothing, Nothing, Center}(grid)
    vᵍ = Field{Nothing, Nothing, Center}(grid)
    set!(uᵍ, reshape(FT[ū(s, max(z, geostrophic_bottom)) for z in zᶜ], 1, 1, Nz))
    set!(vᵍ, reshape(FT[v̄(s, max(z, geostrophic_bottom)) for z in zᶜ], 1, 1, Nz))

    geostrophic_parameters = (; ρᵣ = reference_state.density, f = FT(coriolis_parameter), uᵍ, vᵍ)
    ρu_forcing = Forcing(geostrophic_u_forcing; discrete_form=true, parameters=geostrophic_parameters)
    ρv_forcing = Forcing(geostrophic_v_forcing; discrete_form=true, parameters=geostrophic_parameters)

    # External vapor source in vapor_source_layer (zero for the control)
    Sᵛ = Field{Nothing, Nothing, Center}(grid)
    z₁, z₂ = vapor_source_layer
    set!(Sᵛ, reshape(FT[vapor_source_rate * (z₁ ≤ z < z₂) for z in zᶜ], 1, 1, Nz))
    ρqᵛ_forcing = Forcing(vapor_source_forcing; discrete_form=true, parameters=(; ρᵣ = reference_state.density, Sᵛ))

    # Upper sponge above sponge_bottom, rate sponge_rate × sin² ramp:
    #   :w   damps w toward 0 (CM1 irdamp = 2)
    #   :all also relaxes ρu, ρv, ρθ toward the initial sounding (CM1 irdamp = 1). On the full
    #        domain, an instability grew in the top cell (T spread doubling every ~100 s) that
    #        damping w alone at 1/300 s did not stop.
    mask = SinSquaredMask(FT(sponge_bottom), FT(last(z_faces)))
    ρw_sponge = Relaxation(rate = sponge_rate, mask = mask)

    forcing = if sponge_variables === :w
        (; ρu=ρu_forcing, ρv=ρv_forcing, ρw=ρw_sponge)
    elseif sponge_variables === :all
        ρᵣ = vec(Array(interior(reference_state.density)))
        column(values) = (f = Field{Nothing, Nothing, Center}(grid); set!(f, reshape(FT.(values), 1, 1, Nz)); f)
        ρu₀ = column(ρᵣ .* ū.(Ref(s), zᶜ))
        ρv₀ = column(ρᵣ .* v̄.(Ref(s), zᶜ))
        ρθ₀ = column(ρᵣ .* θ̄.(Ref(s), zᶜ))
        sponge(f, target) = Forcing(f; discrete_form=true, parameters=(; rate=FT(sponge_rate), mask, target))
        (; ρu=(ρu_forcing, sponge(sponge_ρu, ρu₀)), ρv=(ρv_forcing, sponge(sponge_ρv, ρv₀)),
           ρw=ρw_sponge, ρθ=sponge(sponge_ρθ, ρθ₀))
    else
        throw(ArgumentError("sponge_variables must be :w or :all, got $sponge_variables"))
    end
    forcing = merge(forcing, (; ρqᵛ = ρqᵛ_forcing))   # ρqᵛ: the prognostic vapor (one-moment and P3)

    # Bulk surface fluxes over fixed SST (CM1 sfcmodel = 1, oceanmodel = 1)
    Tˢ = sea_surface_temperature
    coefficient = PolynomialCoefficient()
    flux_kw = (; coefficient, gustiness, surface_temperature = Tˢ)

    boundary_conditions = (ρu  = FieldBoundaryConditions(bottom = BulkDrag(; flux_kw...)),
                           ρv  = FieldBoundaryConditions(bottom = BulkDrag(; flux_kw...)),
                           ρE  = FieldBoundaryConditions(bottom = BulkSensibleHeatFlux(; flux_kw...)),
                           ρqᵗ = FieldBoundaryConditions(bottom = BulkVaporFlux(; flux_kw...)))

    # Radiation (CM1 radopt = 2: RRTMG, no diurnal cycle)
    background_atmosphere = BackgroundAtmosphere(; CO₂, CH₄ = 1650e-9, N₂O = 306e-9, O₃ = tropical_ozone)

    radiation = RadiativeTransferModel(grid, AllSkyOptics(), constants;
                                       surface_temperature = Tˢ,
                                       surface_albedo,
                                       solar_constant,
                                       solar_position = FixedCosineZenith(cos_zenith),
                                       background_atmosphere,
                                       schedule = TimeInterval(radiation_interval),
                                       liquid_effective_radius = ConstantRadiusParticles(10e-6),
                                       ice_effective_radius = ConstantRadiusParticles(30e-6))

    # Microphysics. CM1 used ptype = 5 (Morrison 2-moment with ice). Breeze's P3 is the closest,
    # but not production ready; the default is Breeze's mixed-phase one-moment scheme
    # (CloudMicrophysics.jl): non-equilibrium cloud liquid and cloud ice, rain and snow.
    #
    # Built directly on `arch`: Breeze 0.11.3 and 0.12.0 embed the microphysics
    # in the surface-flux boundary conditions (energy-flux conversion, stability-dependent bulk
    # coefficient) *before* AtmosphereModel moves the microphysics to the GPU, so those boundary
    # conditions kept CPU lookup tables (P3) and GPU kernels failed with "not isbits". Moving the
    # microphysics first makes both share the device copy; on CPU this is a no-op. Breeze issue
    # #1051, fixed on main by PR #1076 (2026-10-14, after 0.12.0); drop this once a release has it.
    microphysics = on_architecture(arch, microphysics_scheme(microphysics, FT))

    # PBL turbulence (CM1 ipbl = 2, no LES subgrid model)
    #
    # The closure's mixing length is ℓ = min(z, Cᴺ√e/N): where N² ≤ 0 it becomes the height above
    # the ground, so a locally unstable layer aloft (e.g. near 20 km) gets ℓ ~ 20 km and
    # K = Sᵘ ℓ √e ~ 10⁴–10⁵ m² s⁻¹, which ran away and ended in NaN on the full GPU domain.
    # CM1's PBL scheme instead limits the mixing length (l_inf = 75 m, i.e. K ≲ 50 m² s⁻¹).
    # Breeze has no mixing-length limit, so cap the diffusivities; maxima in normal runs are
    # ~40 m² s⁻¹, so the cap only acts on a runaway.
    closure = TKEBasedTurbulenceClosure(; maximum_viscosity = maximum_diffusivity,
                                          maximum_tracer_diffusivity = maximum_diffusivity,
                                          maximum_tke_diffusivity = maximum_diffusivity)

    # Scalar advection: WENO(5), by default with Zhang–Shu (2010) bounds (Oceananigans `bounds`,
    # experimental) on the specific quantity of every scalar, so that strong updrafts cannot
    # advect moisture, hydrometeors or numbers below 0 (negative values can make P3 return NaN;
    # the mixed-phase one-moment scheme has no negative-moisture correction).
    # Every scalar is named, because names missing from a scalar_advection NamedTuple fall back
    # to second-order Centered advection. At our CFL (0.7) the bounds are not strictly guaranteed
    # (that needs a total Courant number ≤ 5/18), as in Breeze's TC-world example.
    scalar_advection = if bounded_scalar_advection
        names = (:ρθ, moisture_prognostic_name(microphysics), prognostic_field_names(microphysics)...,
                 closure_required_tracers(closure)...)
        NamedTuple(name => WENO(order=5, bounds=map(FT, scalar_bounds(name))) for name in names)
    else
        WENO(order=5)
    end

    return AtmosphereModel(grid; dynamics, coriolis, microphysics, radiation, closure,
                           forcing, boundary_conditions, scalar_advection,
                           momentum_advection = WENO(order=5))
end

"""
    microphysics_scheme(name, FT)

The microphysics for `build_model(; microphysics = name)`:
- `:one_moment`: mixed-phase non-equilibrium one-moment microphysics (cloud liquid, cloud ice,
  rain, snow), as in Breeze's tests (`NonEquilibriumCloudFormation(CloudLiquid(), CloudIce())`).
- `:p3`: `P3Microphysics()`, the closest to CM1's ptype = 5.
"""
function microphysics_scheme(name::Symbol, FT)
    if name === :one_moment
        # The one-moment constructor lives in Breeze's CloudMicrophysics extension
        OneMoment = Base.get_extension(Breeze, :BreezeCloudMicrophysicsExt).OneMomentCloudMicrophysics
        return OneMoment(FT; cloud_formation = NonEquilibriumCloudFormation(CloudLiquid(FT), CloudIce(FT)))
    elseif name === :p3
        return P3Microphysics()
    end
    throw(ArgumentError("microphysics must be :one_moment or :p3, not :$name"))
end

"""
    scalar_bounds(name)

Bounds of the specific quantity advected for the density-weighted scalar `name`:
mass fractions (`ρq*`) in [0, 1], numbers per kg (`ρn*`) in [0, 1e20], rime volume
(`ρbᶠ`, m³/kg) in [0, 1], TKE (`ρe`, m²/s²) in [0, 1e6] and liquid-ice potential
temperature (`ρθ`, K) in [150, 2000]. The upper bounds are physical maxima or very loose,
so the limiter acts essentially only at the lower bound. They must never be crossed by
sources, or the limiter misbehaves.
"""
function scalar_bounds(name::Symbol)
    str = string(name)
    name === :ρθ             && return (150, 2000)
    name === :ρe             && return (0, 1e6)
    name === :ρbᶠ            && return (0, 1)
    startswith(str, "ρq")    && return (0, 1)
    startswith(str, "ρn")    && return (0, 1e20)
    throw(ArgumentError("no advection bounds defined for scalar $name"))
end

"""
    set_initial_conditions!(model, sounding; δθ=0.25, seed=2023)

CM1 `isnd = 7`, `irandp = 1` initialization: the sounding plus ±`δθ` K random θ
perturbations. Experiments may instead call `set!(model; ...)` with their own functions.

Note the variables `set!` expects: `θ` is the liquid-ice potential temperature (equal to
the potential temperature while the air is unsaturated), and `qᵗ` is the total-water
*specific humidity* qᵗ = r / (1 + r), not the mixing ratio r used in the sounding.
"""
function set_initial_conditions!(model, s::Sounding; δθ = 0.25, seed = 2023)
    Random.seed!(seed)
    set!(model; θ  = (x, y, z) -> θ̄(s, z) + δθ * (2rand() - 1),
                qᵗ = (x, y, z) -> q̄ᵗ(s, z),
                u  = (x, y, z) -> ū(s, z),
                v  = (x, y, z) -> v̄(s, z))
    return model
end

#####
##### Simulation and output
#####

# NetCDF variable names: plain ASCII, so they are easy to use from Python, MATLAB, ncview.
# Unicode superscripts are folded to letters (ᶜˡ → cl), ρ → rho_, θ → theta.
function netcdf_name(name)
    str = Base.Unicode.normalize(string(name); compat = true)
    str = replace(str, "ρ" => "rho_", "θ" => "theta", "²" => "2")
    return Symbol(map(c -> isascii(c) ? c : '_', str))
end

const hydrometeors = Dict("cl" => "cloud liquid", "r" => "rain", "i" => "ice (total)",
                          "l" => "liquid (total)", "ci" => "cloud ice", "sn" => "snow",
                          "f" => "rime on ice", "wi" => "liquid water on ice")

# Vertical-flux variables: F_<var>_<kind> and the resolved covariances w<q> of water mass fractions.
# All kinematic (per unit mass of air) and upward-positive: momentum m2 s-2, θ K m s-1, q kg kg-1 m s-1.
const flux_kinds = Dict("sgs" => "subgrid (closure) vertical flux of",
                        "sfc" => "surface boundary-condition flux of",
                        "sed" => "sedimentation flux (q times fall speed, negative downward) of")
water_name(suffix) = suffix == "v" ? "water vapor mass fraction" : get(hydrometeors, suffix, suffix) * " mass fraction"
function flux_attributes(name::Symbol)
    str = string(name)
    if startswith(str, "F_")
        _, var, kind = split(str, "_"; limit = 3)
        units = var in ("u", "v") ? "m2 s-2" : var == "theta" ? "K m s-1" : "kg kg-1 m s-1"
        what = var == "u" ? "eastward momentum" : var == "v" ? "northward momentum" :
               var == "theta" ? "liquid-ice potential temperature" : water_name(var[2:end])
        return Dict("long_name" => "$(flux_kinds[kind]) $what", "units" => units)
    elseif startswith(str, "wq") && name ∉ (:wqv,)
        return Dict("long_name" => "resolved vertical flux <w'q'> of $(water_name(str[3:end]))",
                    "units" => "kg kg-1 m s-1")
    end
    return nothing
end

function netcdf_attributes(name::Symbol)
    known = Dict(:u     => ("eastward wind", "m s-1"),
                 :v     => ("northward wind", "m s-1"),
                 :w     => ("upward wind", "m s-1"),
                 :theta => ("liquid-ice potential temperature", "K"),
                 :T     => ("temperature", "K"),
                 :qv    => ("water vapor mass fraction (specific humidity)", "kg kg-1"),
                 :bf    => ("rime volume per mass of moist air", "m3 kg-1"),
                 :radiative_flux_divergence => ("radiative flux divergence (heating rate × ρ cp)", "W m-3"),
                 :w2    => ("vertical velocity variance", "m2 s-2"),
                 :wu    => ("resolved vertical flux of eastward momentum <w'u'>", "m2 s-2"),
                 :wv    => ("resolved vertical flux of northward momentum <w'v'>", "m2 s-2"),
                 :wtheta => ("resolved vertical flux of liquid-ice potential temperature <w'theta'>", "K m s-1"),
                 :wqv   => ("resolved vertical flux of water vapor <w'qv'>", "kg kg-1 m s-1"))
    haskey(known, name) && return Dict("long_name" => known[name][1], "units" => known[name][2])
    flux = flux_attributes(name)
    isnothing(flux) || return flux

    str = string(name)
    kind, suffix = str[1], str[2:end]
    hydrometeor = get(hydrometeors, suffix, suffix)
    kind == 'q' && return Dict("long_name" => "$hydrometeor mass fraction", "units" => "kg kg-1")
    kind == 'n' && return Dict("long_name" => "$hydrometeor number per mass of moist air", "units" => "kg-1")
    return Dict("long_name" => "microphysics variable $str")
end

# Microphysics output: the diagnostic mass fractions (q*), numbers per mass (n*) and rime
# volume (bf). Density-weighted prognostics (ρ*) are in the checkpoints, and the
# sedimentation velocities (w*) are internal, so neither is written to NetCDF.
function microphysics_outputs(model)
    fields = model.microphysical_fields
    keep = filter(name -> !startswith(string(name), "ρ") && !startswith(string(name), "w"), keys(fields))
    return NamedTuple(name => fields[name] for name in keep)
end

ascii_outputs(outputs) = NamedTuple(netcdf_name(name) => outputs[name] for name in keys(outputs))

# F_*_sfc: the surface fluxes are the bulk boundary conditions (BulkDrag, BulkSensibleHeatFlux, BulkVaporFlux),
# which Breeze evaluates inline in the tendency kernels and never stores. `BoundaryConditionOperation`
# evaluates the same boundary condition on demand, in the ρ-weighted units of the prognostic field
# (ρu: kg m-1 s-2, ρθ: K kg m-2 s-1, ρqᵛ: kg m-2 s-1). Dividing by the lowest-level density gives
# kinematic fluxes in the units of the profiles' ⟨w′a′⟩ (but boundary conditions, not covariances; upward-positive, as the boundary condition
# value is the tendency of the lowest cell times Δz). They are located on the bottom z face, where the
# resolved fluxes vanish, so the total flux profile is the surface flux at z = 0 and the resolved flux above. u* follows offline: (F_u_sfc² + F_v_sfc²)^(1/4) at centers.
@inline kinematic_surface_flux(i, j, k, grid, J, ρ) = @inbounds J[i, j, 1] / ρ[i, j, 1]

function surface_fluxes(model)
    ρ = dynamics_density(model.dynamics)
    kinematic(LX, LY, ρa) = KernelFunctionOperation{LX, LY, Face}(kinematic_surface_flux, model.grid,
                                BoundaryConditionOperation(ρa, :bottom, model), ρ)
    return ascii_outputs((; F_u_sfc = kinematic(Face, Center, model.momentum.ρu),
                            F_v_sfc = kinematic(Center, Face, model.momentum.ρv),
                            F_θ_sfc = kinematic(Center, Center, thermodynamic_density(model.formulation)),
                            F_qᵛ_sfc = kinematic(Center, Center, model.moisture_density)))
end

# F_*_sgs: the subgrid (closure) vertical flux, upward and kinematic, on the z faces. It comes from the
# closure's own flux interface (`diffusive_flux_z`, `viscous_flux_uz`, `viscous_flux_vz`), called as the
# tendency kernels call them but with ExplicitTimeDiscretization: TKEBasedTurbulenceClosure is vertically
# implicit, so with its own discretization the explicit flux is zero at interior faces and the flux exists
# only inside the tridiagonal solve. Because the closure supplies the flux, a different diffusivity closure
# (Smagorinsky, AMD, ...) works unchanged. A closure that is not an AbstractScalarDiffusivity (a nonlocal
# or mass-flux scheme) would silently return zero from the fallback methods, so it is an error until a
# method for its flux is written here. Breeze multiplies the flux by the interpolated density, which a
# kinematic flux does not need. The flux is zeroed at the bottom and top faces: there it is the boundary
# condition (F_*_sfc) or zero.
@inline interior_face(k, grid) = 1 < k < size(grid, 3) + 1

@inline sgs_flux_u(i, j, k, grid, closure, K, clock, fields) =
    ifelse(interior_face(k, grid),
           viscous_flux_uz(i, j, k, grid, ExplicitTimeDiscretization(), closure, K, clock, fields, nothing), zero(grid))
@inline sgs_flux_v(i, j, k, grid, closure, K, clock, fields) =
    ifelse(interior_face(k, grid),
           viscous_flux_vz(i, j, k, grid, ExplicitTimeDiscretization(), closure, K, clock, fields, nothing), zero(grid))
@inline sgs_flux_c(i, j, k, grid, closure, K, id, c, clock, fields) =
    ifelse(interior_face(k, grid),
           diffusive_flux_z(i, j, k, grid, ExplicitTimeDiscretization(), closure, K, id, c, clock, fields, nothing), zero(grid))

# F_*_sed: the sedimentation flux ⟨q w_fall⟩ of each sedimenting hydrometeor, kinematic, negative downward.
# Sedimentation is advection with the fall speed: Breeze adds it to w in the hydrometeor's own advection
# (`model.sedimentation`). The fall speed at face k belongs to cell k (the cell above the face), so the
# flux at face k is q[k] w_fall[k], an upwind estimate (Breeze uses its advection scheme). At z = 0 it is
# the precipitation flux leaving the domain (kg m-2 s-1 after multiplying by ρ); the top face is zero.
@inline sed_flux(i, j, k, grid, w, q) = ifelse(k <= size(grid, 3), @inbounds(q[i, j, k] * w[i, j, k]), zero(grid))

# The water mass fractions that have fluxes: name => (specific field, scalar id in the closure). Vapor is
# the closure's moisture scalar (id 2); each microphysical mass fraction ρq* follows at id 2 + position.
function water_species(model)
    names = prognostic_field_names(model.microphysics)
    species = Pair{Symbol, Any}[:qᵛ => (specific_humidity(model), 2)]
    for (i, name) in enumerate(names)
        startswith(string(name), "ρq") || continue
        field = model.microphysical_fields[specific_field_name(name)]
        push!(species, specific_field_name(name) => (field, i + 2))
    end
    return species
end

function subgrid_fluxes(model, u, v, θ)
    closure = model.closure
    closure isa AbstractScalarDiffusivity || error("""subgrid_fluxes: no flux diagnostic for $(typeof(closure)).
        The closure fluxes are taken from diffusive_flux_z and viscous_flux_{u,v}z, which only diffusivity closures
        (AbstractScalarDiffusivity) define; a nonlocal closure needs its own method here.""")
    K, clock, fields, grid = model.closure_fields, model.clock, Oceananigans.fields(model), model.grid
    F(LX, LY, f, args...) = Average(KernelFunctionOperation{LX, LY, Face}(f, grid, args...), dims=(1, 2))
    fluxes = (; F_u_sgs = F(Face, Center, sgs_flux_u, closure, K, clock, fields),
                F_v_sgs = F(Center, Face, sgs_flux_v, closure, K, clock, fields),
                F_θ_sgs = F(Center, Center, sgs_flux_c, closure, K, Val(1), θ, clock, fields))
    for (name, (c, id)) in water_species(model)
        fluxes = merge(fluxes, NamedTuple{(Symbol("F_", name, "_sgs"),)}((F(Center, Center, sgs_flux_c, closure, K, Val(id), c, clock, fields),)))
    end
    return ascii_outputs(fluxes)
end

# sedimentation fluxes: profiles (horizontal means) and, for the surface file, the maps at the bottom face
function sedimentation_fluxes(model; average = true)
    out = NamedTuple()
    for (name, condensate) in pairs(model.sedimentation)
        op = KernelFunctionOperation{Center, Center, Face}(sed_flux, model.grid, condensate.velocity, condensate.specific_humidity)
        flux = average ? Average(op, dims=(1, 2)) : op
        out = merge(out, NamedTuple{(Symbol("F_", specific_field_name(name), "_sed"),)}((flux,)))
    end
    return ascii_outputs(out)
end

# Resolved vertical fluxes ⟨a′w′⟩, a′ and w′ deviations from the instantaneous horizontal mean, in two
# passes: the mean Fields first, then the average of the product of deviations. ⟨aw⟩ - ⟨a⟩⟨w⟩ would
# lose digits to cancellation (θ ≈ 300 K, θ′ ≈ 0.1 K). The mean Fields are recomputed whenever the
# flux is evaluated. The fluxes are on the z faces, where w lives and the flux divergence ∂ₖ⟨w′a′⟩ is
# taken to cell centers; a is interpolated to the faces. They vanish at the bottom and top faces (w = 0).
# The closure (subgrid) flux is the separate F_*_sgs, and sedimentation F_*_sed.
function resolved_fluxes(model, u, v, w, θ)
    deviation(a) = a - Field(Average(a, dims=(1, 2)))
    w′ = deviation(w)
    flux(a) = Average(w′ * deviation(a), dims=(1, 2))   # a binary operation sits at its first operand's location: w faces
    fluxes = (; wu = flux(u), wv = flux(v), wθ = flux(θ))
    for (name, (c, _)) in water_species(model)          # vapor and every water mass fraction: ⟨w′q′⟩
        fluxes = merge(fluxes, NamedTuple{(Symbol("w", name),)}((flux(c),)))
    end
    return ascii_outputs(fluxes)
end

# All the flux profiles for `_profiles.nc`; `build_simulation(...; flux_outputs = false)` skips them, so that
# none of these operations is built, evaluated or stored.
flux_profiles(model, u, v, w, θ) =
    merge(resolved_fluxes(model, u, v, w, θ), subgrid_fluxes(model, u, v, θ), sedimentation_fluxes(model))

#####
##### Sedimentation in the time-step limit
#####

# Breeze sediments each hydrometeor by adding its fall speed to w in that field's advection, but
# the time-step wizard limits Δt with u, v, w only. Dense rimed ice (P3) falls 10–20 m/s, so in the
# 50 m lowest cell at Δt ≈ 8 s the fall Courant number exceeds 1 (explicit WENO is then unstable).

# P3: cloud, rain and ice, mass- and number-weighted; one-moment: wᶜˡ, wʳ, cloud ice and snow
const fall_speed_names = (:wᶜˡ, :wⁿᶜˡ, :wʳ, :wⁿʳ, :wⁱ, :wⁿⁱ, :wᶜⁱ, :wˢⁿ)

@inline fastest_fall(i, j, k, w, ::Tuple{}) = zero(eltype(w))
@inline fastest_fall(i, j, k, w, fall::Tuple) =
    @inbounds max(abs(w[i, j, k] + fall[1][i, j, k]), fastest_fall(i, j, k, w, Base.tail(fall)))

@inline sedimentation_rate(i, j, k, grid, w, fall) = fastest_fall(i, j, k, w, fall) / Δzᶜᶜᶠ(i, j, k, grid)

"""
    sedimentation_rate_profile(model)

Field of the per-level maximum over x, y of max |w + w_fall| / Δz (1/s), over the microphysics'
fall speeds (`fall_speed_names` present in the model), at w faces. Times Δt it is the
largest vertical Courant number of any sedimenting field. `compute!` it before use.
"""
function sedimentation_rate_profile(model)
    μ = model.microphysical_fields
    fall = Tuple(μ[name] for name in fall_speed_names if haskey(μ, name))
    rate = KernelFunctionOperation{Center, Center, Face}(sedimentation_rate, model.grid,
                                                        model.velocities.w, fall)
    return Field(Reduction(maximum!, rate, dims = (1, 2)))
end

"Advective timescale of the time-step wizard, also limited by the fall speeds."
struct SedimentationLimitedTimescale{P}
    rate :: P
end

function (τ::SedimentationLimitedTimescale)(model)
    compute!(τ.rate)
    return min(cell_advection_timescale(model), 1 / maximum(τ.rate))
end

"""
    build_simulation(model; stop_time, small_test=false, restart=false, wall_time_limit=Inf,
                     prefix="monsoon_convection", dir=".", ...)

Simulation with an adaptive time step (CM1 `dtl = 15`, `adapt_dt = 1`), a progress log,
NetCDF output (hourly mean profiles and lowest-level fields, CM1 `statfrq`; 3D fields every
`fields_interval`, CM1 `tapfrq`) and checkpoints for restarts (CM1 `rstfrq`).

- `stop_time` is the *total* simulated time in seconds, counted from the start of the
  original run, also for restarts.
- `wall_time_limit` (seconds of real time) stops the run cleanly; [`run_simulation!`](@ref)
  then writes a checkpoint so the run can be continued with a restart. Set it a little
  below the batch job's time limit.
- With `restart = true`, output is appended to the existing NetCDF files.
- With `sedimentation_cfl = true`, the time step is also limited by the fall speeds:
  max |w + w_fall| Δt / Δz ≤ `cfl` (see [`sedimentation_rate_profile`](@ref)).
"""
function build_simulation(model;
                          stop_time,
                          stop_iteration = Inf,
                          wall_time_limit = Inf,
                          small_test = false,
                          restart = false,
                          prefix = "monsoon_convection",
                          dir = ".",
                          Δt = 1,
                          cfl = 0.7,
                          max_Δt = 15,
                          progress_interval = small_test ? 10 : 100,
                          profiles_interval = 1hour,
                          surface_interval = 1hour,
                          fields_interval = small_test ? 30minutes : 1day,
                          checkpoint_interval = fields_interval,
                          sedimentation_cfl = false,
                          flux_outputs = true)     # vertical-flux diagnostics; false builds none of them (no cost)

    simulation = Simulation(model; Δt, stop_time, stop_iteration, wall_time_limit)
    timescale = sedimentation_cfl ? SedimentationLimitedTimescale(sedimentation_rate_profile(model)) :
                                    cell_advection_timescale
    conjure_time_step_wizard!(simulation; cfl, max_Δt, cell_advection_timescale = timescale)
    Oceananigans.Diagnostics.erroring_NaNChecker!(simulation)

    u, v, w = model.velocities
    θ = liquid_ice_potential_temperature(model)
    T = model.temperature
    qᵛ = specific_humidity(model)
    radiation = model.radiation
    Nz = size(model.grid, 3)

    wall_clock = Ref(time_ns())

    function progress(sim)
        elapsed = 1e-9 * (time_ns() - wall_clock[])
        OLR = mean(view(radiation.upwelling_longwave_flux, :, :, Nz+1))

        msg = @sprintf("Iter: %6d, t: %10s, Δt: %5.2f s, wall: %10s",
                       iteration(sim), prettytime(sim), sim.Δt, prettytime(elapsed))
        msg *= @sprintf(", max|u|: (%.1f, %.1f, %.1f) m/s, T ∈ [%.1f, %.1f] K, max(qᵛ): %.2f g/kg, OLR: %.1f W/m²",
                        maximum(abs, u), maximum(abs, v), maximum(abs, w),
                        minimum(T), maximum(T), 1e3 * maximum(qᵛ), OLR)
        @info msg

        wall_clock[] = time_ns()
        return nothing
    end

    add_callback!(simulation, progress, IterationInterval(progress_interval))

    # Thermodynamic and kinematic fields, plus hydrometeor mass fractions and numbers
    outputs = ascii_outputs(merge((; u, v, w, θ, T, qᵛ), microphysics_outputs(model)))

    profiles = NamedTuple(name => Average(outputs[name], dims=(1, 2)) for name in keys(outputs))
    profiles = merge(profiles, flux_outputs ? flux_profiles(model, u, v, w, θ) : NamedTuple(),
                     (radiative_flux_divergence = Average(radiation.flux_divergence, dims=(1, 2)),
                      w2 = Average(w^2, dims=(1, 2))))

    output_attributes(outs) = Dict(string(name) => netcdf_attributes(name) for name in keys(outs))
    global_attributes = Dict("title" => "CM1 monsoon-convection case (EKAMSAT) in Breeze.jl",
                             "source" => "MonsoonConvection.jl")

    netcdf_kw = (; dir, global_attributes, overwrite_files = !restart)

    simulation.output_writers[:profiles] =
        NetCDFWriter(model, profiles; netcdf_kw..., output_attributes = output_attributes(profiles),
                     filename = prefix * "_profiles.nc",
                     schedule = AveragedTimeInterval(profiles_interval))

    # lowest level, (x, y, 1): bulk surface fluxes and the precipitation (sedimentation) flux at the bottom face
    surface_outputs = flux_outputs ? merge(outputs, surface_fluxes(model), sedimentation_fluxes(model; average = false)) : outputs

    simulation.output_writers[:surface] =
        NetCDFWriter(model, surface_outputs; netcdf_kw..., output_attributes = output_attributes(surface_outputs),
                     filename = prefix * "_surface.nc",
                     indices = (:, :, 1),
                     schedule = TimeInterval(surface_interval))

    simulation.output_writers[:fields] =
        NetCDFWriter(model, outputs; netcdf_kw..., output_attributes = output_attributes(outputs),
                     filename = prefix * "_fields.nc",
                     schedule = TimeInterval(fields_interval))

    # Restart files (JLD2; only the latest is kept)
    simulation.output_writers[:checkpointer] = Checkpointer(model; dir,
                                                            schedule = TimeInterval(checkpoint_interval),
                                                            prefix = prefix * "_checkpoint",
                                                            cleanup = true)

    return simulation
end

"""
    restore_latest_checkpoint!(simulation, checkpoint = :latest)

Restart: restore `checkpoint`, by default the latest checkpoint in the simulation's output
directory, or a checkpoint file path (e.g. another run's spin-up), and recompute Δt from the CFL
condition. (The checkpointer does not save Δt; restarting with the initial Δt would ramp up again
at 10% per time-step-wizard update.)
"""
function restore_latest_checkpoint!(simulation, checkpoint = :latest)
    model = simulation.model
    set!(simulation; checkpoint)
    update_state!(model) # restored momentum → velocities, diagnostics
    wizard = simulation.callbacks[:time_step_wizard].func
    simulation.Δt = clamp(wizard.cfl * wizard.cell_advection_timescale(model), wizard.min_Δt, wizard.max_Δt)
    @info "Restarted at iteration $(iteration(simulation)), t = $(prettytime(simulation)), Δt = $(prettytime(simulation.Δt))"
    return simulation
end

"""
    run_simulation!(simulation)

Run to `stop_time` (or the wall-time limit) and always write a final checkpoint, so that
any run can be continued with a restart. Reports why the run stopped.
"""
function run_simulation!(simulation)
    run!(simulation; checkpoint_at_end = true)

    if simulation.model.clock.time >= simulation.stop_time
        @info "Reached stop time $(prettytime(simulation.stop_time)); final checkpoint written."
    elseif simulation.run_wall_time >= simulation.wall_time_limit
        @info "Wall-time limit reached at t = $(prettytime(simulation)); checkpoint written. " *
              "Continue with restart = true (same stop_time, from the same run directory)."
    end
    return simulation
end

#####
##### Precompile warm-up run
#####
#
# PrecompileTools runs this short "workload" while the package precompiles, so that the
# compiled code for everything it touches (model construction, initialization, time
# stepping, output, checkpointing, restart) is cached and need not be compiled at run time.

# Only the types matter for precompilation, so a synthetic sounding suffices.
workload_sounding() = Sounding(101000.0,
                               [0.0, 1000.0, 20000.0, 40000.0],
                               [300.0, 303.0, 400.0, 1000.0],
                               [0.02, 0.015, 1e-5, 0.0],
                               [5.0, 8.0, -5.0, 0.0],
                               zeros(4))

# build → initialize → 3 time steps with output and a checkpoint → restart.
# Nx, Ny match --small_test, because some kernel types (halo fills) carry the grid size.
function run_workload(arch; Nx = 32, Ny = 16)
    s = workload_sounding()
    with_logger(NullLogger()) do
        mktempdir() do dir
            model = build_model(s; arch, Nx, Ny)
            set_initial_conditions!(model, s)
            simulation = build_simulation(model; stop_time = 1hour, stop_iteration = 3,
                                          small_test = true, prefix = "workload", dir)
            run_simulation!(simulation)
            restore_latest_checkpoint!(simulation)
        end
    end
    return nothing
end

@setup_workload begin
    @compile_workload begin
        run_workload(CPU())
    end
end

end # module
