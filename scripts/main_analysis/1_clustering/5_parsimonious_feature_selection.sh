#!/usr/bin/env bash
#SBATCH --job-name=mvfs_kproto
#SBATCH --mail-type=END,FAIL
#SBATCH --mail-user=sievertsen@ohsu.edu

#SBATCH --account=NagelLab
#SBATCH --partition=batch
#SBATCH --qos=long_jobs

#SBATCH --time=72:00:00
#SBATCH --nodes=1
#SBATCH --ntasks=1
#SBATCH --cpus-per-task=36
#SBATCH --mem=256G

#SBATCH --output=/home/exacloud/gscratch/NagelLab/staff/sam/projects/ABCD_MDS_Risk/slurm_logs/%x_%j.out
#SBATCH --error=/home/exacloud/gscratch/NagelLab/staff/sam/projects/ABCD_MDS_Risk/slurm_logs/%x_%j.err

#SBATCH --export=ALL

set -euo pipefail
IFS=$'\n\t'

# Paths / environment
IMG="/home/exacloud/gscratch/NagelLab/staff/sam/packages/abcd-mds-risk-r_0.1.9.sif"
REPO="/home/exacloud/gscratch/NagelLab/staff/sam/projects/ABCD_MDS_Risk"
export APPTAINER_CACHEDIR="/home/exacloud/gscratch/NagelLab/staff/${USER}/.apptainer_cache"

RMD_DIR="${REPO}/scripts/main_analysis/1_clustering"
RMD_FILE="${RMD_FILE:-5_parsimonious_feature_selection.Rmd}"  # override if needed

# Clustering configuration whose solution is the anchor (override at submit time: CONFIG=... sbatch ...)
CONFIG="${CONFIG:-fallback_emo_ace}"

# logs
LOGDIR="${REPO}/slurm_logs/$(date +%F)"
mkdir -p "${LOGDIR}"
DETAILED_LOG="${LOGDIR}/${SLURM_JOB_NAME}_${SLURM_JOB_ID}_mvfs.log"

# prevent BLAS/thread oversubscription
export OMP_NUM_THREADS=1
export OPENBLAS_NUM_THREADS=1
export MKL_NUM_THREADS=1
export VECLIB_MAXIMUM_THREADS=1
export NUMEXPR_NUM_THREADS=1

# Sanity checks
KPROTO_RDS="${REPO}/data/data_processed/kproto_results/kproto_${CONFIG}_z_score.rds"
FI_SUM_DIR="${REPO}/results/main_analysis/1_clustering/4_feature_importance/${CONFIG}/summary"

for f in \
  "${KPROTO_RDS}" \
  "${FI_SUM_DIR}/centroid_separation_summary.csv" \
  "${FI_SUM_DIR}/shap_global_importance.csv"
do
  if [[ ! -f "${f}" ]]; then
    echo "$(date +'%Y-%m-%d %H:%M:%OS3')|FATAL|missing_file|${f}" >> "${DETAILED_LOG}"
    echo "ERROR: Required file missing: ${f}" 1>&2
    exit 2
  fi
done

# MCR summary can be in one of two filenames; ensure at least one exists
if [[ ! -f "${FI_SUM_DIR}/feature_importance_summary.csv" && ! -f "${FI_SUM_DIR}/feature_importance_summary_feature_spec_mcr.csv" ]]; then
  echo "$(date +'%Y-%m-%d %H:%M:%OS3')|FATAL|missing_mcr_summary|${FI_SUM_DIR}" >> "${DETAILED_LOG}"
  echo "ERROR: Missing MCR summary in: ${FI_SUM_DIR}" 1>&2
  exit 2
fi

# Determine P dynamically (num features in anchor frame)
echo "KPROTO_RDS=${KPROTO_RDS}" >> "${DETAILED_LOG}"
apptainer exec -B "${REPO}:${REPO}" "${IMG}" env | grep -E "KPROTO_RDS|K_OPT" >> "${DETAILED_LOG}" || true
ls -lh "${KPROTO_RDS}" >> "${DETAILED_LOG}"

P="$(
  apptainer exec \
    --env KPROTO_RDS="${KPROTO_RDS}" \
    --env K_OPT="${K_OPT:-2}" \
    -B "${REPO}:${REPO}" "${IMG}" \
    Rscript --no-init-file - <<'RS'
kp_any <- readRDS(Sys.getenv("KPROTO_RDS"))
k_target <- as.integer(Sys.getenv("K_OPT", "2"))

pick_kproto <- function(obj, k_target){
  if (inherits(obj, "kproto")) return(obj)
  stopifnot(is.list(obj))
  nm <- names(obj)
  if (!is.null(nm)) {
    hit <- paste0("k", k_target)
    if (hit %in% nm && inherits(obj[[hit]], "kproto")) return(obj[[hit]])
  }
  for (el in obj) {
    if (inherits(el, "kproto")) {
      sz <- tryCatch(el$size, error=function(...) NULL)
      if (!is.null(sz) && length(sz) == k_target) return(el)
    }
  }
  stop("Could not locate kproto object")
}

kp0 <- pick_kproto(kp_any, k_target)
cat(ncol(as.data.frame(kp0$data)))
RS
)" || { echo "ERROR: failed to determine P" >&2; exit 3; }

echo "$(date +'%Y-%m-%d %H:%M:%OS3')|MVFS_JOB_START|P=${P}" >> "${DETAILED_LOG}"

