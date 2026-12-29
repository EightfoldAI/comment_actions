#!/bin/bash
# Varun Chopra <vchopra@eightfold.ai>
#
# This action runs every time a comment is added to a pull request.
# Accepts the following commands: shipit, needs_ci, needs_ci_dev, needs_sandbox, e2e_needs_sandbox

set -e

if [[ -z "$GITHUB_TOKEN" ]]; then
  echo "Set the GITHUB_TOKEN env variable."
  exit 1
fi

if [[ -z "$GITHUB_REPOSITORY" ]]; then
  echo "Set the GITHUB_REPOSITORY env variable."
  exit 1
fi

if [[ -z "$GITHUB_EVENT_PATH" ]]; then
  echo "Set the GITHUB_EVENT_PATH env variable."
  exit 1
fi

add_label(){
  curl -sSL \
    -H "${AUTH_HEADER}" \
    -H "${API_HEADER}" \
    -X POST \
    -H "Content-Type: application/json" \
    -d "{\"labels\":[\"${1}\"]}" \
    "${URI}/repos/${GITHUB_REPOSITORY}/issues/${number}/labels"
}

remove_label(){
  curl -sSL \
    -H "${AUTH_HEADER}" \
    -H "${API_HEADER}" \
    -X DELETE \
    "${URI}/repos/${GITHUB_REPOSITORY}/issues/${number}/labels/${1}"
}
IFS=$'\n'

URI="https://api.github.com"
API_HEADER="Accept: application/vnd.github.v3+json"
AUTH_HEADER="Authorization: token ${GITHUB_TOKEN}"

# --- CI k8s --------------------------------------------------------------------------
# When the repository variable CI_K8S_TRIGGER (passed in by the calling workflow) is
# "true", every needs_ci / needs_ci:lite this action adds also starts the matching CI k8s
# workflow. A label added with GITHUB_TOKEN starts no workflow, so it is started with
# workflow_dispatch, which GITHUB_TOKEN may trigger (needs `actions: write`). Never fails
# the action.
ci_k8s_request() {  # ci_k8s_request <workflow file> [ef_region]: start a CI k8s run of this PR
  [[ "${CI_K8S_TRIGGER:-false}" == "true" ]] || return 0
  local ref inputs
  ref=$(jq -r '.repository.default_branch // "master"' "$GITHUB_EVENT_PATH")
  # ef_region: dev-us runs in the dev region (the workflow's dev job); none: us-west-2.
  inputs="\"pr\":\"${number}\"${2:+,\"ef_region\":\"$2\"}"
  curl -sSL -o /dev/null -w "dispatch $1 ${2:-us-west-2}: HTTP %{http_code}\n" \
    -H "${AUTH_HEADER}" -H "${API_HEADER}" -X POST -H "Content-Type: application/json" \
    -d "{\"ref\":\"${ref}\",\"inputs\":{${inputs}}}" \
    "${URI}/repos/${GITHUB_REPOSITORY}/actions/workflows/${1}/dispatches" || true
}

# Every needs_ci / needs_ci:lite this action adds asks for the dev region's run too
# (ENG-232724): its own label, its own dispatch, and its own run that removes the label.
mirror_to_dev() {  # mirror_to_dev <full|lite>: ask for this PR's dev-us run of that mode
  local dev_label workflow existing
  if [[ "$1" == "lite" ]]; then
    dev_label="needs_ci_dev:lite"
    workflow="ci_k8s_lite.yml"
  else
    dev_label="needs_ci_dev"
    workflow="ci_k8s_full.yml"
  fi
  for existing in $labels; do
    if [[ "$existing" == "$dev_label" ]]; then
      echo "$dev_label is already present"
      return 0
    fi
  done
  add_label "$dev_label"
  ci_k8s_request "$workflow" dev-us
}

