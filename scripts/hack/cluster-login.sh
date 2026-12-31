#!/usr/bin/env bash

# UI env aliases (env.acceptance-ui.template): map API_URL / CONSOLE_* onto the
# APISERVER / kubeadmin fields used by create-secrets / oc login.
if [[ -z "${APISERVER:-}" && -n "${API_URL:-}" ]]; then
  export APISERVER="$API_URL"
fi
if [[ -z "${KUBEADMIN_PASSWORD:-}" && -n "${CONSOLE_PASSWORD:-}" ]]; then
  export KUBEADMIN_PASSWORD="$CONSOLE_PASSWORD"
fi
if [[ -z "${KUBEADMIN_USER:-}" && -n "${CONSOLE_USERNAME:-}" ]]; then
  export KUBEADMIN_USER="$CONSOLE_USERNAME"
fi

is_existing_cluster() {
  case "$(printf '%s' "${INSTALLER:-none}" | tr '[:upper:]' '[:lower:]')" in
    none|cluster-platforms|cluster-platform|cp) return 0 ;; *) return 1 ;; esac
}

is_provisioned_installer() {
  case "$(printf '%s' "${INSTALLER:-none}" | tr '[:upper:]' '[:lower:]')" in
    aws-ipi|rosa|aro|flexy) return 0 ;; *) return 1 ;; esac
}

validate_cluster_env() {
  [[ -n "${APISERVER:-}" ]] || { echo "ERROR: APISERVER required in env/.env" >&2; return 1; }
  [[ -n "${KUBEADMIN_PASSWORD:-}" || -n "${OC_TOKEN:-}" ]] || {
    echo "ERROR: KUBEADMIN_PASSWORD or OC_TOKEN required in env/.env" >&2
    return 1
  }
}

validate_cluster_env_or_provisioned() {
  if is_provisioned_installer; then
    echo "INSTALLER=${INSTALLER} — cluster will be provisioned by pipeline"
    return 0
  fi
  validate_cluster_env
}

cluster_login() {
  validate_cluster_env || return 1
  if [[ -n "${KUBEADMIN_PASSWORD:-}" ]]; then
    echo "Logging in to ${APISERVER} as ${KUBEADMIN_USER:-kubeadmin}..."
    oc login -u "${KUBEADMIN_USER:-kubeadmin}" -p "$KUBEADMIN_PASSWORD" \
      "$APISERVER" --insecure-skip-tls-verify=true
  elif [[ -n "${OC_TOKEN:-}" ]]; then
    echo "Logging in to ${APISERVER} with OC_TOKEN..."
    oc login --server="${APISERVER}" --token="${OC_TOKEN}" --insecure-skip-tls-verify=true
  fi
  echo "  Authenticated as $(oc whoami)"
}

cluster_admin_name() {
  echo "${KUBEADMIN_USER:-kubeadmin}"
}

cluster_admin_token() {
  validate_cluster_env || return 1
  if [[ -n "${OC_TOKEN:-}" ]]; then
    printf '%s' "$OC_TOKEN"
  else
    oc whoami -t
  fi
}

validate_operator_env() {
  local env="${OPERATOR_ENVIRONMENT:-prod}" src="${CATALOG_SOURCE:-redhat-operators}"
  local idx="${KONFLUX_INDEX_IMAGE:-}"
  case "${env,,}" in
    prod)
      if [[ "$src" != "redhat-operators" ]]; then
        echo "ERROR: OPERATOR_ENVIRONMENT=prod requires CATALOG_SOURCE=redhat-operators (got: ${src})" >&2
        return 1
      fi
      ;;
    stage|pre-stage)
      if [[ "$src" == "redhat-operators" ]]; then
        echo "ERROR: OPERATOR_ENVIRONMENT=${env} requires CATALOG_SOURCE=custom-operators (got: ${src})" >&2
        return 1
      fi
      if [[ -z "$idx" ]]; then
        echo "ERROR: OPERATOR_ENVIRONMENT=${env} requires KONFLUX_INDEX_IMAGE to be set" >&2
        return 1
      fi
      ;;
    *)
      echo "ERROR: OPERATOR_ENVIRONMENT must be prod, stage, or pre-stage (got: ${env})" >&2
      return 1
      ;;
  esac
}

