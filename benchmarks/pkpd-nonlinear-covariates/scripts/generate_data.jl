#=
pkpd-nonlinear-covariates benchmark - Data Generation Script

This script generates the synthetic Indirect Response (IDR) dataset for the 
pkpd-nonlinear-covariates benchmark. The data generation is fully reproducible via
StableRNGs with fixed seeds.

To run:
    julia --project=. generate_data.jl

Output:
    ../data/train.csv  (300 subjects)
    ../data/test.csv   (1000 subjects)

Software:
    Developed for Pumas v2.8.0 but should be compatible with later v2.x versions.
=#

using Pkg
Pkg.activate(@__DIR__())
using Pumas
using StableRNGs
using DataFrames
using DataFramesMeta
using CSV
using Random: shuffle
using CairoMakie
using SummaryTables

root_dir = abspath(joinpath(@__DIR__(), ".."))
data_dir = joinpath(root_dir, "data/")
asset_dir = joinpath(root_dir, "assets/")

mkpath(data_dir)
mkpath(asset_dir)


# =============================================================================
# Covariate Distributions
# =============================================================================
# Six abstract covariates with various distributions (Gamma is shape, scale).
# Two of the four covariate effects can be captured by a standard additive
# covariate model (power, saturation); the other two cannot (interaction,
# non-monotonic mismatch).

const COV_DISTS = (;
  c1=Gamma(5, 2),   # Affects S_max (saturation relationship)
  c2=Gamma(7, 3),   # Affects CL (power relationship)
  c3=Normal(),      # Affects K_a (interaction with c4)
  c4=Normal(),      # Affects K_a (interaction with c3)
  c5=Gamma(11, 1),  # Affects K_out (mismatch with c6)
  c6=Gamma(11, 1),  # Affects K_out (mismatch with c5)
)

# =============================================================================
# True Model Definition
# =============================================================================
# Indirect Response Model with Emax-type drug effect
#
# ODE System:
#   Depot'   = -K_a × Depot
#   Central' = K_a × Depot - (CL/V_c) × Central
#   R'       = K_in × (1 + EFF) - K_out × R
#
# Drug Effect:
#   EFF = S_max × cp^n / (SC_50^n + cp^n)
#
# Covariate Effects:
#   K_a   ~ logistic(2 × c3 × c4)          [interaction; not additive]
#   K_out ~ exp(-((c5 - c6) / 4)^2)        [mismatch, non-monotonic; not additive]
#   S_max ~ c1 / (10 + c1)                  [saturation; close to a power law]
#   CL    ~ (c2 / 20)^0.5                   [power]

truemod = @model begin
  @param begin
    tvK_a ∈ RealDomain(; lower=0, init=1.904)
    tvCL ∈ RealDomain(; lower=0, init=1.5)
    tvV_c ∈ RealDomain(; lower=0, init=1.4)
    tvS_max ∈ RealDomain(; lower=0, init=0.9)
    tvn ∈ RealDomain(; lower=0, init=1.103)
    tvSC_50 ∈ RealDomain(; lower=0, init=0.1)
    tvK_out ∈ RealDomain(; lower=0, init=5.564)
    tvK_in ∈ RealDomain(; lower=0, init=2.2)
    # Residual between-subject variances of K_a, K_out, S_max and CL (in that order)
    Ω ∈ PDiagDomain(; init=[0.2, 0.1, 0.1, 0.05])
    σ_pk ∈ RealDomain(; lower=0, init=2e-2)
    σ_pd ∈ RealDomain(; lower=0, init=1e-1)
  end
  @random begin
    η ~ MvNormal(Ω)
  end
  @covariates c1 c2 c3 c4 c5 c6
  @pre begin
    # Each covariate term is centred so that its population mean is close to zero
    K_a = tvK_a * exp(η[1] + 1.5 * (logistic(2 * c3 * c4) - 0.5))
    V_c = tvV_c
    K_out = tvK_out * exp(η[2] + 1.0 * (exp(-((c5 - c6) / 4)^2) - 0.54))
    S_max = tvS_max * exp(η[3] + 8 * (c1 / (10.0 + c1) - 0.476))
    n = tvn
    K_in = tvK_in
    CL = tvCL * (c2 / 20)^0.5 * exp(η[4])
    SC_50 = tvSC_50
  end
  @init begin
    R = K_in / K_out
  end
  @vars begin
    cp = abs(max(Central / V_c, 1e-6))
    EFF = S_max * cp^n / (SC_50^n + cp^n)
  end
  @dynamics begin
    Depot' = -K_a * Depot
    Central' = K_a * Depot - (CL / V_c) * Central
    R' = K_in * (1 + EFF) - K_out * R
  end
  @derived begin
    y_pk ~ @. Normal(Central / V_c, σ_pk)
    y_pd ~ @. Normal(R, σ_pd)
  end