# Likewise for the sandbox labels: when SANDBOX_K8S_TRIGGER is "true", adding or removing
# one here also starts or stops the CI k8s sandbox (sandbox.yml). A needs_sandbox on a PR
# that already has that region's label asks for a start too (see the needs_sandbox branch).
# Never fails the action.
#
# A regional label (`sandbox :australia:` from needs_sandbox:ap) starts in its region, the
# needs_sandbox suffix (eu, ca, gov, uae, wu, ap, and dev: the dev region, dev-us). Which
# regions have a CI k8s sandbox is sandbox.yml's own list (its region input's options): it
# rejects any other (HTTP 422), which leaves the fleet's sandbox alone. stop_sandbox stops in
# every region at once (`all`).
sandbox_k8s_request() {  # sandbox_k8s_request <start|stop> [region] [default_region]: start or stop this PR's CI k8s sandbox
  [[ "${SANDBOX_K8S_TRIGGER:-false}" == "true" ]] || return 0
  local region="${2:-}" default_region="${3:-}" inputs ref
  inputs="\"pr\":\"${number}\",\"action\":\"${1}\""
  [[ -z "$region" ]] || inputs="${inputs},\"region\":\"${region}\""
  [[ -z "$default_region" ]] || inputs="${inputs},\"default_region\":\"${default_region}\""
  ref=$(jq -r '.repository.default_branch // "master"' "$GITHUB_EVENT_PATH")
  curl -sSL -o /dev/null -w "dispatch sandbox.yml $1 ${region:-us}: HTTP %{http_code}\n" \
    -H "${AUTH_HEADER}" -H "${API_HEADER}" -X POST -H "Content-Type: application/json" \
    -d "{\"ref\":\"${ref}\",\"inputs\":{${inputs}}}" \
    "${URI}/repos/${GITHUB_REPOSITORY}/actions/workflows/sandbox.yml/dispatches" || true
}

# Likewise for shipit: when SHIPIT_K8S_TRIGGER is "true", every shipit / sudo shipit comment
# also starts shipit.yml, even when the PR already has `shipit` (commenting again is how an
# author asks for a fresh merge check, e.g. after resolving a review thread). Never fails the
# action.
shipit_k8s_request() {  # shipit_k8s_request <comment|sudo>: start a CI k8s shipit check of this PR
  [[ "${SHIPIT_K8S_TRIGGER:-false}" == "true" ]] || return 0
  local ref
  ref=$(jq -r '.repository.default_branch // "master"' "$GITHUB_EVENT_PATH")
  curl -sSL -o /dev/null -w "dispatch shipit.yml $1: HTTP %{http_code}\n" \
    -H "${AUTH_HEADER}" -H "${API_HEADER}" -X POST -H "Content-Type: application/json" \
    -d "{\"ref\":\"${ref}\",\"inputs\":{\"pr\":\"${number}\",\"trigger\":\"${1}\"}}" \
    "${URI}/repos/${GITHUB_REPOSITORY}/actions/workflows/shipit.yml/dispatches" || true
}
# --------------------------------------------------------------------------------------

# action
action=$(jq --raw-output .action "$GITHUB_EVENT_PATH")
comment_body=$(jq --raw-output .comment.body "$GITHUB_EVENT_PATH")
# The command is the first non-blank line, without carriage returns or leading/trailing spaces.
# Anything after it (a signature or footer an integration appends, a note to reviewers) is ignored.
comment_body=$(printf '%s\n' "$comment_body" | tr -d '\r' | grep -v '^[[:space:]]*$' | head -n 1 \
  | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
number=$(jq --raw-output .issue.number "$GITHUB_EVENT_PATH")
labels=$(jq --raw-output .issue.labels[].name "$GITHUB_EVENT_PATH")

echo $action
echo $comment_body
echo $number
echo $labels

already_needs_ci=false
already_shipit=false
already_verified=false
already_verified_alt=false
already_needs_ci_lite=false
already_needs_ci_alt=false
already_needs_ci_alt_lite=false
alt_python_version=":3.13"
curr_python_version=":3.13"

if [[ "$action" != "created" ]]; then
  echo This action should only be called when a comment is created on a pull request
  exit 0
fi

# TODO: Uncomment CI alt to make it blocking
if [[ $comment_body == "shipit" || $comment_body == ":shipit:" || $comment_body == ":shipit: " || $comment_body == "sudo shipit"* || $comment_body == "sudo :shipit:"* ]]; then
  for label in $labels; do
    case $label in
      ci_verified)
        already_verified=true
        ;;
      ci_verified${alt_python_version})
        already_verified_alt=true
        ;;
      shipit)
        already_shipit=true
        ;;
      needs_ci)
        already_needs_ci=true
        ;;
      needs_ci${alt_python_version})
        already_needs_ci_alt=true
        ;;
      *)
        echo "Unknown label $label"
        ;;
    esac
  done
  if [[ "$already_verified" == false && "$already_needs_ci" == false ]]; then
    add_label "needs_ci"
    ci_k8s_request "ci_k8s_full.yml"
    mirror_to_dev full
  fi
  if [[ "$already_verified_alt" == false && "$already_needs_ci_alt" == false ]]; then
    if [[ "$curr_python_version" != "$alt_python_version" ]]; then
      add_label "needs_ci${alt_python_version}"
    fi
  fi
  if [[ "$already_shipit" == false ]]; then
    add_label "shipit"
  fi
  if [[ $comment_body == "sudo"* ]]; then
    shipit_k8s_request sudo
  else
    shipit_k8s_request comment
  fi
  exit 0
