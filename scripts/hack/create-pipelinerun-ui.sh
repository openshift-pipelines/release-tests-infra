#!/usr/bin/env bash
# Create an acceptance-ui-tests PipelineRun from env/.env.acceptance-ui
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
ENV_FILE="${ENV_FILE:-$REPO_ROOT/env/.env.acceptance-ui}"
export ENV_FILE

die() { echo "ERROR: $*" >&2; exit 1; }

env_file_get() {
  local key=$1 file=$2 line val
  [[ -f "$file" ]] || return 1
  line=$(grep -E "^[[:space:]]*${key}=" "$file" 2>/dev/null | tail -1) || return 1
  val="${line#*=}"
  val="${val#"${val%%[![:space:]]*}"}"
  val="${val%"${val##*[![:space:]]}"}"
  val="${val%\"}"; val="${val#\"}"
  val="${val%\'}"; val="${val#\'}"
  printf '%s' "$val"
}

normalize_bool() {
  case "$(printf '%s' "${1:-false}" | tr '[:upper:]' '[:lower:]')" in
    true|yes|1|on) printf '%s' true ;;
    *) printf '%s' false ;;
  esac
}

is_enabled() {
  [[ "$(normalize_bool "${1:-false}")" == true ]]
}

load_post_test_flags() {
  SEND_SLACK_NOTIFICATION=$(normalize_bool "$(env_file_get SEND_SLACK_NOTIFICATION "$ENV_FILE")")
  # Infra installs OSP (setup-pipelines-ci). Always tell the UI framework not to install.
  INSTALL_PIPELINES_OPERATOR=false
  INSTALL_LOGGING_OPERATOR=$(normalize_bool "$(env_file_get INSTALL_LOGGING_OPERATOR "$ENV_FILE")")
  INSTALL_SERVERLESS_OPERATOR=$(normalize_bool "$(env_file_get INSTALL_SERVERLESS_OPERATOR "$ENV_FILE")")
  SETUP_TESTING_ACCOUNTS=$(normalize_bool "$(env_file_get SETUP_TESTING_ACCOUNTS "$ENV_FILE")")
  OSP_INSTALL_METHOD="$(env_file_get OSP_INSTALL_METHOD "$ENV_FILE" || true)"
  OSP_INSTALL_METHOD="${OSP_INSTALL_METHOD:-ui}"
  export SEND_SLACK_NOTIFICATION INSTALL_PIPELINES_OPERATOR INSTALL_LOGGING_OPERATOR \
    INSTALL_SERVERLESS_OPERATOR SETUP_TESTING_ACCOUNTS OSP_INSTALL_METHOD
}

_SAVED_MARKERS="" _HAS_MARKERS=""
_save_cli_overrides() {
  if [[ -n "${MARKERS+x}" ]]; then _SAVED_MARKERS="$MARKERS"; _HAS_MARKERS=1; fi
}
_restore_cli_overrides() {
  if [[ -n "$_HAS_MARKERS" ]]; then export MARKERS="$_SAVED_MARKERS"; fi
}

load_env() {
  [[ -f "$ENV_FILE" ]] || die "missing $ENV_FILE (cp env/env.acceptance-ui.template env/.env.acceptance-ui)"
  _save_cli_overrides
  set -a; source "$ENV_FILE"; set +a
  _restore_cli_overrides
  load_post_test_flags
  # shellcheck source=cluster-login.sh
  source "$SCRIPT_DIR/cluster-login.sh"
  # Defaults under set -u; match create-secrets / cluster_secret_name (strip leading cluster-).
  INSTALLER="${INSTALLER:-none}"
  CLUSTER_NAME="${CLUSTER_NAME#cluster-}"
  export INSTALLER CLUSTER_NAME
}

ci_config_get() {
  local ver="$1" key="$2" cfg="${REPO_ROOT}/ci-config.yaml"
  [[ -f "$cfg" ]] || return 1
  python3 -c "
import yaml, sys
with open('$cfg') as f:
    c = yaml.safe_load(f)
ver = '$ver'
keys = '$key'.split('.')
v = c.get(ver)
if v is None:
    sys.exit(1)
for k in keys:
    if isinstance(v, dict):
        v = v.get(k)
    else:
        sys.exit(1)
if v is None:
    sys.exit(1)
print(v, end='')
" 2>/dev/null
}