end

# =============================================================================
# Observation Time Generator
# =============================================================================
# Generates irregular observation times using a Gamma distribution
get_obstimes(rng; N=15, tstop=10) = cumsum(rand(rng, Gamma(7, tstop / (7N)), N))

# =============================================================================
# Population Generator
# =============================================================================
# Generates a population with:
# - Random number of doses (1-3) at random times
# - Sampling richness that differs between subjects: 0 to 2 PK-only samples after
#   each dose and 2 to 10 further samples, so that how well the data determine a
#   subject's parameters varies from subject to subject
# - Irregular sampling throughout
# - All 6 covariates sampled from their distributions

p_true = init_params(truemod)

n_train = 300
n_test = 1000
seed = 1234

df = mapreduce(vcat, 1:(n_train+n_test)) do i
  rng = StableRNG(i)

  # Random dosing: 1-3 doses at random times
  dosetimes = cumsum([0; rand(rng, Gamma(15, 2 / 14), rand(rng, 0:2))])

  # PK-focused early observations after each dose: 0, 1 or 2 per dose, fixed per subject
  n_pk_only = rand(rng, 0:2)
  pk_obstimes = mapreduce(vcat, dosetimes; init=Float64[]) do t
    n_pk_only == 0 ? Float64[] : t .+ get_obstimes(rng; N=n_pk_only, tstop=0.5)
  end

  # Combine regular and PK-focused observation times
  obstimes = sort(vcat(
    get_obstimes(rng; N=rand(rng, 2:10), tstop=10),
    dosetimes,
    pk_obstimes,
  ))

  # Create subject with covariates
  subj = Subject(;
    events=DosageRegimen((DosageRegimen(1, time=t) for t in dosetimes)...),
    covariates=NamedTuple{keys(COV_DISTS)}(rand.(rng, values(COV_DISTS))),
    id=i,
  )

  sim = simobs(truemod, subj, p_true; obstimes, rng=StableRNG(100_000 + i))

  df = @chain DataFrame(Subject(sim)) begin
    @select Not(:cp, :EFF, :ss, :ii, :tad, :dosenum, :rate, :duration)
    @rtransform :cmt = ismissing(:cmt) ? missing : 1
    @transform :split = i ≤ n_train ? "train" : "test"
    @rtransform :y_pd = :time ∈ pk_obstimes ? missing : :y_pd
  end

  return df
end


# =============================================================================
# Figure: sample trajectories
# =============================================================================
# PK (top row) and PD (bottom row) observations of the first six training subjects,
# with dose times as dashed lines.
begin
  ids_shown = unique(df.id)[1:6]
  endpoints = ((:y_pk, "PK concentration (mg/L)", :steelblue), (:y_pd, "PD response", :darkorange))
  fig = Figure(size=(1100, 480))
  axs = Matrix{Axis}(undef, 2, length(ids_shown))
  for (j, id) in enumerate(ids_shown)
    d = df[df.id .== id, :]
    dosetimes = d.time[d.evid .== 1]
    obs = d[d.evid .== 0, :]
    for (i, (col, label, color)) in enumerate(endpoints)
      ax = Axis(fig[i, j];
        title=i == 1 ? "Subject $id" : "",
        xlabel=i == 2 ? "Time (h)" : "",
        ylabel=j == 1 ? label : "",
      )
      vlines!(ax, dosetimes; linestyle=:dash, color=(:black, 0.5), linewidth=1)
      keep = .!ismissing.(obs[!, col])
      scatterlines!(ax, obs.time[keep], Float64.(obs[keep, col]); color, markersize=7, linewidth=1)
      i == 1 && hidexdecorations!(ax; grid=false, ticks=false)
      j > 1 && hideydecorations!(ax; grid=false, ticks=false)
      axs[i, j] = ax
    end
  end
  linkxaxes!(axs...)
  linkyaxes!(axs[1, :]...)
  linkyaxes!(axs[2, :]...)
  save(asset_dir * "sample_trajectories.png", fig; px_per_unit=3)
