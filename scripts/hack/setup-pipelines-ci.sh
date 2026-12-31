#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
NAMESPACE="${NAMESPACE:-pipelines-ci}"
FORCE=false MODE=full
SKIP_OPERATOR_INSTALL=false

while [[ $# -gt 0 ]]; do
  case $1 in
    --pvc-only)
      echo "NOTE: shared toolchain PVC removed; use ./scripts/hack/cleanup-pipeline-pvcs.sh --legacy-only"
      exec "$SCRIPT_DIR/cleanup-pipeline-pvcs.sh" --legacy-only --namespace "$NAMESPACE"
      ;;
    --cluster-secret-only) MODE=cluster; shift ;;
    --force) FORCE=true; shift ;;
    --skip-operator-install) SKIP_OPERATOR_INSTALL=true; shift ;;
    -h|--help)
      cat <<EOF
Usage: $0 [--cluster-secret-only] [--force] [--skip-operator-install]

  default:               cluster secret + Tekton tasks/pipeline
  --cluster-secret-only: cluster-\${CLUSTER_NAME} secret only (from env/.env)
  --force:               recreate cluster secret if it exists
  --skip-operator-install: never install OSP here (ignore INSTALL_PIPELINES_OPERATOR from .env).
                           Advanced/local escape hatch only — not used by run-ui-workflow.sh.
                           UI workflow installs OSP in this script when INSTALL_PIPELINES_OPERATOR=true.
  --pvc-only:            (deprecated) run ./scripts/hack/cleanup-pipeline-pvcs.sh --legacy-only

  INSTALLER=cluster-platforms → cluster-ca-cert, OC_TOKEN in secret
  INSTALLER=none            → skips update if secret already has installer=cluster-platforms

  INSTALL_PIPELINES_OPERATOR=true → install + verify OSP, then enable console plugin, then Tekton apply
EOF
      exit 0 ;;
    *) echo "ERROR: unknown arg: $1" >&2; exit 1 ;;
  esac
done

die() { echo "ERROR: $*" >&2; exit 1; }
ENV_FILE="${ENV_FILE:-$REPO_ROOT/env/.env}"
[[ -f "$ENV_FILE" ]] || die "missing $ENV_FILE"
set -a; source "$ENV_FILE"; set +a
# Flag wins over env-file INSTALL_PIPELINES_OPERATOR (env source would otherwise re-enable install).
if [[ "$SKIP_OPERATOR_INSTALL" == true ]]; then
  INSTALL_PIPELINES_OPERATOR=false
  export INSTALL_PIPELINES_OPERATOR
  echo "Skipping operator install (--skip-operator-install; this script will not install OSP)"
fi
NAMESPACE="${NAMESPACE:-pipelines-ci}"
command -v oc >/dev/null || die "oc CLI required"
# shellcheck source=cluster-login.sh
source "$SCRIPT_DIR/cluster-login.sh"

ensure_namespace() {
  oc get namespace "$NAMESPACE" &>/dev/null \
    && echo "Namespace ${NAMESPACE} exists" \
    || { echo "Creating namespace ${NAMESPACE}..."; oc new-project "$NAMESPACE"; }
  oc project "$NAMESPACE" >/dev/null
}

ensure_cluster_secret() {
  [[ -n "${CLUSTER_NAME:-}" ]] || die "CLUSTER_NAME required in env/.env"
  local secret
  secret="$(cluster_secret_name)" || die "CLUSTER_NAME required in env/.env"
  if ! cluster_secret_exists "$NAMESPACE"; then
    echo "Cluster secret ${secret} missing — run ./scripts/hack/create-secrets.sh first"
    bash "$SCRIPT_DIR/create-secrets.sh" || die "create-secrets.sh failed"
  fi
  echo "Cluster secret ${secret} ready"
}

resolve_channel() {
  local ver="${OPERATOR_VERSION:-${UPGRADE_VERSION:-${PRE_UPGRADE_VERSION:-}}}"
  [[ -n "$ver" ]] || die "OPERATOR_VERSION (or UPGRADE_VERSION / PRE_UPGRADE_VERSION) required"
  if [[ -z "${CHANNEL:-}" || "${CHANNEL}" == latest ]]; then
    CHANNEL="pipelines-${ver%.*}"
    export CHANNEL
    echo "CHANNEL=${CHANNEL} (from version=${ver})"
  fi
}

