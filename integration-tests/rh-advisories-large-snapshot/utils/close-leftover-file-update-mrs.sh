#!/usr/bin/env bash
#
# rh-advisories-large-snapshot only.
#
# Close leftover GitLab file-updates MRs for this suite's dummy App Interface
# file. The static image pool reuses the same component digest every run, so
# process-file-updates reuses an open MR with identical content. That currently
# crashes bash run-file-updates (jq fromjson on mixed jsonBuildInfo). Other e2e
# suites build unique images and do not hit this, so this helper is not shared.
#
# Usage:
#   close-leftover-file-update-mrs.sh <repo_url_or_project> <file_path>
#
# Token (first match wins):
#   GITLAB_TOKEN
#   FILE_UPDATES_SECRET_YAML  - decrypted k8s Secret YAML (multi-doc OK)
#                               keys: gitlab_access_token, optional gitlab_host
#   FILE_UPDATES_SECRET_NAMESPACE - kubectl look-up of a Secret with those keys
#
# Optional:
#   GITLAB_HOST - API host including scheme (default https://gitlab.cee.redhat.com)
#
# Only MRs titled "[Konflux release] ..." that change <file_path> are closed.
# Cleanup must not fail the caller; this script exits 0 unless required args
# are missing.

set -euo pipefail

REPO_OR_PROJECT="${1:-}"
FILE_PATH="${2:-}"

if [ -z "${REPO_OR_PROJECT}" ] || [ -z "${FILE_PATH}" ]; then
    echo "error: missing parameter" >&2
    echo "Usage: $0 <repo_url_or_project> <file_path>" >&2
    exit 1
fi