detect_ocp_minor() {
  local raw="${OPENSHIFT_VERSION:-}"
  # Match major.minor anywhere: 4.19, stable-4.19, candidate-4.20.1 (not only ^digits).
  if [[ "$raw" =~ ([0-9]+)\.([0-9]+) ]]; then
    printf '%s.%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
    return 0
  fi
  # UI is existing-cluster only: fall back to the cluster we are logged into.
  # Bare OPENSHIFT_VERSION=stable (no digits) needs this, or an explicit GIT_UI_TESTS_BRANCH.
  if is_existing_cluster && command -v oc &>/dev/null; then
    raw=$(oc get clusterversion version -o jsonpath='{.status.desired.version}' 2>/dev/null || true)
    if [[ "$raw" =~ ([0-9]+)\.([0-9]+) ]]; then
      printf '%s.%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
      return 0
    fi
  fi
  return 1
}

resolve_from_ci_config() {
  [[ -n "${OPERATOR_VERSION:-}" ]] || die "OPERATOR_VERSION required in $ENV_FILE"
  local ver="${OPERATOR_VERSION%.*}"

  if [[ -z "${CHANNEL:-}" || "${CHANNEL}" == latest ]]; then
    CHANNEL=$(ci_config_get "$ver" channel) \
      || CHANNEL="pipelines-${ver}"
    export CHANNEL
  fi

  if [[ -z "${GIT_UI_TESTS_BRANCH:-}" ]]; then
    local ocp_ver branch
    ocp_ver=$(detect_ocp_minor) || true
    if [[ -n "$ocp_ver" ]]; then
      branch=$(ci_config_get "$ocp_ver" release-ui-tests.revision) || true
      if [[ -n "$branch" ]]; then
        GIT_UI_TESTS_BRANCH="$branch"
        export GIT_UI_TESTS_BRANCH
        echo "    GIT_UI_TESTS_BRANCH=${GIT_UI_TESTS_BRANCH} (ci-config.yaml ocp ${ocp_ver})"
      else
        echo "WARNING: no release-ui-tests mapping for OCP ${ocp_ver} in ci-config.yaml" >&2
      fi
    else
      echo "WARNING: cannot detect OCP version — set OPENSHIFT_VERSION=4.xx in $ENV_FILE or GIT_UI_TESTS_BRANCH" >&2
    fi
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      cat <<EOF
Usage: $0

Creates an acceptance-ui-tests PipelineRun and exits immediately.
Env file: ENV_FILE=env/.env.acceptance-ui (default)

UI targets an existing cluster only (INSTALLER=none / cluster-platforms).
OSP / logging / serverless install is handled by the infra workflow
(setup-pipelines-ci / run-ui-workflow); this script always passes
INSTALL_PIPELINES_OPERATOR=false to the framework.

Params (including PYTEST_ARGS with embedded quotes) are YAML-serialized safely.
Default KEEP_CLUSTER=true for the existing-cluster UI path.

FORCE_CLUSTER_SECRET=true rotates a mismatched cluster-\${CLUSTER_NAME} secret.
Workspace PVC cleanup: ./scripts/hack/cleanup-pipeline-pvcs.sh --finished
EOF
      exit 0 ;;
    *) die "unknown arg: $1 (try --help)" ;;
  esac
done

