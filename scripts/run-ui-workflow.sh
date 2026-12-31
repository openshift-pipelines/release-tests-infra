#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HACK_DIR="$SCRIPT_DIR/hack"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="${ENV_FILE:-$REPO_ROOT/env/.env.acceptance-ui}"

[[ -f "$ENV_FILE" ]] || {
  echo "ERROR: $ENV_FILE not found (cp env/env.acceptance-ui.template env/.env.acceptance-ui)" >&2
  exit 1
}
export ENV_FILE
set -a; source "$ENV_FILE"; set +a
# Match create-secrets / create-pipelinerun-ui secret naming.
INSTALLER="${INSTALLER:-none}"
CLUSTER_NAME="${CLUSTER_NAME#cluster-}"
export INSTALLER CLUSTER_NAME

# shellcheck source=hack/cluster-login.sh
source "$HACK_DIR/cluster-login.sh"

# UI workflow targets an existing cluster only. Provision first (e.g.
# provision-cluster-local.sh), then set INSTALLER=none in env/.env.acceptance-ui.
if is_provisioned_installer; then
  echo "ERROR: INSTALLER=${INSTALLER} is not supported for the UI workflow." >&2
  echo "  Provision the cluster first (e.g. ./scripts/hack/provision-cluster-local.sh)," >&2
  echo "  copy .clusters/<name>/cluster.env into env/.env.acceptance-ui (INSTALLER=none)," >&2
  echo "  then re-run." >&2
  exit 1
fi

validate_cluster_env || exit 1

[[ -n "${API_URL:-}${APISERVER:-}" ]] || {
  echo "ERROR: API_URL required in $ENV_FILE for UI tests" >&2
  exit 1
}
[[ -n "${CONSOLE_URL:-}" ]] || {
  echo "ERROR: CONSOLE_URL required in $ENV_FILE for UI tests" >&2
  exit 1
}
[[ -n "${CONSOLE_USERNAME:-}${KUBEADMIN_USER:-}" ]] || {
  echo "ERROR: CONSOLE_USERNAME required in $ENV_FILE for UI tests" >&2
  exit 1
}
# Browser login uses AUTH_TYPE=kube:admin — password required (token alone is not enough).
[[ -n "${CONSOLE_PASSWORD:-}${KUBEADMIN_PASSWORD:-}" ]] || {
  echo "ERROR: CONSOLE_PASSWORD (or KUBEADMIN_PASSWORD) required in $ENV_FILE for UI tests" >&2
  exit 1
}

is_enabled() {
  case "$(printf '%s' "${1:-false}" | tr '[:upper:]' '[:lower:]')" in
    true|yes|1|on) return 0 ;; *) return 1 ;; esac
}

echo "============================================================"
echo "  release-tests-infra UI workflow"
echo "  Operator: ${OPERATOR_VERSION}  Channel: ${CHANNEL:-pipelines-${OPERATOR_VERSION%.*}}"
echo "  Environment: ${OPERATOR_ENVIRONMENT:-pre-stage}"
echo "  Console: ${CONSOLE_URL}  user=${CONSOLE_USERNAME:-${KUBEADMIN_USER:-kubeadmin}}"
echo "  Markers: ${MARKERS:-sanity}"
echo "  Infra install: pipelines=${INSTALL_PIPELINES_OPERATOR:-true}  logging=${INSTALL_LOGGING_OPERATOR:-false}  serverless=${INSTALL_SERVERLESS_OPERATOR:-false}"
echo "  Framework: INSTALL_PIPELINES_OPERATOR=false (OSP install handled by infra for now)"
echo "============================================================"

cluster_login

NS="${NAMESPACE:-pipelines-ci}"
# Refuse / rotate a stale cluster-* secret before create-secrets skips an existing one.
if cluster_secret_exists "$NS"; then
  echo "=== Validating existing cluster secret ==="
  validate_ui_cluster_secret "$NS" || exit 1
fi

echo "=== Step 1: Create secrets ==="
"$HACK_DIR/create-secrets.sh"

# Re-validate after create (covers force-delete + recreate path).
if cluster_secret_exists "$NS"; then
  validate_ui_cluster_secret "$NS" || exit 1
fi

if is_enabled "${INSTALL_LOGGING_OPERATOR:-false}"; then
  echo "=== Installing Logging operator ==="
  bash "$REPO_ROOT/config/operators/install-logging.sh"
fi

if is_enabled "${INSTALL_SERVERLESS_OPERATOR:-false}"; then
  echo "=== Installing Serverless operator ==="
  bash "$REPO_ROOT/config/operators/install-serverless.sh"
fi

echo "=== Setting up Tekton pipelines-ci (installs OSP when INSTALL_PIPELINES_OPERATOR=true) ==="
"$HACK_DIR/setup-pipelines-ci.sh"

echo "=== Creating UI acceptance PipelineRun ==="
"$HACK_DIR/create-pipelinerun-ui.sh"

echo "=== UI workflow complete ==="