apply_custom_catalog() {
  local env="${OPERATOR_ENVIRONMENT:-${UPGRADE_OPERATOR_ENVIRONMENT:-pre-stage}}"
  local src="${CATALOG_SOURCE:-${UPGRADE_CATALOG_SOURCE:-redhat-operators}}" pod yaml
  [[ "$env" == prod || "$src" == redhat-operators ]] && return 0
  [[ -n "${KONFLUX_INDEX_IMAGE:-}" ]] || die "KONFLUX_INDEX_IMAGE required when OPERATOR_ENVIRONMENT != prod"

  yaml=$(mktemp "${TMPDIR:-/tmp}/catalog.XXXXXX")
  cat >"$yaml" <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: ${src}
  namespace: openshift-marketplace
spec:
  sourceType: grpc
  image: ${KONFLUX_INDEX_IMAGE}
  displayName: ${src}
  updateStrategy:
    registryPoll:
      interval: 30m
EOF
  echo "Applying CatalogSource ${src} (${KONFLUX_INDEX_IMAGE})"
  oc apply -f "$yaml"
  rm -f "$yaml"
  echo "Waiting for CatalogSource ${src}..."
  local deadline=$((SECONDS + 600)) state="" pod=""
  while (( SECONDS < deadline )); do
    state=$(oc get "catalogsource/${src}" -n openshift-marketplace \
      -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null || true)
    if [[ "$state" == READY ]]; then
      echo "CatalogSource ${src} is READY"
      return 0
    fi
    pod=$(oc get pods -n openshift-marketplace -l "olm.catalogSource=${src}" \
      -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
    if [[ -n "$pod" ]]; then
      oc wait --for=condition=Ready "pod/${pod}" -n openshift-marketplace --timeout=60s 2>/dev/null || true
      state=$(oc get "catalogsource/${src}" -n openshift-marketplace \
        -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null || true)
      [[ "$state" == READY ]] && { echo "CatalogSource ${src} is READY"; return 0; }
      echo "  catalog pod ${pod} up; connectionState=${state:-Unknown}..."
    else
      echo "  waiting for catalog pod (connectionState=${state:-Unknown})..."
    fi
    sleep 10
  done
  die "CatalogSource ${src} not ready after 10m (connectionState=${state:-Unknown})"
}

install_pipelines_operator() {
  [[ "$(printf '%s' "${INSTALL_PIPELINES_OPERATOR:-false}" | tr '[:upper:]' '[:lower:]')" == true ]] || {
    echo "Skipping operator install (INSTALL_PIPELINES_OPERATOR=${INSTALL_PIPELINES_OPERATOR:-false})"
    return 0
  }

  resolve_channel
  validate_cluster_env || die "cluster env validation failed"
  cluster_login || die "cluster login failed"

  local ver="${OPERATOR_VERSION:-${UPGRADE_VERSION:-${PRE_UPGRADE_VERSION:-}}}"
  local csv phase
  csv=$(oc get subscription openshift-pipelines-operator-rh -n openshift-operators \
    -o jsonpath='{.status.currentCSV}' 2>/dev/null || true)
  if [[ -n "$csv" && -n "$ver" && "$csv" == *"${ver}"* ]]; then
    phase=$(oc get "csv/${csv}" -n openshift-operators -o jsonpath='{.status.phase}' 2>/dev/null || true)
    if [[ "$phase" == Succeeded ]]; then
      echo "Operator ${ver} already installed (${csv})"
      return 0
    fi
  fi

  local cat_src="${CATALOG_SOURCE:-${UPGRADE_CATALOG_SOURCE:-redhat-operators}}"
  local env="${OPERATOR_ENVIRONMENT:-${UPGRADE_OPERATOR_ENVIRONMENT:-pre-stage}}"
  local idx="${KONFLUX_INDEX_IMAGE:-${UPGRADE_KONFLUX_INDEX_IMAGE:-}}"
  echo "=== Installing OpenShift Pipelines operator (${ver}, ${cat_src}/${CHANNEL}${ver:+, csv=openshift-pipelines-operator-rh.v${ver}}) ==="
  CATALOG_SOURCE="$cat_src" OPERATOR_ENVIRONMENT="$env" KONFLUX_INDEX_IMAGE="$idx" apply_custom_catalog
  CHANNEL="${CHANNEL}" CATALOG_SOURCE="$cat_src" OPERATOR_VERSION="${ver}" \
    bash "$REPO_ROOT/config/operators/install-pipelines.sh"
}

verify_pipelines_install() {
  local n deadline=$((SECONDS + 600))
  echo "=== Verifying OpenShift Pipelines install ==="
  while (( SECONDS < deadline )); do
    if oc get tektonconfig config &>/dev/null; then
      oc wait tektonconfig/config --for=condition=Ready --timeout=60s 2>/dev/null && break
    else
      echo "  waiting for TektonConfig..." >&2
    fi
  done
  oc get tektonconfig config 2>/dev/null || die "TektonConfig config not found — operator install incomplete"
  [[ "$(oc get tektonconfig config --no-headers | awk '{print $3}')" == True ]] \
    || die "TektonConfig not Ready"
  n=$(oc get tektoninstallersets --no-headers 2>/dev/null | wc -l | tr -d ' ')
  [[ "${n:-0}" -gt 0 ]] || die "no TektonInstallerSets found"
  echo "OK: TektonConfig Ready; ${n} TektonInstallerSet(s) present"
}

enable_pipelines_console_plugin() {
  local plugin=pipelines-console-plugin
  local timeout=120 elapsed=0
  local installed
  installed="$(printf '%s' "${INSTALL_PIPELINES_OPERATOR:-false}" | tr '[:upper:]' '[:lower:]')"

  # When this run did not install OSP, do not burn 120s waiting for a CR we will not create.
  if [[ "$installed" != true ]]; then
    if ! oc get "consoleplugin/${plugin}" &>/dev/null; then
      echo "ConsolePlugin ${plugin} not present — skipping enable (OSP not installed by this run)"
      return 0
    fi
  else
    # After OSP install: wait (with timeout) for the ConsolePlugin CR to appear.
    until oc get "consoleplugin/${plugin}" &>/dev/null; do
      if (( elapsed >= timeout )); then
        die "timed out waiting for consoleplugin/${plugin} after OSP install"
      fi
      sleep 5
      elapsed=$((elapsed + 5))
    done
  fi

  if oc get consoles.operator.openshift.io cluster -o jsonpath='{range .spec.plugins[*]}{.}{"\n"}{end}' 2>/dev/null \
    | grep -qxF "$plugin"; then
    echo "Console plugin ${plugin} already enabled"
    return 0
  fi

  echo "=== Enabling ${plugin} on OpenShift console ==="
  if oc get consoles.operator.openshift.io cluster -o jsonpath='{.spec.plugins}' 2>/dev/null | grep -q .; then
    oc patch consoles.operator.openshift.io cluster --type=json \
      -p "[{\"op\":\"add\",\"path\":\"/spec/plugins/-\",\"value\":\"${plugin}\"}]"
  else
    oc patch consoles.operator.openshift.io cluster --type=merge \
      -p "{\"spec\":{\"plugins\":[\"${plugin}\"]}}"
  fi
  echo "Console plugin ${plugin} enabled"
}

case "$MODE" in
  cluster) ensure_namespace; create_cluster_secret; exit 0 ;;