fi

if [[ $comment_body == "needs_ci" ]]; then
  for label in $labels; do
    case $label in
      ci_verified)
        remove_label "$label"
        ;;
      needs_ci)
        already_needs_ci=true
        ;;
      "needs_ci${alt_python_version}")
        already_needs_ci_alt=true
        ;;
      *)
        echo "Unknown label $label"
        ;;
    esac
  done
  if [[ "$already_needs_ci" == false ]]; then
    add_label "needs_ci"
    ci_k8s_request "ci_k8s_full.yml"
    mirror_to_dev full
  fi
  if [[ "$already_needs_ci_alt" == false ]]; then
    if [[ "$curr_python_version" != "$alt_python_version" ]]; then
      add_label "needs_ci${alt_python_version}"
    fi
  fi
fi

if [[ $comment_body == "needs_ci:lite" ]]; then
  for label in $labels; do
    case $label in
      ci_verified:lite)
        remove_label "$label"
        ;;
      needs_ci:lite)
        already_needs_ci_lite=true
        ;;
      *)
        echo "Unknown label $label"
        ;;
    esac
  done
  if [[ "$already_needs_ci_lite" == false ]]; then
    add_label "needs_ci:lite"
    ci_k8s_request "ci_k8s_lite.yml"
    mirror_to_dev lite
  fi
fi

# Asking for the dev region's run on its own: no fleet side and no ci_verified to reset.
if [[ $comment_body == "needs_ci_dev" ]]; then
  mirror_to_dev full
fi

if [[ $comment_body == "needs_ci_dev:lite" ]]; then
  mirror_to_dev lite
fi

if [[ $comment_body == "needs_ci${alt_python_version}" ]]; then
  for label in $labels; do
    case $label in
      "ci_verified${alt_python_version}")
        remove_label "$label"
        ;;
      "needs_ci${alt_python_version}")
        already_needs_ci_alt=true
        ;;
      *)
        echo "Unknown label $label"
        ;;
    esac
  done
  if [[ "$already_needs_ci_alt" == false ]]; then
    if [[ "$curr_python_version" != "$alt_python_version" ]]; then
      add_label "needs_ci${alt_python_version}"
    fi
  fi
fi

if [[ $comment_body == "needs_ci${alt_python_version}:lite" ]]; then
  for label in $labels; do
    case $label in
      ci_verified${alt_python_version}:lite)
        remove_label "$label"
        ;;
      needs_ci${alt_python_version}:lite)
        already_needs_ci_alt_lite=true
        ;;
      *)
        echo "Unknown label $label"
        ;;
    esac
  done
  if [[ "$already_needs_ci_alt_lite" == false ]]; then
    if [[ "$curr_python_version" != "$alt_python_version" ]]; then
      add_label "needs_ci${alt_python_version}:lite"
    fi
  fi
fi

# Add sandbox label for needs_sandbox and e2e_needs_sandbox (e2e_ prefix enables local processor)
already_needs_sandbox=false
sandbox_default_region=
already_needs_alternate_version_sandbox=false
alternate_python_version="3.13"
current_python_version="3.13"