# What to run: space-separated search:lambda_mode pairs (override at submit time, e.g. COMBOS="forward:anchor_fixed")
#   anchor_fixed (lambda held at the anchor's value) is primary: lambda is part of the anchor's metric, and re-estimating it per
#   subset lets features matter only through the lambda they imply. forward:estimate is retained as the sensitivity analysis
COMBOS="${COMBOS:-forward:anchor_fixed backward:anchor_fixed domain:anchor_fixed forward:estimate}"
N_PAR="${N_PAR:-36}"   # parallel renders on this node (one per core; memory per render is small with the closed-form silhouette)

REPORT_DIR="${REPO}/results/main_analysis/1_clustering/5_parsimonious_feature_selection/${CONFIG}/reports"
mkdir -p "${REPORT_DIR}"

cd "${RMD_DIR}"

run_one_step () {
  local idx="$1"
  local search="$2"
  local lambda_mode="$3"

  apptainer exec -B "${REPO}:${REPO}" "${IMG}" Rscript - <<RS
rmarkdown::render(
  input = "${RMD_FILE}",
  params = list(
    config = "${CONFIG}",
    mode = "step",
    search = "${search}",
    step_index = as.integer(${idx}),
    k_opt = as.integer(Sys.getenv("K_OPT", "2")),
    lambda_mode = "${lambda_mode}",
    boot_B = as.integer(Sys.getenv("BOOT_B", "200")),
    boot_seed = as.integer(Sys.getenv("BOOT_SEED", "123")),
    nstart = as.integer(Sys.getenv("NSTART", "25")),
    ari_target = as.numeric(Sys.getenv("ARI_TARGET", "0.80")),
    jaccard_target = as.numeric(Sys.getenv("JACCARD_TARGET", "0.80")),
    silhouette_type = Sys.getenv("SIL_TYPE", "huang")
  ),
  output_dir = "${REPORT_DIR}",
  output_file = sprintf("mvfs_step_%s_%s_%02d.html", "${search}", "${lambda_mode}", ${idx}),
  quiet = FALSE
)
RS
}

export -f run_one_step
export REPO IMG RMD_FILE REPORT_DIR CONFIG
export KPROTO_RDS
export K_OPT="${K_OPT:-2}"

# Optional targeted rerun: TASK_LIST="step_index:search:lambda_mode ..." runs only those steps (then aggregates), leaving every
# other step file in place; when unset, every step of every combination in COMBOS is run as before
TASKS=()
if [[ -n "${TASK_LIST:-}" ]]; then
  IFS=' ' read -r -a TASK_ITEMS <<< "${TASK_LIST}"
  for item in "${TASK_ITEMS[@]}"; do
    IFS=':' read -r idx search lambda_mode <<< "${item}"
    if [[ ! "${idx}" =~ ^[0-9]+$ || "${idx}" -lt 1 || "${idx}" -gt "${P}" || \
          ! "${search}" =~ ^(forward|backward|domain)$ || ! "${lambda_mode}" =~ ^(estimate|anchor_fixed)$ ]]; then
      echo "ERROR: invalid TASK_LIST item '${item}' (expected step_index:search:lambda_mode, step_index 1-${P})" 1>&2
      exit 2
    fi
    TASKS+=("${idx} ${search} ${lambda_mode}")
  done
else

  # Split the combinations on spaces explicitly (IFS above excludes spaces, which previously left each list as one string
  # and passed "backward" to the step as its lambda mode), and validate every pair before running anything
  IFS=' ' read -r -a COMBO_LIST <<< "${COMBOS}"
  for combo in "${COMBO_LIST[@]}"; do
    search="${combo%%:*}"
    lambda_mode="${combo##*:}"
    if [[ ! "${search}" =~ ^(forward|backward|domain)$ || ! "${lambda_mode}" =~ ^(estimate|anchor_fixed)$ ]]; then
      echo "ERROR: invalid search:lambda_mode pair '${combo}'" 1>&2
      exit 2
    fi
    for idx in $(seq 1 "${P}"); do
      TASKS+=("${idx} ${search} ${lambda_mode}")
    done
  done
fi
echo "$(date +'%Y-%m-%d %H:%M:%OS3')|TRACE_START|combos=${COMBOS}|task_list=${TASK_LIST:-all}|P=${P}|tasks=${#TASKS[@]}" >> "${DETAILED_LOG}"

# Run every step of every combination through one shared pool, so all cores stay busy until the last step finishes
printf '%s\n' "${TASKS[@]}" | xargs -P "${N_PAR}" -I {} bash -lc "run_one_step {}"
echo "$(date +'%Y-%m-%d %H:%M:%OS3')|TRACE_DONE|combos=${COMBOS}" >> "${DETAILED_LOG}"

# Aggregate (single render)
apptainer exec -B "${REPO}:${REPO}" "${IMG}" Rscript - <<RS
rmarkdown::render(
  input = "${RMD_FILE}",
  params = list(
    config = "${CONFIG}",
    mode = "aggregate",
    nstart = as.integer(Sys.getenv("NSTART", "25")),
    k_opt = as.integer(Sys.getenv("K_OPT", "2")),
    ari_target = as.numeric(Sys.getenv("ARI_TARGET", "0.80")),
    jaccard_target = as.numeric(Sys.getenv("JACCARD_TARGET", "0.80"))
  ),
  output_dir = "${REPORT_DIR}",
  output_file = "mvfs_aggregate.html",
  quiet = FALSE
)
RS

echo "$(date +'%Y-%m-%d %H:%M:%OS3')|MVFS_JOB_DONE" >> "${DETAILED_LOG}"