esac

ensure_namespace
ensure_cluster_secret

# Infra owns OSP install when INSTALL_PIPELINES_OPERATOR=true (UI + acceptance workflows).
# The UI PipelineRun passes INSTALL_PIPELINES_OPERATOR=false to release-ui-tests (framework deferred).
install_pipelines_operator
# Verify only when this run installs OSP. Always attempt console-plugin enable so re-runs
# (INSTALL_PIPELINES_OPERATOR=false) still append the plugin when the ConsolePlugin CR exists.
if [[ "$(printf '%s' "${INSTALL_PIPELINES_OPERATOR:-false}" | tr '[:upper:]' '[:lower:]')" == true ]]; then
  verify_pipelines_install
fi
enable_pipelines_console_plugin

echo "=== Applying Tekton Tasks & Pipeline ==="
oc apply -f "$REPO_ROOT/ci/tasks/" -n "$NAMESPACE"
oc apply -f "$REPO_ROOT/ci/pipelines/" -n "$NAMESPACE"
oc get tasks,pipelines -n "$NAMESPACE" -o custom-columns=KIND:.kind,NAME:.metadata.name --no-headers | sed 's/^/  /'

if oc get secret aws-creds -n "$NAMESPACE" &>/dev/null; then
  echo "=== Applying orphan cleanup triggers (hourly) ==="
  oc apply -f "$REPO_ROOT/ci/triggertemplates/" -n "$NAMESPACE"
  oc apply -f "$REPO_ROOT/ci/triggerbindings/" -n "$NAMESPACE"
  oc apply -f "$REPO_ROOT/ci/eventlisteners/" -n "$NAMESPACE"
  oc apply -f "$REPO_ROOT/ci/routes/" -n "$NAMESPACE"
  oc apply -f "$REPO_ROOT/ci/cronjobs/" -n "$NAMESPACE"
  echo "  EventListener: el-cleanup-orphan-clusters"
  echo "  CronJob: cleanup-orphan-clusters (hourly POST to EventListener)"
fi

echo "=== Setup complete ==="
echo "Run acceptance tests:"
echo "  ./scripts/hack/create-pipelinerun.sh"
echo "Run UI acceptance tests:"
echo "  ENV_FILE=env/.env.acceptance-ui ./scripts/run-ui-workflow.sh"
echo "Run upgrade tests (INSTALLER=aws-ipi):"
echo "  ./scripts/run-upgrade-tests.sh"