write_pipelinerun() {
  local pr pr_name
  pr="$(mktemp "${TMPDIR:-/tmp}/pipelinerun-ui.XXXXXX")"
  trap 'rm -f "$pr"' RETURN

  # Serialize params with PyYAML so embedded quotes in PYTEST_ARGS/MARKERS stay valid YAML.
  # UI targets an existing cluster — default KEEP_CLUSTER=true so finally destroy is a no-op.
  KEEP_CLUSTER="$(normalize_bool "${KEEP_CLUSTER:-true}")"
  export KEEP_CLUSTER
  export PREFIX NS
  export INSTALLER BASE_DOMAIN AWS_REGION AZURE_LOCATION OPENSHIFT_VERSION CLUSTER_LIFETIME ARCH
  export CHANNEL CLUSTER_NAME API_URL APISERVER CONSOLE_URL CONSOLE_USERNAME KUBEADMIN_USER
  export GIT_UI_TESTS_URI GIT_UI_TESTS_BRANCH UI_IMAGE OSP_INSTALL_METHOD
  export INSTALL_LOGGING_OPERATOR INSTALL_SERVERLESS_OPERATOR SETUP_TESTING_ACCOUNTS
  export KONFLUX_INDEX_IMAGE OPERATOR_ENVIRONMENT OPERATOR_VERSION GIT_INFRA_BRANCH
  export MARKERS PYTEST_ARGS APP_TIMEOUT AUTH_TYPE CAPTURE_SCREENSHOTS CAPTURE_RECORDINGS
  export UPLOAD_RECORDINGS_ON_FAILURE SEND_SLACK_NOTIFICATION
  export PIPELINE_WORKSPACE_SIZE PIPELINE_WORKSPACE_ACCESS_MODE PIPELINE_WORKSPACE_STORAGE_CLASS

  python3 - "$pr" <<'PY'
import os, sys
import yaml

out = sys.argv[1]

def env(key, default=""):
    return os.environ.get(key, default)

params = [
    ("INSTALLER", env("INSTALLER", "none")),
    ("BASE_DOMAIN", env("BASE_DOMAIN", "aws.ospqa.com")),
    ("AWS_REGION", env("AWS_REGION", "us-east-2")),
    ("AZURE_LOCATION", env("AZURE_LOCATION", "eastus")),
    ("OPENSHIFT_VERSION", env("OPENSHIFT_VERSION", "stable")),
    ("KEEP_CLUSTER", env("KEEP_CLUSTER", "true")),
    ("CLUSTER_LIFETIME", env("CLUSTER_LIFETIME", "6h")),
    ("ARCH", env("ARCH", "linux/amd64")),
    ("CHANNEL", env("CHANNEL")),
    ("CLUSTER_NAME", env("CLUSTER_NAME")),
    ("API_URL", env("API_URL") or env("APISERVER")),
    ("CONSOLE_URL", env("CONSOLE_URL")),
    ("CONSOLE_USERNAME", env("CONSOLE_USERNAME") or env("KUBEADMIN_USER", "kubeadmin")),
    ("GIT_UI_TESTS_URI", env("GIT_UI_TESTS_URI", "https://github.com/openshift-pipelines/release-ui-tests.git")),
    ("GIT_UI_TESTS_BRANCH", env("GIT_UI_TESTS_BRANCH")),
    ("UI_IMAGE", env("UI_IMAGE", "quay.io/openshift-pipeline/ui-ci:latest")),
    ("INSTALL_PIPELINES_OPERATOR", "false"),
    ("OSP_INSTALL_METHOD", env("OSP_INSTALL_METHOD", "ui")),
    ("INSTALL_LOGGING_OPERATOR", env("INSTALL_LOGGING_OPERATOR", "false")),
    ("INSTALL_SERVERLESS_OPERATOR", env("INSTALL_SERVERLESS_OPERATOR", "false")),
    ("SETUP_TESTING_ACCOUNTS", env("SETUP_TESTING_ACCOUNTS", "false")),
    ("KONFLUX_INDEX_IMAGE", env("KONFLUX_INDEX_IMAGE")),
    ("OPERATOR_ENVIRONMENT", env("OPERATOR_ENVIRONMENT", "pre-stage")),
    ("OPERATOR_VERSION", env("OPERATOR_VERSION")),
    ("GIT_INFRA_BRANCH", env("GIT_INFRA_BRANCH", "main")),
    ("MARKERS", env("MARKERS", "sanity")),
    ("PYTEST_ARGS", env("PYTEST_ARGS")),
    ("APP_TIMEOUT", env("APP_TIMEOUT", "90000")),
    ("AUTH_TYPE", env("AUTH_TYPE", "kube:admin")),
    ("CAPTURE_SCREENSHOTS", env("CAPTURE_SCREENSHOTS", "true")),
    ("CAPTURE_RECORDINGS", env("CAPTURE_RECORDINGS", "true")),
    ("UPLOAD_RECORDINGS_ON_FAILURE", env("UPLOAD_RECORDINGS_ON_FAILURE", "false")),
    ("SEND_SLACK_NOTIFICATION", env("SEND_SLACK_NOTIFICATION", "false")),
]

workspace = {
    "name": "data",
    "volumeClaimTemplate": {
        "metadata": {
            "labels": {
                "app": "release-tests-infra",
                "release-tests-infra/pvc-role": "pipelinerun-workspace",
            }
        },
        "spec": {
            "accessModes": [env("PIPELINE_WORKSPACE_ACCESS_MODE", "ReadWriteOnce")],
            "resources": {
                "requests": {"storage": env("PIPELINE_WORKSPACE_SIZE", "5Gi")}
            },
        },
    },
}
sc = env("PIPELINE_WORKSPACE_STORAGE_CLASS")
if sc:
    workspace["volumeClaimTemplate"]["spec"]["storageClassName"] = sc

doc = {
    "apiVersion": "tekton.dev/v1",
    "kind": "PipelineRun",
    "metadata": {"generateName": env("PREFIX")},
    "spec": {
        "pipelineRef": {"name": "acceptance-ui-tests"},
        "params": [{"name": n, "value": v} for n, v in params],
        "timeouts": {"pipeline": "3h"},
        "workspaces": [workspace],
    },
}

with open(out, "w", encoding="utf-8") as f:
    yaml.safe_dump(doc, f, default_flow_style=False, allow_unicode=True, sort_keys=False)
PY

  pr_name=$(oc create -f "$pr" -n "$NS" -o jsonpath='{.metadata.name}') &&
  echo "PipelineRun: pipelinerun.tekton.dev/${pr_name}" &&
  echo "    SEND_SLACK_NOTIFICATION=$(oc get pipelinerun "$pr_name" -n "$NS" -o jsonpath='{.spec.params[?(@.name=="SEND_SLACK_NOTIFICATION")].value}')" &&
  echo "    KEEP_CLUSTER=$(oc get pipelinerun "$pr_name" -n "$NS" -o jsonpath='{.spec.params[?(@.name=="KEEP_CLUSTER")].value}')"
}

