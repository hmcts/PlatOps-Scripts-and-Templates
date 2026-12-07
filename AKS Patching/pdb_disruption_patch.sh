#!/usr/bin/env bash
set -euo pipefail

# Patch PDBs that currently have maxUnavailable=50% and disruptionsAllowed=0,
# and provide deterministic rollback back to original maxUnavailable,
# unhealthyPodEvictionPolicy, and Flux reconcile annotation values.
#
# Suggested prod usage:
#
# 1. Prepare (capture targets from live cluster):
#    ./pdb_disruption_patch.sh prepare --context cft-demo-01-aks
#
# 2. Safe preview (validate patches without applying):
#    ./pdb_disruption_patch.sh apply --run-dir runs/20260626-161407 --dry-run --context cft-demo-01-aks
#
# 3. Live apply (patch targets with auto-rollback on failure):
#    ./pdb_disruption_patch.sh apply --run-dir runs/20260626-161407 --context cft-demo-01-aks --auto-revert-on-failure --yes
#
# 4. Revert (restore original maxUnavailable, unhealthyPodEvictionPolicy,
#    and Flux reconcile annotation):
#    ./pdb_disruption_patch.sh revert --run-dir runs/20260626-161407 --context cft-demo-01-aks --yes
#
# During an upgrade, PDBs that were healthy at prepare time can become blockers
# (one healthy pod left, 0 allowed disruptions). Detect and fix them with:
#    ./pdb_disruption_patch.sh check --context cft-demo-01-aks
#    ./pdb_disruption_patch.sh sweep --run-dir runs/20260626-161407 --context cft-demo-01-aks --yes
# revert restores sweep targets as well as prepare targets.

usage() {
  cat <<'EOF'
Usage:
  ./pdb_disruption_patch.sh prepare [--run-dir <dir>] [--context <kube-context>]
  ./pdb_disruption_patch.sh apply --run-dir <dir> [--dry-run] [--yes] [--context <kube-context>] [--auto-revert-on-failure]
  ./pdb_disruption_patch.sh revert --run-dir <dir> [--yes] [--context <kube-context>]
  ./pdb_disruption_patch.sh status [--run-dir <dir>] [--context <kube-context>]
  ./pdb_disruption_patch.sh check [--context <kube-context>]
  ./pdb_disruption_patch.sh sweep --run-dir <dir> [--dry-run] [--yes] [--context <kube-context>]

Actions:
  prepare   Build target list + backup data in a run directory.
  apply     Patch targets from run directory to spec.maxUnavailable=1,
            spec.unhealthyPodEvictionPolicy=AlwaysAllow, and
            metadata.annotations[kustomize.toolkit.fluxcd.io/reconcile]=disabled.
  revert    Restore original spec.maxUnavailable,
            spec.unhealthyPodEvictionPolicy, and Flux reconcile annotation from backup.
  status    Show current status for targets.
  check     Read-only. List PDBs with disruptionsAllowed < 1 that still have
            healthy pods (these block node drains even with AlwaysAllow).
            Exits 1 if any are found.
  sweep     Patch those blocking PDBs to spec.maxUnavailable=<expectedPods>,
            unhealthyPodEvictionPolicy=AlwaysAllow and Flux reconcile=disabled.
            Originals are saved to <run-dir>/targets_sweep.jsonl and restored
            by revert. PDBs already in targets.jsonl keep their original
            backup. PDBs using minAvailable are reported and skipped.

Notes:
  - Set PDB_JSON=<file> to make check/sweep read a saved `kubectl get pdb -A -o json`
    file instead of the cluster (offline testing; sweep then requires --dry-run).
  - Target filter is strict: status.disruptionsAllowed < 1 at prepare time,
    and spec.maxUnavailable is < 100% (numeric or percentage string).
  - Revert restores maxUnavailable, unhealthyPodEvictionPolicy,
    and annotation kustomize.toolkit.fluxcd.io/reconcile
    (for targets.jsonl and, if present, targets_sweep.jsonl).
  - Non-dry-run apply/revert requires interactive confirmation unless --yes is set.
  - --context enforces current kube context to avoid wrong-cluster changes.
  - --auto-revert-on-failure (apply only) reverts successfully patched PDBs if any apply fails.
  - --dry-run on apply validates patches against API server without changing resources.
EOF
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "Missing required command: $1" >&2
    exit 1
  }
}