end


# Overview of the training data only
tbl = overview_table(@rsubset(df, :split == "train"))
open(asset_dir * "overview_table.html", "w") do f
  show(f, MIME("text/html"), tbl)
end


df_train = @rsubset(df, :split == "train")
df_test = @rsubset(df, :split == "test")
CSV.write(data_dir * "train.csv", df_train)
CSV.write(data_dir * "test.csv", df_test)


# =============================================================================
# Figure: how informative are the data, per subject and parameter?
# =============================================================================
# The simplest model a participant could fit under the task's conditions: the given
# structural model, an independent normal random effect on the log of every structural
# parameter, no covariates, all parameters estimated from the training data.
#
# For each training subject and random effect, compare the variance of the subject's
# posterior (normal approximation at the empirical Bayes estimate, as used by FOCE) with
# the estimated population variance. A ratio near 0 means the subject's data determine
# that parameter well; a ratio near 1 means the data add almost nothing to the prior.

naive_model = @model begin
  @param begin
    tvK_a ∈ RealDomain(; lower=0, init=2.0)
    tvCL ∈ RealDomain(; lower=0, init=1.5)
    tvV_c ∈ RealDomain(; lower=0, init=1.5)
    tvS_max ∈ RealDomain(; lower=0, init=1.0)
    tvn ∈ RealDomain(; lower=0, init=1.0)
    tvSC_50 ∈ RealDomain(; lower=0, init=0.1)
    tvK_out ∈ RealDomain(; lower=0, init=5.0)
    tvK_in ∈ RealDomain(; lower=0, init=2.0)
    Ω ∈ PDiagDomain(; init=fill(0.1, 8))
    σ_pk ∈ RealDomain(; lower=0, init=0.05)
    σ_pd ∈ RealDomain(; lower=0, init=0.1)
  end
  @random begin
    η ~ MvNormal(Ω)
  end
  @pre begin
    K_a = tvK_a * exp(η[1])
    CL = tvCL * exp(η[2])
    V_c = tvV_c * exp(η[3])
    S_max = tvS_max * exp(η[4])
    n = tvn * exp(η[5])
    SC_50 = tvSC_50 * exp(η[6])
    K_out = tvK_out * exp(η[7])
    K_in = tvK_in * exp(η[8])
  end
  @init begin
    R = K_in / K_out
  end
  @vars begin
    cp = abs(max(Central / V_c, 1e-6))
    EFF = S_max * cp^n / (SC_50^n + cp^n)
  end
  @dynamics begin
    Depot' = -K_a * Depot
    Central' = K_a * Depot - (CL / V_c) * Central
    R' = K_in * (1 + EFF) - K_out * R
  end
  @derived begin
    y_pk ~ @. Normal(Central / V_c, σ_pk)
    y_pd ~ @. Normal(R, σ_pd)
  end
end

naive_fit = fit(
  naive_model,
  read_pumas(df_train; observations=[:y_pk, :y_pd]),
  init_params(naive_model),
  FOCE(),
)
# Normal approximation of each subject's random-effect posterior (not exported by Pumas)
naive_posteriors = Pumas.empirical_bayes_dist(naive_fit)

begin
  param_names = ["K_a", "CL", "V_c", "S_max", "n", "SC_50", "K_out", "K_in"]
  Ω_hat = coef(naive_fit).Ω
  # Parameters whose between-subject variance is not estimated as zero
  varying = [k for k in 1:8 if Ω_hat[k, k] > 1e-6]
  println("Naive model: estimated between-subject variances")
  foreach(k -> println("  ", rpad(param_names[k], 6), Ω_hat[k, k]), 1:8)
  fig = Figure(size=(1100, 330))
  for (j, k) in enumerate(varying)
    ratio = [cov(d.η)[k, k] / Ω_hat[k, k] for d in naive_posteriors]
    ax = Axis(fig[1, j];
      title=param_names[k],
      xlabel="Posterior variance / prior variance",
      ylabel=j == 1 ? "Training subjects" : "",
      limits=((0, 1), (0, nothing)),
    )
    hist!(ax, ratio; bins=0:0.05:1, color=:steelblue)
    println("  ratio for ", rpad(param_names[k], 6), " median ", round(median(ratio), digits=2),
      ", share of subjects above 0.3: ", round(count(>(0.3), ratio) / length(ratio), digits=2))
  end
  save(asset_dir * "information_per_subject.png", fig; px_per_unit=3)