preflight() {
  command -v oc >/dev/null || die "oc CLI required"

  NS="${NAMESPACE:-pipelines-ci}"

  # UI PipelineRun targets an existing cluster only (same as run-ui-workflow.sh).
  if is_provisioned_installer; then
    die "INSTALLER=${INSTALLER} is not supported for UI.
Provision first (e.g. ./scripts/hack/provision-cluster-local.sh), copy
.clusters/<name>/cluster.env into env/.env.acceptance-ui with INSTALLER=none, then re-run."
  fi

  for v in CLUSTER_NAME OPERATOR_VERSION CONSOLE_URL; do
    [[ -n "${!v:-}" ]] || die "$v required in $ENV_FILE"
  done
  [[ -n "${API_URL:-}${APISERVER:-}" ]] \
    || die "API_URL required in $ENV_FILE"
  [[ -n "${CONSOLE_USERNAME:-}${KUBEADMIN_USER:-}" ]] \
    || die "CONSOLE_USERNAME required in $ENV_FILE"
  # Browser login needs a password; OC_TOKEN alone is not enough for AUTH_TYPE=kube:admin.
  [[ -n "${CONSOLE_PASSWORD:-}${KUBEADMIN_PASSWORD:-}" ]] \
    || die "CONSOLE_PASSWORD (or KUBEADMIN_PASSWORD) required in $ENV_FILE"

  validate_operator_env || exit 1

  cluster_secret_exists "$NS" \
    || die "secret $(cluster_secret_name) missing in $NS (run ./scripts/hack/setup-pipelines-ci.sh)"
  validate_ui_cluster_secret "$NS" || exit 1
  # FORCE_CLUSTER_SECRET may have deleted a stale secret — recreate from current env.
  if ! cluster_secret_exists "$NS"; then
    bash "$SCRIPT_DIR/create-secrets.sh" || die "create-secrets.sh failed (recreate after secret rotate)"
    cluster_secret_exists "$NS" \
      || die "secret $(cluster_secret_name) still missing after recreate"
    validate_ui_cluster_secret "$NS" || exit 1
  fi

  # Auto-create other test secrets if missing
  if ! oc get secret github -n "$NS" &>/dev/null; then
    bash "$SCRIPT_DIR/create-secrets.sh" || die "create-secrets.sh failed"
  fi

  oc get pipeline acceptance-ui-tests -n "$NS" &>/dev/null \
    || die "pipeline acceptance-ui-tests missing in $NS (run ./scripts/hack/setup-pipelines-ci.sh)"

  if is_enabled "${SEND_SLACK_NOTIFICATION}"; then
    oc get secret coreos-tektondev-webhook -n "$NS" &>/dev/null \
      || die "slack webhook secret missing in $NS (run ./scripts/hack/create-secrets.sh)"
    echo "    slack notification: enabled"
  else
    echo "    slack notification: disabled (SEND_SLACK_NOTIFICATION=${SEND_SLACK_NOTIFICATION})"
  fi
}