if [[ $comment_body =~ ^(e2e_)?needs_sandbox(:${alternate_python_version})(:(eu|gov|ca|uae|wu|ap))?(:(dev|([0-9]+)(\.([0-9]+)?)?))?(:(([a-zA-Z0-9,]+)))?([ \t]*)?$ ]]; then
  for label in $labels; do
    case $label in
      sandbox:${alternate_python_version})
        already_needs_sandbox=true
        ;;
      "sandbox:${alternate_python_version} :united_arab_emirates:")
	already_needs_sandbox=true
	;;
      "sandbox:${alternate_python_version} :eu:")
        already_needs_sandbox=true
        ;;
      "sandbox:${alternate_python_version} :maple_leaf:")
        already_needs_sandbox=true
        ;;
      "sandbox:${alternate_python_version} :classical_building:")
        already_needs_sandbox=true
        ;;
      "sandbox:${alternate_python_version} :us:")
        already_needs_sandbox=true
        ;;
      "sandbox:${alternate_python_version} :australia:")
        already_needs_sandbox=true
        ;;
      *)
        echo "Unknown label $label"
        ;;
    esac
  done
  if [[ "$already_needs_sandbox" == false && "$current_python_version" != "$alternate_python_version" ]]; then
    if [[ $comment_body =~ (e2e_)?needs_sandbox:${alternate_python_version}:eu ]]; then
      add_label "sandbox:${alternate_python_version} :eu:"
    elif [[ $comment_body =~ (e2e_)?needs_sandbox:${alternate_python_version}:ca ]]; then
      add_label "sandbox:${alternate_python_version} :maple_leaf:"
    elif [[ $comment_body =~ (e2e_)?needs_sandbox:${alternate_python_version}:gov ]]; then
      add_label "sandbox:${alternate_python_version} :classical_building:"
    elif [[ $comment_body =~ (e2e_)?needs_sandbox:${alternate_python_version}:uae ]]; then
      add_label "sandbox:${alternate_python_version} :united_arab_emirates:"
    elif [[ $comment_body =~ (e2e_)?needs_sandbox:${alternate_python_version}:wu ]]; then
      add_label "sandbox:${alternate_python_version} :us:"
    elif [[ $comment_body =~ (e2e_)?needs_sandbox:${alternate_python_version}:ap ]]; then
      add_label "sandbox:${alternate_python_version} :australia:"
    else
      add_label "sandbox:${alternate_python_version}"
    fi
  fi