cluster_secret_name() {
  [[ -n "${CLUSTER_NAME:-}" ]] || return 1
  printf 'cluster-%s' "${CLUSTER_NAME#cluster-}"
}

cluster_secret_exists() {
  local secret ns="${1:-${NAMESPACE:-pipelines-ci}}"
  secret="$(cluster_secret_name)" || return 1
  oc get secret "$secret" -n "$ns" &>/dev/null
}

# Decode a key from cluster-${CLUSTER_NAME} (empty string if missing).
cluster_secret_get() {
  local key=$1 ns="${2:-${NAMESPACE:-pipelines-ci}}" secret
  secret="$(cluster_secret_name)" || return 1
  oc get secret "$secret" -n "$ns" \
    -o go-template="{{index .data \"${key}\" | base64decode}}" 2>/dev/null || true
}

# UI existing-cluster path: refuse a stale secret that points at another cluster / provisioned installer.
# Set FORCE_CLUSTER_SECRET=true to delete and recreate from the current env via create-secrets.sh.
validate_ui_cluster_secret() {
  local ns="${1:-${NAMESPACE:-pipelines-ci}}"
  local secret want_api got_api got_installer force
  secret="$(cluster_secret_name)" || {
    echo "ERROR: CLUSTER_NAME required" >&2
    return 1
  }
  want_api="${API_URL:-${APISERVER:-}}"
  [[ -n "$want_api" ]] || {
    echo "ERROR: API_URL / APISERVER required to validate ${secret}" >&2
    return 1
  }

  if ! oc get secret "$secret" -n "$ns" &>/dev/null; then
    return 0
  fi

  got_api="$(cluster_secret_get api-url "$ns")"
  got_installer="$(printf '%s' "$(cluster_secret_get installer "$ns")" | tr '[:upper:]' '[:lower:]')"
  force="$(printf '%s' "${FORCE_CLUSTER_SECRET:-false}" | tr '[:upper:]' '[:lower:]')"

  case "$got_installer" in
    aws-ipi|aro|rosa|flexy)
      echo "ERROR: secret ${secret} has installer=${got_installer} (provisioned leftover)." >&2
      echo "  UI workflow requires an existing-cluster secret (installer=none / cluster-platforms)." >&2
      if [[ "$force" == true || "$force" == yes || "$force" == 1 || "$force" == on ]]; then
        echo "  FORCE_CLUSTER_SECRET=${FORCE_CLUSTER_SECRET} — deleting ${secret} for recreate..." >&2
        oc delete secret "$secret" -n "$ns" --ignore-not-found
        return 0
      fi
      echo "  Fix: oc delete secret ${secret} -n ${ns}" >&2
      echo "    or: FORCE_CLUSTER_SECRET=true ENV_FILE=... ./scripts/run-ui-workflow.sh" >&2
      return 1
      ;;
  esac

  if [[ -n "$got_api" && "$got_api" != "$want_api" ]]; then
    echo "ERROR: secret ${secret} api-url does not match env." >&2
    echo "  secret: ${got_api}" >&2
    echo "  env:    ${want_api}" >&2
    if [[ "$force" == true || "$force" == yes || "$force" == 1 || "$force" == on ]]; then
      echo "  FORCE_CLUSTER_SECRET=${FORCE_CLUSTER_SECRET} — deleting ${secret} for recreate..." >&2
      oc delete secret "$secret" -n "$ns" --ignore-not-found
      return 0
    fi
    echo "  Fix: oc delete secret ${secret} -n ${ns}" >&2
    echo "    or: FORCE_CLUSTER_SECRET=true ENV_FILE=... ./scripts/run-ui-workflow.sh" >&2
    return 1
  fi

  echo "  cluster secret ${secret}: api-url and installer match UI env"
  return 0
}