load_env
preflight
resolve_from_ci_config

[[ -n "${GIT_UI_TESTS_BRANCH:-}" ]] \
  || die "GIT_UI_TESTS_BRANCH required (set in $ENV_FILE, OPENSHIFT_VERSION=4.xx|stable-4.xx, or add to ci-config.yaml)"

MARKERS="${MARKERS:-sanity}"

case "${INSTALLER,,}" in
  none|cluster-platforms|cluster-platform|cp) _installer_tag="cp-" ;;
  aws-ipi|aro|rosa) _installer_tag="${INSTALLER,,}-" ;;
  *) _installer_tag="" ;;
esac
_osp_short=$(echo "${OPERATOR_VERSION}" | sed 's/\.//g')
_env_short="${OPERATOR_ENVIRONMENT:-prod}"
_ocp_minor=$(detect_ocp_minor || true)
_ocp_short=""
if [[ -n "$_ocp_minor" ]]; then
  _ocp_short="${_ocp_minor//./}"
fi
[[ -z "$_ocp_short" ]] && _ocp_short="ocp"
PREFIX="acceptance-ui-tests-${_installer_tag}${_osp_short}-${_env_short}-on-${_ocp_short}-"

echo "=== PipelineRun → ${NS}  pipeline=acceptance-ui-tests  installer=${INSTALLER:-none}  cluster=${CLUSTER_NAME}  operator=${OPERATOR_VERSION}  channel=${CHANNEL}  ui-tests-branch=${GIT_UI_TESTS_BRANCH} ==="
echo "    console: ${CONSOLE_URL}  user=${CONSOLE_USERNAME:-${KUBEADMIN_USER:-kubeadmin}}"
echo "    markers: ${MARKERS}"
echo "    app_timeout: ${APP_TIMEOUT:-90000}  auth_type: ${AUTH_TYPE:-kube:admin}  capture_screenshots: ${CAPTURE_SCREENSHOTS:-true}  capture_recordings: ${CAPTURE_RECORDINGS:-true}  upload_recordings_on_failure: ${UPLOAD_RECORDINGS_ON_FAILURE:-false}"
echo "    framework INSTALL_PIPELINES_OPERATOR=false (OSP installed by infra)"
echo "    framework logging=${INSTALL_LOGGING_OPERATOR:-false}  serverless=${INSTALL_SERVERLESS_OPERATOR:-false}  method=${OSP_INSTALL_METHOD:-ui}"
echo "    setup testing accounts: ${SETUP_TESTING_ACCOUNTS:-false}"
echo "    slack notification: ${SEND_SLACK_NOTIFICATION}"

write_pipelinerun