elif [[ $comment_body =~ ^(sudo[[:space:]]+)?(e2e_)?needs_sandbox(:(eu|gov|ca|uae|wu|ap|dev))?(:(([0-9]+)(\.([0-9]+)?)?))?(:(([a-zA-Z0-9,]+)))?([ \t]*)?$ ]]; then
  for label in $labels; do
    case $label in
      sandbox)
        already_needs_sandbox=true
        ;;
      "sandbox :united_arab_emirates:")
	already_needs_sandbox=true
	;;
      "sandbox :eu:")
        already_needs_sandbox=true
        ;;
      "sandbox :maple_leaf:")
        already_needs_sandbox=true
        ;;
      "sandbox :classical_building:")
        already_needs_sandbox=true
        ;;
      "sandbox :us:")
        already_needs_sandbox=true
        ;;
      "sandbox :australia:")
        already_needs_sandbox=true
        ;;
      "sandbox :test_tube:")
        already_needs_sandbox=true
        ;;
      *)
        echo "Unknown label $label"
        ;;
    esac
  done
  # The label and the region this comment asks for.
  # `sudo` says the request is for a prod region, as it does for a force merge; which prod
  # region is still the suffix, so it is read with the prefix taken off. us-west-2 has no
  # suffix, so a sudo comment without one is for us-west-2.
  sandbox_default_region="${SANDBOX_DEFAULT_REGION:-prod}"
  asked_for="$comment_body"
  if [[ $comment_body =~ ^sudo[[:space:]]+(.*)$ ]]; then asked_for="${BASH_REMATCH[1]}"; fi
  if [[ $asked_for =~ (e2e_)?needs_sandbox:eu ]]; then
    wanted_label="sandbox :eu:"; region=eu
  elif [[ $asked_for =~ (e2e_)?needs_sandbox:ca ]]; then
    wanted_label="sandbox :maple_leaf:"; region=ca
  elif [[ $asked_for =~ (e2e_)?needs_sandbox:gov ]]; then
    wanted_label="sandbox :classical_building:"; region=gov
  elif [[ $asked_for =~ (e2e_)?needs_sandbox:uae ]]; then
    wanted_label="sandbox :united_arab_emirates:"; region=uae
  elif [[ $asked_for =~ (e2e_)?needs_sandbox:wu ]]; then
    wanted_label="sandbox :us:"; region=wu
  elif [[ $asked_for =~ (e2e_)?needs_sandbox:ap ]]; then
    wanted_label="sandbox :australia:"; region=ap
  elif [[ $asked_for =~ (e2e_)?needs_sandbox:dev ]]; then
    # The dev region (dev-us): CI k8s only (no fleet host polls this label).
    wanted_label="sandbox :test_tube:"; region=dev
  elif [[ $asked_for != "$comment_body" || $sandbox_default_region != dev ]]; then
    wanted_label="sandbox"; region=us
  else
    wanted_label="sandbox :test_tube:"; region=dev
  fi
  if [[ "$already_needs_sandbox" == false ]]; then
    add_label "$wanted_label"
    sandbox_k8s_request start "$region" "$sandbox_default_region"
  elif [[ $'\n'"$labels"$'\n' == *$'\n'"$wanted_label"$'\n'* ]]; then
    # The PR already has this region's label: the label is left as it is (the fleet sees
    # nothing new), but the CI k8s sandbox is asked to start too, and it decides from what
    # is actually running (vscode's launch_sandbox): a sandbox still running is left as it
    # is, and the developer is told so (stop_sandbox first for a new one); a label left on
    # with nothing behind it (a start that failed before its pod reported, a pod killed
    # outright) gets a new sandbox instead of blocking every request. Another region's
    # label still blocks a new one, as before.
    sandbox_k8s_request start "$region" "$sandbox_default_region"
  fi
fi

if [[ $comment_body == "stop_sandbox" ]]; then
  for label in $labels; do
    case $label in
      sandbox)
        remove_label "sandbox"
        ;;
      "sandbox :eu:")
        remove_label "sandbox%20:eu:"
        ;;
      "sandbox :maple_leaf:")
        remove_label "sandbox%20:maple_leaf:"
        ;;
      "sandbox :classical_building:")
        remove_label "sandbox%20:classical_building:"
        ;;
      "sandbox :united_arab_emirates:")
        remove_label "sandbox%20:united_arab_emirates:"
        ;;
      "sandbox :us:")
        remove_label "sandbox%20:us:"
        ;;
      "sandbox :australia:")
        remove_label "sandbox%20:australia:"
        ;;
      "sandbox :test_tube:")
        remove_label "sandbox%20:test_tube:"
        ;;
      sandbox:${alternate_python_version})
        remove_label "sandbox:${alternate_python_version}"
        ;;
      "sandbox:${alternate_python_version} :eu:")
        remove_label "sandbox:${alternate_python_version}%20:eu:"
        ;;
      "sandbox:${alternate_python_version} :maple_leaf:")
        remove_label "sandbox:${alternate_python_version}%20:maple_leaf:"
        ;;
      "sandbox:${alternate_python_version} :classical_building:")
        remove_label "sandbox:${alternate_python_version}%20:classical_building:"
        ;;
      "sandbox:${alternate_python_version} :united_arab_emirates:")
	      remove_label "sandbox:${alternate_python_version}%20:united_arab_emirates:"
	      ;;
      "sandbox:${alternate_python_version} :us:")
	      remove_label "sandbox:${alternate_python_version}%20:us:"
	      ;;
      "sandbox:${alternate_python_version} :australia:")
	      remove_label "sandbox:${alternate_python_version}%20:australia:"
	      ;;
      *)
        echo "Unknown label $label"
        ;;
    esac
  done
  # The CI k8s sandbox is stopped in every region (sandbox.yml's region `all`), whatever labels
  # were found above: a sandbox can be running with its label gone (removed by hand after its
  # start was asked for), and those labels are the PR's when this run was created, not when the
  # comment was posted. A region with nothing running is left as it is.
  sandbox_k8s_request stop all
fi