# Accept a full GitLab URL or a group/project path.
if [[ "${REPO_OR_PROJECT}" == http://* ]] || [[ "${REPO_OR_PROJECT}" == https://* ]]; then
    project_path="${REPO_OR_PROJECT#https://}"
    project_path="${project_path#http://}"
    project_path="${project_path#*/}"
else
    project_path="${REPO_OR_PROJECT}"
fi
project_path="${project_path%/}"
project_path="${project_path%.git}"

if [ -z "${project_path}" ] || [[ "${project_path}" != */* ]]; then
    echo "error: could not parse GitLab project path from '${REPO_OR_PROJECT}'" >&2
    exit 1
fi

gitlab_host="${GITLAB_HOST:-https://gitlab.cee.redhat.com}"
gitlab_token="${GITLAB_TOKEN:-}"

normalize_gitlab_host() {
    local host="$1"
    [ -n "${host}" ] || return 0
    if [[ "${host}" != http://* ]] && [[ "${host}" != https://* ]]; then
        host="https://${host}"
    fi
    gitlab_host="${host}"
}

read_token_from_secret_yaml() {
    local yaml_file="$1"
    if [ ! -f "${yaml_file}" ]; then
        return 1
    fi
    local token_b64 token_plain host_b64 host_plain
    token_plain="$(yq -r '. | select(.stringData.gitlab_access_token != null) | .stringData.gitlab_access_token' \
        "${yaml_file}" 2>/dev/null | awk 'NF {print; exit}')"
    token_b64="$(yq -r '. | select(.data.gitlab_access_token != null) | .data.gitlab_access_token' \
        "${yaml_file}" 2>/dev/null | awk 'NF {print; exit}')"
    if [ -n "${token_plain}" ]; then
        gitlab_token="${token_plain}"
    elif [ -n "${token_b64}" ]; then
        gitlab_token="$(printf '%s' "${token_b64}" | base64 -d)"
    else
        return 1
    fi
    host_plain="$(yq -r '. | select(.stringData.gitlab_host != null) | .stringData.gitlab_host' \
        "${yaml_file}" 2>/dev/null | awk 'NF {print; exit}')"
    host_b64="$(yq -r '. | select(.data.gitlab_host != null) | .data.gitlab_host' \
        "${yaml_file}" 2>/dev/null | awk 'NF {print; exit}')"
    if [ -n "${host_plain}" ]; then
        normalize_gitlab_host "${host_plain}"
    elif [ -n "${host_b64}" ]; then
        normalize_gitlab_host "$(printf '%s' "${host_b64}" | base64 -d)"
    fi
}

read_token_from_cluster() {
    local ns="${1:-}"
    [ -n "${ns}" ] || return 1
    local secret_name
    secret_name="$(kubectl get secret -n "${ns}" -o json 2>/dev/null \
        | jq -r '.items[] | select(.data.gitlab_access_token != null) | .metadata.name' \
        | awk 'NF {print; exit}')"
    [ -n "${secret_name}" ] || return 1
    gitlab_token="$(kubectl get secret "${secret_name}" -n "${ns}" \
        -o jsonpath='{.data.gitlab_access_token}' | base64 -d)"
    local host_b64
    host_b64="$(kubectl get secret "${secret_name}" -n "${ns}" \
        -o jsonpath='{.data.gitlab_host}' 2>/dev/null || true)"
    if [ -n "${host_b64}" ]; then
        local host_plain
        host_plain="$(printf '%s' "${host_b64}" | base64 -d)"
        if [[ "${host_plain}" != http://* ]] && [[ "${host_plain}" != https://* ]]; then
            host_plain="https://${host_plain}"
        fi
        gitlab_host="${host_plain}"
    fi
}

if [ -z "${gitlab_token}" ] && [ -n "${FILE_UPDATES_SECRET_YAML:-}" ]; then
    read_token_from_secret_yaml "${FILE_UPDATES_SECRET_YAML}" || true
fi
if [ -z "${gitlab_token}" ] && [ -n "${FILE_UPDATES_SECRET_NAMESPACE:-}" ]; then
    read_token_from_cluster "${FILE_UPDATES_SECRET_NAMESPACE}" || true
fi

if [ -z "${gitlab_token}" ]; then
    echo "warning: no GitLab token (GITLAB_TOKEN / FILE_UPDATES_SECRET_YAML / cluster Secret); skipping MR cleanup" >&2
    exit 0
fi

gitlab_host="${gitlab_host%/}"
encoded_project="$(jq -nr --arg p "${project_path}" '$p | @uri')"
api="${gitlab_host}/api/v4/projects/${encoded_project}"

gitlab_get() {
    local url="$1"
    set +x
    curl --retry 3 -sS --fail-with-body \
        --header "PRIVATE-TOKEN: ${gitlab_token}" \
        "${url}"
}

gitlab_close_mr() {
    local iid="$1"
    local web_url="$2"
    local body http_code
    set +x
    body="$(mktemp)"
    http_code="$(curl --retry 3 -sS -o "${body}" -w "%{http_code}" \
        --header "PRIVATE-TOKEN: ${gitlab_token}" \
        --header "Content-Type: application/json" \
        -X PUT \
        --data '{"state_event":"close"}' \
        "${api}/merge_requests/${iid}")"
    rm -f "${body}"
    if [ "${http_code}" = "200" ]; then
        echo "   ✓ Closed ${web_url}"
        return 0
    fi
    echo "   ⚠ Failed to close ${web_url} (HTTP ${http_code})" >&2
    return 1
}

mr_touches_file() {
    local iid="$1"
    local changes
    changes="$(gitlab_get "${api}/merge_requests/${iid}/changes" 2>/dev/null || true)"
    if [ -z "${changes}" ]; then
        return 1
    fi
    jq -e --arg path "${FILE_PATH}" '
        (.changes // [])
        | map(.new_path, .old_path)
        | map(select(. != null))
        | index($path) != null
    ' >/dev/null <<< "${changes}"
}

echo "Checking for leftover [Konflux release] MRs on ${project_path} that change ${FILE_PATH}..."

matching="$(mktemp)"
trap 'rm -f "${matching}"' EXIT

page=1
while true; do
    mrs="$(gitlab_get "${api}/merge_requests?state=opened&per_page=50&page=${page}" 2>/dev/null || true)"
    if [ -z "${mrs}" ] || [ "${mrs}" = "[]" ]; then
        break
    fi
    if ! jq -e 'type == "array"' >/dev/null 2>&1 <<< "${mrs}"; then
        echo "warning: unexpected GitLab list response; skipping MR cleanup" >&2
        exit 0
    fi
    count="$(jq 'length' <<< "${mrs}")"
    if [ "${count}" -eq 0 ]; then
        break
    fi

    while IFS=$'\t' read -r iid title web_url; do
        [ -n "${iid}" ] || continue
        case "${title}" in
            "[Konflux release]"*)
                ;;
            *)
                continue
                ;;
        esac
        if mr_touches_file "${iid}"; then
            printf '%s\t%s\t%s\n' "${iid}" "${title}" "${web_url}" >> "${matching}"
        fi
    done < <(jq -r '.[] | [.iid, .title, .web_url] | @tsv' <<< "${mrs}")

    if [ "${count}" -lt 50 ]; then
        break
    fi
    page=$((page + 1))
done

if [ ! -s "${matching}" ]; then
    echo "   ✓ No matching open file-updates MRs"
    exit 0
fi

found="$(wc -l < "${matching}" | tr -d ' ')"
echo "   Found ${found} leftover file-updates MR(s):"
while IFS=$'\t' read -r iid title web_url; do
    echo "     - ${web_url}  (${title})"
done < "${matching}"

closed=0
while IFS=$'\t' read -r iid title web_url; do
    if gitlab_close_mr "${iid}" "${web_url}"; then
        closed=$((closed + 1))
    fi
done < "${matching}"

echo "   ✓ Closed ${closed}/${found} leftover file-updates MR(s)"
exit 0