end


# =============================================================================
# Reference RMSEs from the data-generating model (DGM)
# =============================================================================
# Two reference points, both computed with the true model and true parameters:
#
#   floor          ŷ = E_η[y | covariates, dose history, time]. The L2-optimal
#                  covariate-only prediction, so a lower bound on RMSE.
#   no covariates  ŷ = E_{η, covariates}[y | dose history, time]. The best
#                  prediction that ignores the covariates, obtained by
#                  shuffling covariate vectors between subjects.
#
# Both expectations are approximated by Monte Carlo averages of simulated
# observations.

const COVS = [:c1, :c2, :c3, :c4, :c5, :c6]

"Return a copy of `df` in which whole covariate vectors are permuted between subjects."
function shuffle_covariates(df, rng)
  ids = unique(df.id)
  firstrow = Dict(r.id => r for r in eachrow(unique(df, :id)))
  donor = Dict(zip(ids, shuffle(rng, ids)))
  out = copy(df)
  for c in COVS
    out[!, c] = [firstrow[donor[id]][c] for id in df.id]
  end
  return out
end

function dgm_reference_rmse(df_obs, model, params, split; use_covariates=true, n_samples=200)
  pop = read_pumas(df_obs; observations=[:y_pk, :y_pd], covariates=COVS)
  df_preds = mapreduce(vcat, 1:n_samples) do r
    rpop = use_covariates ? pop :
           read_pumas(shuffle_covariates(df_obs, StableRNG(40000 + r)); observations=[:y_pk, :y_pd], covariates=COVS)
    sims = simobs(model, rpop, params; rng=StableRNG(30000 + r))
    mapreduce(vcat, sims) do s
      df_sim = DataFrame(Subject(s))
      df_sim[!, [:id, :time, :evid, :y_pk, :y_pd]]
    end
  end
  preds_avg = @chain df_preds begin
    @rsubset :evid == 0
    groupby([:id, :time])
    @combine begin
      :pred_pk = mean(skipmissing(:y_pk))
      :pred_pd = mean(skipmissing(:y_pd))
    end
  end
  df_obs_obs = @rsubset(df_obs, :evid == 0)
  joined = innerjoin(df_obs_obs, preds_avg, on=[:id, :time])
  pk_mask = .!ismissing.(joined.y_pk) .& .!isnan.(joined.pred_pk)
  pd_mask = .!ismissing.(joined.y_pd) .& .!isnan.(joined.pred_pd)
  return (;
    split,
    prediction=use_covariates ? "True model (floor)" : "True model, covariates ignored",
    rmse_pk=sqrt(mean((joined.y_pk[pk_mask] .- joined.pred_pk[pk_mask]) .^ 2)),
    rmse_pd=sqrt(mean((joined.y_pd[pd_mask] .- joined.pred_pd[pd_mask]) .^ 2)),
    n_pk=sum(pk_mask),
    n_pd=sum(pd_mask),
  )
end

baseline_df = DataFrame([
  dgm_reference_rmse(d, truemod, p_true, split; use_covariates)
  for (d, split) in ((df_test, "Test"), (df_train, "Train")) for use_covariates in (false, true)
])
show(baseline_df; allrows=true, allcols=true)
println()

baseline_long = stack(
  rename(baseline_df[!, [:split, :prediction, :rmse_pk, :rmse_pd]],
    :split => "Split", :prediction => "Prediction", :rmse_pk => "y_pk (mg/L)", :rmse_pd => "y_pd (response units)"),
  Not([:Split, :Prediction]); variable_name=:Endpoint, value_name=:RMSE,
)

baseline_table = listingtable(
  baseline_long,
  :RMSE => "RMSE";
  rows=[:Split, :Prediction],
  cols=[:Endpoint => ""],
)

open(joinpath(asset_dir, "dgm_baseline_rmse.html"), "w") do f
  show(f, MIME("text/html"), baseline_table)
end