timestamp() {
  date +"%Y%m%d-%H%M%S"
}

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNS_DIR="$ROOT_DIR/runs"
ACTION="${1:-}"
shift || true

RUN_DIR=""
DRY_RUN="false"
YES="false"
REQUIRED_CONTEXT=""
AUTO_REVERT_ON_FAILURE="false"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --run-dir)
      if [[ $# -lt 2 ]]; then
        echo "--run-dir requires a value" >&2
        exit 1
      fi
      RUN_DIR="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN="true"
      shift
      ;;
    --yes)
      YES="true"
      shift
      ;;
    --context)
      if [[ $# -lt 2 ]]; then
        echo "--context requires a value" >&2
        exit 1
      fi
      REQUIRED_CONTEXT="$2"
      shift 2
      ;;
    --auto-revert-on-failure)
      AUTO_REVERT_ON_FAILURE="true"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage
      exit 1
      ;;
  esac
done

if [[ -z "$ACTION" ]]; then
  usage
  exit 1
fi

require_cmd kubectl
require_cmd jq

single_line() {
  echo "$1" | tr '\n' ' ' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//'
}

current_context() {
  kubectl config current-context 2>/dev/null || true
}

enforce_context_guard() {
  if [[ -z "$REQUIRED_CONTEXT" ]]; then
    return
  fi

  local current
  current="$(current_context)"
  if [[ -z "$current" ]]; then
    echo "Unable to determine current kube context" >&2
    exit 1
  fi

  if [[ "$current" != "$REQUIRED_CONTEXT" ]]; then
    echo "Kube context guard failed: current=$current expected=$REQUIRED_CONTEXT" >&2
    exit 1
  fi
}

confirm_non_dry_run() {
  local action="$1"
  local count="$2"
  local targets_file="$3"

  if [[ "$DRY_RUN" == "true" ]]; then
    return
  fi

  if [[ "$YES" == "true" ]]; then
    return
  fi

  if [[ ! -t 0 ]]; then
    echo "Non-interactive terminal detected; use --yes to proceed with $action" >&2
    exit 1
  fi

  local current
  current="$(current_context)"
  echo "About to run: $action"
  echo "Context: ${current:-<unknown>}"
  echo "Targets: $count"
  echo "Targets file: $targets_file"
  printf "Type yes to continue: "

  local response
  read -r response
  if [[ "$response" != "yes" ]]; then
    echo "Cancelled by user"
    exit 1
  fi
}

revert_one_target() {
  local ns="$1"
  local name="$2"
  local orig="$3"
  local orig_policy="$4"
  local orig_flux_reconcile="$5"

  local payload
  payload=$(jq -cn --argjson m "$orig" --argjson p "$orig_policy" --argjson a "$orig_flux_reconcile" '{spec:{maxUnavailable:$m,unhealthyPodEvictionPolicy:$p},metadata:{annotations:{"kustomize.toolkit.fluxcd.io/reconcile":$a}}}')
  kubectl patch pdb "$name" -n "$ns" --type merge -p "$payload" 2>&1
}

prepare() {
  enforce_context_guard

  local dir
  if [[ -n "$RUN_DIR" ]]; then
    dir="$RUN_DIR"
  else
    mkdir -p "$RUNS_DIR"
    dir="$RUNS_DIR/$(timestamp)"
  fi

  mkdir -p "$dir"

  local targets_file="$dir/targets.jsonl"
  local backup_file="$dir/pdb_all_before.json"

  kubectl get pdb -A -o json > "$backup_file"

  jq -c '
    def max_unavailable_lt_100pct:
      (
        (.spec.maxUnavailable | type) == "number"
        and .spec.maxUnavailable < 100
      )
      or
      (
        (.spec.maxUnavailable | type) == "string"
        and (.spec.maxUnavailable | test("%$"))
        and ((.spec.maxUnavailable | rtrimstr("%") | tonumber) < 100)
      )
      or
      (
        (.spec.maxUnavailable | type) == "string"
        and (.spec.maxUnavailable | test("^[0-9]+$"))
        and ((.spec.maxUnavailable | tonumber) < 100)
      );
    .items[]
    | select(max_unavailable_lt_100pct and .status.disruptionsAllowed < 1)
    | {
        namespace: .metadata.namespace,
        name: .metadata.name,
        origMaxUnavailable: .spec.maxUnavailable,
        origUnhealthyPodEvictionPolicy: (if (.spec | has("unhealthyPodEvictionPolicy")) then .spec.unhealthyPodEvictionPolicy else null end),
      origFluxReconcileAnnotation: (.metadata.annotations["kustomize.toolkit.fluxcd.io/reconcile"] // null),
        disruptionsAllowedAtPrepare: .status.disruptionsAllowed
      }
  ' "$backup_file" > "$targets_file"

  local count
  count=$(wc -l < "$targets_file" | tr -d ' ')
  echo "Run directory: $dir"
  echo "Targets captured: $count"
  echo "Targets file: $targets_file"
}

apply_patch_targets() {
  enforce_context_guard

  if [[ -z "$RUN_DIR" ]]; then
    echo "--run-dir is required for apply" >&2
    exit 1
  fi

  local targets_file="$RUN_DIR/targets.jsonl"
  if [[ ! -f "$targets_file" ]]; then
    echo "Targets file not found: $targets_file" >&2
    exit 1
  fi

  local count
  count=$(wc -l < "$targets_file" | tr -d ' ')
  if [[ "$DRY_RUN" == "true" ]]; then
    echo "Dry-run apply for $count targets from $targets_file"
  else
    echo "Applying patch to $count targets from $targets_file"
  fi

  confirm_non_dry_run "apply" "$count" "$targets_file"

  local result_file success_file failure_file
  result_file="$RUN_DIR/apply_results.tsv"
  success_file="$RUN_DIR/apply_success.jsonl"
  failure_file="$RUN_DIR/apply_failed.jsonl"
  : > "$result_file"
  : > "$success_file"
  : > "$failure_file"

  local line ns name payload patch_out processed failed
  processed=0
  failed=0
  echo -e "RESULT\tNAMESPACE\tNAME\tTARGET\tAPI_RESPONSE"
  echo -e "RESULT\tNAMESPACE\tNAME\tTARGET\tAPI_RESPONSE" >> "$result_file"
  while IFS= read -r line; do
    ns=$(echo "$line" | jq -r '.namespace')
    name=$(echo "$line" | jq -r '.name')
    payload='{"spec":{"maxUnavailable":1,"unhealthyPodEvictionPolicy":"AlwaysAllow"},"metadata":{"annotations":{"kustomize.toolkit.fluxcd.io/reconcile":"disabled"}}}'
    if [[ "$DRY_RUN" == "true" ]]; then
      if patch_out=$(kubectl patch pdb "$name" -n "$ns" --type merge -p "$payload" --dry-run=server 2>&1); then
        patch_out=$(single_line "$patch_out")
        echo -e "OK\t$ns\t$name\tmaxUnavailable=1,unhealthyPodEvictionPolicy=AlwaysAllow,fluxReconcile=disabled\t$patch_out"
        echo -e "OK\t$ns\t$name\tmaxUnavailable=1,unhealthyPodEvictionPolicy=AlwaysAllow,fluxReconcile=disabled\t$patch_out" >> "$result_file"
      else
        patch_out=$(single_line "$patch_out")
        echo -e "ERROR\t$ns\t$name\tmaxUnavailable=1,unhealthyPodEvictionPolicy=AlwaysAllow,fluxReconcile=disabled\t$patch_out"
        echo -e "ERROR\t$ns\t$name\tmaxUnavailable=1,unhealthyPodEvictionPolicy=AlwaysAllow,fluxReconcile=disabled\t$patch_out" >> "$result_file"
        echo "$line" >> "$failure_file"
        failed=$((failed + 1))
      fi
    else
      if patch_out=$(kubectl patch pdb "$name" -n "$ns" --type merge -p "$payload" 2>&1); then
        patch_out=$(single_line "$patch_out")
        echo -e "OK\t$ns\t$name\tmaxUnavailable=1,unhealthyPodEvictionPolicy=AlwaysAllow,fluxReconcile=disabled\t$patch_out"
        echo -e "OK\t$ns\t$name\tmaxUnavailable=1,unhealthyPodEvictionPolicy=AlwaysAllow,fluxReconcile=disabled\t$patch_out" >> "$result_file"
        echo "$line" >> "$success_file"
      else
        patch_out=$(single_line "$patch_out")
        echo -e "ERROR\t$ns\t$name\tmaxUnavailable=1,unhealthyPodEvictionPolicy=AlwaysAllow,fluxReconcile=disabled\t$patch_out"
        echo -e "ERROR\t$ns\t$name\tmaxUnavailable=1,unhealthyPodEvictionPolicy=AlwaysAllow,fluxReconcile=disabled\t$patch_out" >> "$result_file"
        echo "$line" >> "$failure_file"
        failed=$((failed + 1))
      fi
    fi
    processed=$((processed + 1))
  done < "$targets_file"

  if [[ "$DRY_RUN" == "true" ]]; then
    echo "Dry-run apply complete (no resources changed)"
  else
    echo "Patch apply complete"
  fi
  echo "Processed: $processed, Failed: $failed"
  echo "Results log: $result_file"
  if [[ -s "$failure_file" ]]; then
    echo "Failed targets file: $failure_file"
  fi

  if [[ "$DRY_RUN" != "true" && "$failed" -gt 0 && "$AUTO_REVERT_ON_FAILURE" == "true" ]]; then
    local reverted_ok reverted_failed revert_out orig orig_policy orig_flux_reconcile
    reverted_ok=0
    reverted_failed=0
    echo "Apply had failures; auto-reverting successful apply targets"
    while IFS= read -r line; do
      ns=$(echo "$line" | jq -r '.namespace')
      name=$(echo "$line" | jq -r '.name')
      orig=$(echo "$line" | jq -c '.origMaxUnavailable')
      orig_policy=$(echo "$line" | jq -c '.origUnhealthyPodEvictionPolicy')
      orig_flux_reconcile=$(echo "$line" | jq -c '.origFluxReconcileAnnotation')
      if revert_out=$(revert_one_target "$ns" "$name" "$orig" "$orig_policy" "$orig_flux_reconcile"); then
        reverted_ok=$((reverted_ok + 1))
      else
        reverted_failed=$((reverted_failed + 1))
      fi
    done < "$success_file"
    echo "Auto-revert summary: reverted_ok=$reverted_ok reverted_failed=$reverted_failed"
  fi

  if [[ "$failed" -gt 0 ]]; then
    exit 1
  fi
}

revert_targets() {
  enforce_context_guard

  if [[ -z "$RUN_DIR" ]]; then
    echo "--run-dir is required for revert" >&2
    exit 1
  fi

  local targets_file="$RUN_DIR/targets.jsonl"
  if [[ ! -f "$targets_file" ]]; then
    echo "Targets file not found: $targets_file" >&2
    exit 1
  fi

  local sweep_file="$RUN_DIR/targets_sweep.jsonl"
  local revert_list
  revert_list=$(mktemp)
  # Sweep entries first so targets.jsonl originals win on any overlap
  if [[ -s "$sweep_file" ]]; then
    cat "$sweep_file" >> "$revert_list"
  fi
  cat "$targets_file" >> "$revert_list"

  local count
  count=$(wc -l < "$revert_list" | tr -d ' ')
  echo "Reverting $count targets from $RUN_DIR (targets.jsonl + targets_sweep.jsonl if present)"
  confirm_non_dry_run "revert" "$count" "$targets_file"

  local result_file failure_file
  result_file="$RUN_DIR/revert_results.tsv"
  failure_file="$RUN_DIR/revert_failed.jsonl"
  : > "$result_file"
  : > "$failure_file"

  local line ns name orig orig_policy orig_flux_reconcile payload patch_out processed failed
  processed=0
  failed=0
  echo -e "RESULT\tNAMESPACE\tNAME\tTARGET\tAPI_RESPONSE"
  echo -e "RESULT\tNAMESPACE\tNAME\tTARGET\tAPI_RESPONSE" >> "$result_file"
  while IFS= read -r line; do
    ns=$(echo "$line" | jq -r '.namespace')
    name=$(echo "$line" | jq -r '.name')
    orig=$(echo "$line" | jq -c '.origMaxUnavailable')
    orig_policy=$(echo "$line" | jq -c '.origUnhealthyPodEvictionPolicy')
    orig_flux_reconcile=$(echo "$line" | jq -c '.origFluxReconcileAnnotation')
    if patch_out=$(revert_one_target "$ns" "$name" "$orig" "$orig_policy" "$orig_flux_reconcile"); then
      patch_out=$(single_line "$patch_out")
      echo -e "OK\t$ns\t$name\tmaxUnavailable=$(echo "$orig" | tr -d '"'),unhealthyPodEvictionPolicy=$(echo "$orig_policy" | tr -d '"'),fluxReconcileAnnotation=$(echo "$orig_flux_reconcile" | tr -d '"')\t$patch_out"
      echo -e "OK\t$ns\t$name\tmaxUnavailable=$(echo "$orig" | tr -d '"'),unhealthyPodEvictionPolicy=$(echo "$orig_policy" | tr -d '"'),fluxReconcileAnnotation=$(echo "$orig_flux_reconcile" | tr -d '"')\t$patch_out" >> "$result_file"
    else
      patch_out=$(single_line "$patch_out")
      echo -e "ERROR\t$ns\t$name\tmaxUnavailable=$(echo "$orig" | tr -d '"'),unhealthyPodEvictionPolicy=$(echo "$orig_policy" | tr -d '"'),fluxReconcileAnnotation=$(echo "$orig_flux_reconcile" | tr -d '"')\t$patch_out"
      echo -e "ERROR\t$ns\t$name\tmaxUnavailable=$(echo "$orig" | tr -d '"'),unhealthyPodEvictionPolicy=$(echo "$orig_policy" | tr -d '"'),fluxReconcileAnnotation=$(echo "$orig_flux_reconcile" | tr -d '"')\t$patch_out" >> "$result_file"
      echo "$line" >> "$failure_file"
      failed=$((failed + 1))
    fi
    processed=$((processed + 1))
  done < "$revert_list"
  rm -f "$revert_list"

  echo "Revert complete"
  echo "Processed: $processed, Failed: $failed"
  echo "Results log: $result_file"
  if [[ -s "$failure_file" ]]; then
    echo "Failed targets file: $failure_file"
  fi
  if [[ "$failed" -gt 0 ]]; then
    exit 1
  fi
}

status_targets() {
  enforce_context_guard

  local targets_file
  if [[ -n "$RUN_DIR" ]]; then
    targets_file="$RUN_DIR/targets.jsonl"
    if [[ ! -f "$targets_file" ]]; then
      echo "Targets file not found: $targets_file" >&2
      exit 1
    fi
  else
    echo "--run-dir not provided, generating ephemeral target list from live cluster"
    local tmp
    tmp=$(mktemp)
    kubectl get pdb -A -o json \
      | jq -c '
          def max_unavailable_lt_100pct:
            (
              (.spec.maxUnavailable | type) == "number"
              and .spec.maxUnavailable < 100
            )
            or
            (
              (.spec.maxUnavailable | type) == "string"
              and (.spec.maxUnavailable | test("%$"))
              and ((.spec.maxUnavailable | rtrimstr("%") | tonumber) < 100)
            )
            or
            (
              (.spec.maxUnavailable | type) == "string"
              and (.spec.maxUnavailable | test("^[0-9]+$"))
              and ((.spec.maxUnavailable | tonumber) < 100)
            );
          .items[]
          | select(max_unavailable_lt_100pct and .status.disruptionsAllowed < 1)
          | {namespace:.metadata.namespace,name:.metadata.name,origMaxUnavailable:.spec.maxUnavailable}
        ' \
      > "$tmp"
    targets_file="$tmp"
  fi

  local line ns name
  echo -e "NAMESPACE\tNAME\tMAX_UNAVAILABLE\tUNHEALTHY_POD_EVICTION_POLICY\tALLOWED_DISRUPTIONS"
  while IFS= read -r line; do
    ns=$(echo "$line" | jq -r '.namespace')
    name=$(echo "$line" | jq -r '.name')
    kubectl get pdb "$name" -n "$ns" -o json \
      | jq -r '[.metadata.namespace,.metadata.name,((.spec.maxUnavailable|tostring)//"N/A"),(.spec.unhealthyPodEvictionPolicy // "<unset>"),(.status.disruptionsAllowed|tostring)] | @tsv'
  done < "$targets_file"
}

BLOCKER_FILTER='
  .items[]
  | select(.status.disruptionsAllowed < 1 and .status.currentHealthy > 0)
  | {
      namespace: .metadata.namespace,
      name: .metadata.name,
      currentHealthy: .status.currentHealthy,
      expectedPods: .status.expectedPods,
      origMaxUnavailable: .spec.maxUnavailable,
      origMinAvailable: .spec.minAvailable,
      origUnhealthyPodEvictionPolicy: (if (.spec | has("unhealthyPodEvictionPolicy")) then .spec.unhealthyPodEvictionPolicy else null end),
      origFluxReconcileAnnotation: (.metadata.annotations["kustomize.toolkit.fluxcd.io/reconcile"] // null)
    }
'

load_pdb_json() {
  if [[ -n "${PDB_JSON:-}" ]]; then
    cat "$PDB_JSON"
  else
    kubectl get pdb -A -o json
  fi
}

find_blockers() {
  load_pdb_json | jq -c "$BLOCKER_FILTER"
}

already_recorded() {
  local file="$1" ns="$2" name="$3"
  [[ -s "$file" ]] && jq -e --arg ns "$ns" --arg n "$name" 'select(.namespace == $ns and .name == $n)' "$file" >/dev/null
}

check_blockers() {
  enforce_context_guard

  local found
  found=$(find_blockers)
  if [[ -z "$found" ]]; then
    echo "No blocking PDBs found"
    return 0
  fi

  echo -e "NAMESPACE\tNAME\tHEALTHY\tEXPECTED\tMAX_UNAVAILABLE\tMIN_AVAILABLE"
  echo "$found" | jq -r '[.namespace,.name,.currentHealthy,.expectedPods,(.origMaxUnavailable // "N/A"),(.origMinAvailable // "N/A")] | @tsv'
  echo "Blocking PDBs: $(echo "$found" | wc -l | tr -d ' ')"
  exit 1
}

sweep_blockers() {
  enforce_context_guard

  if [[ -z "$RUN_DIR" ]]; then
    echo "--run-dir is required for sweep" >&2
    exit 1
  fi
  if [[ -n "${PDB_JSON:-}" && "$DRY_RUN" != "true" ]]; then
    echo "PDB_JSON is for offline testing only; use --dry-run with it" >&2
    exit 1
  fi

  local main_file="$RUN_DIR/targets.jsonl"
  local sweep_file="$RUN_DIR/targets_sweep.jsonl"
  local blockers_file
  blockers_file=$(mktemp)
  find_blockers > "$blockers_file"

  local count
  count=$(wc -l < "$blockers_file" | tr -d ' ')
  if [[ "$count" -eq 0 ]]; then
    echo "No blocking PDBs found"
    rm -f "$blockers_file"
    return 0
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    echo "Dry-run sweep for $count blocking PDBs"
  else
    echo "Sweeping $count blocking PDBs"
    mkdir -p "$RUN_DIR"
    touch "$sweep_file"
  fi
  confirm_non_dry_run "sweep" "$count" "$blockers_file"

  local line ns name expected payload patch_out target processed failed skipped
  processed=0
  failed=0
  skipped=0
  echo -e "RESULT\tNAMESPACE\tNAME\tTARGET\tAPI_RESPONSE"
  while IFS= read -r line; do
    ns=$(echo "$line" | jq -r '.namespace')
    name=$(echo "$line" | jq -r '.name')
    expected=$(echo "$line" | jq -r '.expectedPods')

    if [[ "$(echo "$line" | jq -r '.origMaxUnavailable')" == "null" ]]; then
      echo -e "SKIP\t$ns\t$name\tuses minAvailable; patch manually\t"
      skipped=$((skipped + 1))
      continue
    fi

    target="maxUnavailable=$expected,unhealthyPodEvictionPolicy=AlwaysAllow,fluxReconcile=disabled"
    payload=$(jq -cn --argjson m "$expected" '{spec:{maxUnavailable:$m,unhealthyPodEvictionPolicy:"AlwaysAllow"},metadata:{annotations:{"kustomize.toolkit.fluxcd.io/reconcile":"disabled"}}}')

    if [[ "$DRY_RUN" == "true" ]]; then
      if patch_out=$(kubectl patch pdb "$name" -n "$ns" --type merge -p "$payload" --dry-run=server 2>&1); then
        echo -e "OK\t$ns\t$name\t$target\t$(single_line "$patch_out")"
      else
        echo -e "ERROR\t$ns\t$name\t$target\t$(single_line "$patch_out")"
        failed=$((failed + 1))
      fi
    else
      if patch_out=$(kubectl patch pdb "$name" -n "$ns" --type merge -p "$payload" 2>&1); then
        echo -e "OK\t$ns\t$name\t$target\t$(single_line "$patch_out")"
        # Keep the first captured originals: skip PDBs already recorded by prepare or an earlier sweep
        if ! already_recorded "$main_file" "$ns" "$name" && ! already_recorded "$sweep_file" "$ns" "$name"; then
          echo "$line" | jq -c '{namespace,name,origMaxUnavailable,origUnhealthyPodEvictionPolicy,origFluxReconcileAnnotation}' >> "$sweep_file"
        fi
      else
        echo -e "ERROR\t$ns\t$name\t$target\t$(single_line "$patch_out")"
        failed=$((failed + 1))
      fi
    fi
    processed=$((processed + 1))
  done < "$blockers_file"
  rm -f "$blockers_file"

  echo "Sweep complete"
  echo "Processed: $processed, Failed: $failed, Skipped: $skipped"
  if [[ "$DRY_RUN" != "true" ]]; then
    echo "Sweep backup: $sweep_file"
  fi
  if [[ "$failed" -gt 0 ]]; then
    exit 1
  fi
}

case "$ACTION" in
  prepare)
    prepare
    ;;
  apply)
    apply_patch_targets
    ;;
  revert)
    revert_targets
    ;;
  status)
    status_targets
    ;;
  check)
    check_blockers
    ;;
  sweep)
    sweep_blockers
    ;;
  *)
    echo "Unknown action: $ACTION" >&2
    usage
    exit 1
    ;;
esac
