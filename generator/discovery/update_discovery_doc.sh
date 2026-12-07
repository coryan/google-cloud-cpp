#!/usr/bin/env bash
#
# Copyright 2024 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     https://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

set -euo pipefail

source "$(dirname "$0")/../../ci/lib/init.sh"
source module ci/lib/io.sh

function is_compute_service_proto() {
  local proto_path="$1"
  [[ "${proto_path}" =~ ^protos/google/cloud/compute/[^/\\]+/[^/\\]+/[^/\\]+\.proto$ ]] &&
    [[ "${proto_path}" != protos/google/cloud/compute/*/internal/* ]]
}

function add_service_to_librarian_yaml() {
  local proto_path="$1"
  local librarian_yaml="${2:-${PROJECT_ROOT}/${LIBRARIAN_YAML_RELATIVE_PATH}}"
  if ! is_compute_service_proto "${proto_path}"; then
    return 0
  fi

  local service_proto_path="${proto_path#protos/}"
  local product_path="${service_proto_path%/*.proto}"
  local initial_copyright_year
  initial_copyright_year=$(date -u +"%Y")

  if awk -v target="${service_proto_path}" '
    /^[[:space:]]*-[[:space:]]+service_proto_path:[[:space:]]+/ {
      val = $0
      sub(/^[[:space:]]*-[[:space:]]+service_proto_path:[[:space:]]+/, "", val)
      sub(/[[:space:]]+$/, "", val)
      gsub(/^["\047]|["\047]$/, "", val)
      if (val == target) {
        found = 1
        exit 0
      }
    }
    END { exit(found ? 0 : 1) }
  ' "${librarian_yaml}"; then
    return 0
  fi

  local tmp
  tmp="$(mktemp "${librarian_yaml}.XXXXXX")"
  if ! awk \
    -v service_proto_path="${service_proto_path}" \
    -v product_path="${product_path}" \
    -v copyright_year="${initial_copyright_year}" '
    function emit_service() {
      print "        - service_proto_path: " service_proto_path
      print "          product_path: " product_path
      print "          copyright_year: \"" copyright_year "\""
      print "          retryable_status_codes:"
      print "            - kUnavailable"
      print "          generate_rest_transport: true"
      print "          generate_grpc_transport: false"
      print "          proto_file_source: discovery_document"
    }
    function flush_pending(    idx) {
      for (idx = 1; idx <= pending_count; idx++) {
        print pending[idx]
      }
      pending_count = 0
    }
    function line_indent(line) {
      match(line, /^ */)
      return RLENGTH
    }
    function is_blank_or_comment(line,    indent, ch) {
      indent = line_indent(line)
      ch = substr(line, indent + 1, 1)
      return (ch == "" || ch == "#")
    }
    {
      blank_or_comment = is_blank_or_comment($0)
      indent = line_indent($0)

      if (in_compute && in_services && !inserted) {
        if (blank_or_comment) {
          pending[++pending_count] = $0
          next
        }
        if (indent <= 6) {
          emit_service()
          flush_pending()
          inserted = 1
          in_services = 0
          if (indent <= 4) {
            in_cpp = 0
          }
          if (indent <= 2) {
            in_compute = 0
          }
        } else {
          flush_pending()
        }
      } else if (in_compute && !inserted && !blank_or_comment) {
        if (indent <= 2) {
          in_compute = 0
          in_cpp = 0
        } else if (in_cpp && indent <= 4) {
          in_cpp = 0
        }
      }

      if (!inserted) {
        if (/^  - name: compute([[:space:]]+#.*|[[:space:]]*)?$/) {
          in_compute = 1
          in_cpp = 0
          in_services = 0
        } else if (in_compute && /^    cpp:([[:space:]]+#.*|[[:space:]]*)?$/) {
          in_cpp = 1
          in_services = 0
        } else if (in_compute && in_cpp && /^      services:([[:space:]]+#.*|[[:space:]]*)?$/) {
          in_services = 1
        }
      }

      print
    }
    END {
      if (in_compute && in_services && !inserted) {
        emit_service()
        flush_pending()
        inserted = 1
      }
      if (!inserted) {
        print "error: could not find libraries[name=compute].cpp.services in " FILENAME > "/dev/stderr"
        exit 1
      }
    }
  ' "${librarian_yaml}" >"${tmp}"; then
    rm -f "${tmp}"
    return 1
  fi
  chmod --reference="${librarian_yaml}" "${tmp}" 2>/dev/null || chmod 0644 "${tmp}"
  mv "${tmp}" "${librarian_yaml}"
}

function add_service_directory() {
  local compute_proto_path="${1#protos/google/cloud/compute/}"
  local service_dir="${compute_proto_path%/*.proto}/"
  echo "    \"${service_dir}\""
  sed -i -f - "${PROJECT_ROOT}/${COMPUTE_SERVICE_DIRS_CMAKE_RELATIVE_PATH}" <<EOT
  /^set(service_dirs$/ {
    n  # skip "cmake-format: sort" line
    a\    "${service_dir}"
  }
EOT
}

CREATE_BRANCH=true
while (($# > 0)); do
  case "$1" in
    --create-branch=true)
      CREATE_BRANCH=true
      shift
      ;;
    --create-branch=false | --no-create-branch)
      CREATE_BRANCH=false
      shift
      ;;
    *)
      cat 1>&2 <<EOM
Usage: $(basename "$0") [--create-branch=true|false]

  Updates the Compute Discovery Document and runs the generator on the updated
  JSON.

  --create-branch=true|false (default: true)
      Whether to create and check out a new git branch update_compute_discovery_circa_<REVISION>.
EOM
      exit 1
      ;;
  esac
done
readonly CREATE_BRANCH

readonly COMPUTE_DISCOVERY_DOCUMENT_URL="https://raw.githubusercontent.com/googleapis/discovery-artifact-manager/master/discoveries/compute.v1.json"
readonly COMPUTE_DISCOVERY_JSON_RELATIVE_PATH="generator/discovery/compute_public_google_rest_v1.json"
readonly LIBRARIAN_YAML_RELATIVE_PATH="librarian.yaml"
readonly COMPUTE_SERVICE_DIRS_CMAKE_RELATIVE_PATH="google/cloud/compute/service_dirs.cmake"
readonly COMPUTE_SERVICE_DIRS_BZL_RELATIVE_PATH="google/cloud/compute/service_dirs.bzl"

CURRENT_REVISION=$(sed -En 's/  \"revision\": \"([[:digit:]]+)\",/\1/p' "${PROJECT_ROOT}/${COMPUTE_DISCOVERY_JSON_RELATIVE_PATH}" 2>/dev/null || echo "")

io::log_h2 "Fetching discovery document from ${COMPUTE_DISCOVERY_DOCUMENT_URL}"
TEMP_JSON=$(mktemp)
if [[ ! -f "${TEMP_JSON}" ]]; then
  io::log_red "Failed to create temporary file."
  exit 1
fi
trap 'rm -f "${TEMP_JSON}"' EXIT

if ! curl -fsSL "${COMPUTE_DISCOVERY_DOCUMENT_URL}" >"${TEMP_JSON}"; then
  io::log_red "Failed to fetch discovery document from ${COMPUTE_DISCOVERY_DOCUMENT_URL}"
  exit 1
fi

# Ensure the discovery document ends with a trailing newline.
if [[ -s "${TEMP_JSON}" && -n "$(tail -c 1 "${TEMP_JSON}")" ]]; then
  echo >>"${TEMP_JSON}"
fi

REVISION=$(sed -En 's/  \"revision\": \"([[:digit:]]+)\",/\1/p' "${TEMP_JSON}")
if [[ -z "${REVISION}" ]]; then
  io::log_red "Could not parse revision from fetched discovery document."
  exit 1
fi
readonly REVISION

if [[ -n "${CURRENT_REVISION}" && "${REVISION}" == "${CURRENT_REVISION}" ]]; then
  io::log_green "Compute discovery document is already up to date (revision ${CURRENT_REVISION}). Nothing to do."
  exit 0
fi

io::log_h2 "Updating Discovery Document: ${CURRENT_REVISION:-none} -> ${REVISION}"
mv "${TEMP_JSON}" "${PROJECT_ROOT}/${COMPUTE_DISCOVERY_JSON_RELATIVE_PATH}"

if [[ "${CREATE_BRANCH}" == "true" ]]; then
  io::run git checkout -B update_compute_discovery_circa_"${REVISION}"
fi

io::log_h2 "Adding updated Discovery JSON ${COMPUTE_DISCOVERY_JSON_RELATIVE_PATH}"
git commit -m"chore(compute): update discovery doc circa ${REVISION}" \
  "${PROJECT_ROOT}/${COMPUTE_DISCOVERY_JSON_RELATIVE_PATH}"

io::log_h2 "Running generate-libraries with UPDATED_DISCOVERY_DOCUMENT=compute"
UPDATED_DISCOVERY_DOCUMENT=compute ci/cloudbuild/build.sh -t generate-libraries-pr

io::log_h2 "Updating compute internal protos"
git add -A "${PROJECT_ROOT}/protos/google/cloud/compute/v1/internal"

NEW_FILES=$(git ls-files --others --exclude-standard protos/)
proto_array=()
if [[ -n "${NEW_FILES}" ]]; then
  while IFS= read -r file; do
    if is_compute_service_proto "${file}"; then
      proto_array+=("${file}")
    fi
  done <<<"${NEW_FILES}"
fi

if ((${#proto_array[@]} > 0)); then
  git add "${proto_array[@]}"

  io::log_red "New resources defined in Discovery Document created new protos:"
  printf '%s\n' "${proto_array[@]}"
  io::log_red "Adding service definitions to ${LIBRARIAN_YAML_RELATIVE_PATH}."
  for i in "${proto_array[@]}"; do
    echo "${i}"
    add_service_to_librarian_yaml "${i}"
  done
fi

io::log_h2 "Running generate-libraries with updated ${LIBRARIAN_YAML_RELATIVE_PATH}"
ci/cloudbuild/build.sh -t generate-libraries-pr || true

if ((${#proto_array[@]} > 0)); then
  io::log_h2 "Adding new compute generated service code"
  git add google/cloud/compute

  io::log_yellow "Adding new directories to ${COMPUTE_SERVICE_DIRS_CMAKE_RELATIVE_PATH}"
  for i in "${proto_array[@]}"; do
    add_service_directory "${i}"
  done

  io::log_yellow "Adding new directories to ${COMPUTE_SERVICE_DIRS_BZL_RELATIVE_PATH}"
  (
    CMAKE_SCRIPT=$(mktemp)
    trap 'rm -f "${CMAKE_SCRIPT}"' EXIT
    cat <<EOF >"${CMAKE_SCRIPT}"
cmake_minimum_required(VERSION 3.16)
list(APPEND CMAKE_MODULE_PATH "${PROJECT_ROOT}/cmake")
include(CreateBazelConfig)
include("${PROJECT_ROOT}/${COMPUTE_SERVICE_DIRS_CMAKE_RELATIVE_PATH}")
list(SORT service_dirs)
list(SORT operation_service_dirs)
export_list_to_bazel("${PROJECT_ROOT}/${COMPUTE_SERVICE_DIRS_BZL_RELATIVE_PATH}" YEAR 2023 service_dirs operation_service_dirs)
EOF
    cmake -P "${CMAKE_SCRIPT}"
  )

  git commit -m"chore(compute): update ${LIBRARIAN_YAML_RELATIVE_PATH} and service_dirs files" \
    "${PROJECT_ROOT}/${LIBRARIAN_YAML_RELATIVE_PATH}" \
    "${PROJECT_ROOT}/${COMPUTE_SERVICE_DIRS_CMAKE_RELATIVE_PATH}" \
    "${PROJECT_ROOT}/${COMPUTE_SERVICE_DIRS_BZL_RELATIVE_PATH}"
fi

git add -A -- ':!.github'
if ! git diff --cached --quiet; then
  git commit -m"chore(compute): update generated code"
fi
