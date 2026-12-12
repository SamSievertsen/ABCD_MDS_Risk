#!/usr/bin/env bash

## 3.1_run_stability_pipeline.sh ##
## Launcher (run with bash, not sbatch): for each configuration, bootstrap chunk array -> pooled report ##
## Usage: bash 3.1_run_stability_pipeline.sh [config ...]   (defaults to the adopted primary and backup) ##

# Use strict Bash mode (fast error out)
set -euo pipefail
IFS=$'\n\t'

# Run from the clustering scripts directory so the relative sbatch paths resolve
REPO="/home/exacloud/gscratch/NagelLab/staff/sam/projects/ABCD_MDS_Risk"
cd "${REPO}/scripts/main_analysis/1_clustering"

# Configurations to run: arguments if given, otherwise the adopted primary and backup
if [[ $# -gt 0 ]]; then
  CONFIGS=("$@")
else
  CONFIGS=(fallback_emo_ace backup_cbcl3raw_emo_ace)
fi

# Shared settings; override at launch, e.g. N_BOOT=1000 N_CHUNKS=10 bash 3.1_run_stability_pipeline.sh
N_BOOT="${N_BOOT:-1000}"
N_CHUNKS="${N_CHUNKS:-10}"
K_VALUE="${K_VALUE:-2}"

# Optional settings for evaluating a non-primary kproto object (e.g., the MVFS); see the Rmd params for definitions
#   e.g., KPROTO_RDS_REL=<repo-relative rds> KP_KEY=2 PASS_LAMBDA=TRUE RUN_TAG=mvfs N_CHUNKS=50 bash 3.1_run_stability_pipeline.sh fallback_emo_ace
KPROTO_RDS_REL="${KPROTO_RDS_REL:-}"
KP_KEY="${KP_KEY:-}"
PASS_LAMBDA="${PASS_LAMBDA:-FALSE}"
NSTART="${NSTART:-8}"
RUN_TAG="${RUN_TAG:-}"
if (( N_BOOT % N_CHUNKS != 0 )); then
  echo "ERROR: N_BOOT (${N_BOOT}) must be divisible by N_CHUNKS (${N_CHUNKS})" 1>&2
  exit 2
fi

# Fail before submitting anything if any configuration's k-calculation has not produced its cached fit yet
for cfg in "${CONFIGS[@]}"; do
  if [[ -n "${KPROTO_RDS_REL}" ]]; then KPROTO_RDS="${REPO}/${KPROTO_RDS_REL}"; else KPROTO_RDS="${REPO}/data/data_processed/kproto_results/kproto_${cfg}_z_score.rds"; fi
  if [[ ! -f "${KPROTO_RDS}" ]]; then
    echo "ERROR: ${cfg}: cached fit not found (${KPROTO_RDS}); run the k-calculation pipeline first" 1>&2
    exit 2
  fi
done

# Preflight for a custom object: confirm the k element exists and has stored data before submitting any jobs
#   apptainer exists only on compute nodes, so from the login node the check runs as a short srun job (~1 min);
#   set SKIP_PREFLIGHT=1 to bypass
if [[ -n "${KPROTO_RDS_REL}" && "${SKIP_PREFLIGHT:-0}" != "1" ]]; then
  IMG="/home/exacloud/gscratch/NagelLab/staff/sam/packages/abcd-mds-risk-r_0.1.9.sif"
  if command -v apptainer >/dev/null 2>&1; then RUNNER=(); else
    RUNNER=(srun --account=basic --partition=basic --nodes=1 --ntasks=1 --cpus-per-task=1 --mem=8G --time=00:15:00); fi
  "${RUNNER[@]}" apptainer exec -B "${REPO}:${REPO}" "${IMG}" Rscript --no-init-file -e "
    x <- readRDS('${REPO}/${KPROTO_RDS_REL}')
    cand <- unique(c(if (nzchar('${KP_KEY}')) '${KP_KEY}', 'k${K_VALUE}', '${K_VALUE}'))
    nm <- intersect(cand, names(x))[1]
    cat('elements:', paste(names(x), collapse = ', '), '\n')
    if (is.na(nm)) stop('no element for k = ${K_VALUE}')
    kp <- x[[nm]]
    if (length(kp\$size) != ${K_VALUE} || is.null(kp\$data)) stop('element ', nm, ' is not a k = ${K_VALUE} fit with stored data')
    cat('using', nm, '| lambda =', kp\$lambda, '| n =', nrow(kp\$data), '| p =', ncol(kp\$data), '| sizes =', kp\$size, '\n')
  " || { echo "ERROR: preflight failed for ${KPROTO_RDS_REL}; nothing submitted" 1>&2; exit 2; }
fi

# Submit an independent chain per configuration
for cfg in "${CONFIGS[@]}"; do

  # One array task per chunk of bootstraps
  CHUNK_JID=$(sbatch --parsable --job-name="stab_${cfg}${RUN_TAG:+_${RUN_TAG}}" --array=1-"${N_CHUNKS}" \
    --export=ALL,CONFIG="${cfg}",N_BOOT="${N_BOOT}",N_CHUNKS="${N_CHUNKS}",K_VALUE="${K_VALUE}",KPROTO_RDS_REL="${KPROTO_RDS_REL}",KP_KEY="${KP_KEY}",PASS_LAMBDA="${PASS_LAMBDA}",NSTART="${NSTART}",RUN_TAG="${RUN_TAG}" \
    3.2_stability_chunk.sh)
  CHUNK_JID=${CHUNK_JID%%;*}

  # Pooled report only if every chunk succeeded
  REPORT_JID=$(sbatch --parsable --job-name="stabrep_${cfg}${RUN_TAG:+_${RUN_TAG}}" \
    --export=ALL,CONFIG="${cfg}",N_BOOT="${N_BOOT}",N_CHUNKS="${N_CHUNKS}",K_VALUE="${K_VALUE}",KPROTO_RDS_REL="${KPROTO_RDS_REL}",KP_KEY="${KP_KEY}",PASS_LAMBDA="${PASS_LAMBDA}",NSTART="${NSTART}",RUN_TAG="${RUN_TAG}" \
    --dependency=afterok:"${CHUNK_JID}" 3.3_stability_report.sh)
  REPORT_JID=${REPORT_JID%%;*}

  # Print the chain for this configuration
  echo "${cfg}: chunk_array=${CHUNK_JID} (${N_CHUNKS} x $(( N_BOOT / N_CHUNKS )) bootstraps) report=${REPORT_JID}"
done
