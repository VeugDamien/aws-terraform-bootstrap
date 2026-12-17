#!/usr/bin/env bash
# Deploys the bootstrap stacks. Run by an administrator with AWS credentials
# (AWS_PROFILE), never by the pipeline: the pipeline must not be able to change
# its own permissions.
#
#   bash bootstrap/deploy.sh [--dry-run] [--yes] <target>...
#
# Targets, in the order used by "all":
#   plan-policy  plan-policy.yaml  IAM Access Analyzer permissions of the Plan role
#   bootstrap    bootstrap.yaml    state bucket, OIDC provider, Plan and Apply roles
#   all          the two targets above, in this order
#
# --dry-run  create the change set and show it, without executing it
# --yes      do not ask for confirmation
#
# Values, given as environment variables:
#   PROJECT, ENVIRONMENT     as in the bootstrap stack                 (required)
#   AWS_REGION               region of the stacks                      (required)
#   GITHUB_ORGANIZATION, GITHUB_REPOSITORY                             (required for bootstrap)
#   GITHUB_OWNER_ID, GITHUB_REPOSITORY_ID   immutable OIDC subjects    (optional)
#   OIDC_PROVIDER_ARN        reuse an existing GitHub OIDC provider    (optional)
#   APPLY_POLICY_ARNS        comma separated managed policy ARNs of the Apply role (optional)
#   RESOURCE_PREFIX          prefix of the plan-policy stack and policy (default: PROJECT-ENVIRONMENT)
#   BOOTSTRAP_STACK          name of the bootstrap stack               (default: PROJECT-ENVIRONMENT-terraform-bootstrap)
#   TAGS                     stack tags, space separated Key=Value     (optional)
#
# Example:
#   PROJECT=my-app ENVIRONMENT=dev AWS_REGION=eu-west-1 \
#   GITHUB_ORGANIZATION=my-org GITHUB_REPOSITORY=my-repo \
#   TAGS="my-company:project=my-app my-company:env=dev" \
#   bash bootstrap/deploy.sh --dry-run all
set -euo pipefail

script="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
cd "$(dirname "${script}")"

usage() {
  sed -n '2,32p' "${script}" | sed 's/^# \{0,1\}//'
  exit "${1:-1}"
}

dry_run=false
assume_yes=false
targets=()
for arg in "$@"; do
  case "${arg}" in
    --dry-run) dry_run=true ;;
    --yes) assume_yes=true ;;
    -h | --help) usage 0 ;;
    plan-policy | bootstrap) targets+=("${arg}") ;;
    all) targets+=(plan-policy bootstrap) ;;
    *) echo "Unknown argument: ${arg}" >&2; usage 1 >&2 ;;
  esac
done
if [ "${#targets[@]}" -eq 0 ]; then
  echo "No target given." >&2
  usage 1 >&2
fi

: "${PROJECT:?PROJECT is required}"
: "${ENVIRONMENT:?ENVIRONMENT is required}"
: "${AWS_REGION:?AWS_REGION is required}"
RESOURCE_PREFIX="${RESOURCE_PREFIX:-${PROJECT}-${ENVIRONMENT}}"
BOOTSTRAP_STACK="${BOOTSTRAP_STACK:-${PROJECT}-${ENVIRONMENT}-terraform-bootstrap}"
PLAN_STACK="${RESOURCE_PREFIX}-plan-policy"

tags=()
if [ -n "${TAGS:-}" ]; then
  read -r -a tags <<< "${TAGS}"
fi
tag_args=()
if [ "${#tags[@]}" -gt 0 ]; then
  tag_args=(--tags "${tags[@]}")
fi

deploy_args=(--region "${AWS_REGION}" --capabilities CAPABILITY_NAMED_IAM --no-fail-on-empty-changeset)
if [ "${dry_run}" = true ]; then
  deploy_args+=(--no-execute-changeset)
fi

identity="$(aws sts get-caller-identity --region "${AWS_REGION}" --query Arn --output text)"
echo "Identity : ${identity}"
echo "Region   : ${AWS_REGION}"
echo "Targets  : ${targets[*]}$([ "${dry_run}" = true ] && echo ' (dry run)')"
if [ "${assume_yes}" != true ] && [ "${dry_run}" != true ]; then
  read -r -p "Continue? [y/N] " answer
  [ "${answer}" = "y" ] || { echo "Cancelled."; exit 1; }
fi

# Prints the output $2 of the stack $1, or stops if it does not exist.
stack_output() {
  local value
  value="$(aws cloudformation describe-stacks --region "${AWS_REGION}" --stack-name "$1" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text)"
  if [ -z "${value}" ] || [ "${value}" = "None" ]; then
    echo "Stack $1 has no $2 output: deploy it first." >&2
    exit 1
  fi
  echo "${value}"
}

deploy_plan_policy() {
  echo "==> ${PLAN_STACK} (plan-policy.yaml)"
  aws cloudformation deploy "${deploy_args[@]}" \
    --stack-name "${PLAN_STACK}" --template-file plan-policy.yaml \
    --parameter-overrides "ResourcePrefix=${RESOURCE_PREFIX}" \
    "${tag_args[@]}"
}

deploy_bootstrap() {
  : "${GITHUB_ORGANIZATION:?GITHUB_ORGANIZATION is required for bootstrap}"
  : "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required for bootstrap}"
  # Parameters left out keep their current value on an existing stack.
  local params=(
    "Project=${PROJECT}" "Environment=${ENVIRONMENT}"
    "GitHubOrganization=${GITHUB_ORGANIZATION}" "GitHubRepository=${GITHUB_REPOSITORY}"
  )
  if [ -n "${GITHUB_OWNER_ID:-}" ]; then
    params+=("GitHubOwnerId=${GITHUB_OWNER_ID}" "GitHubRepositoryId=${GITHUB_REPOSITORY_ID:?GITHUB_REPOSITORY_ID is required with GITHUB_OWNER_ID}")
  fi
  if [ -n "${OIDC_PROVIDER_ARN:-}" ]; then
    params+=("CreateOidcProvider=false" "ExistingOidcProviderArn=${OIDC_PROVIDER_ARN}")
  fi
  if [ -n "${APPLY_POLICY_ARNS:-}" ]; then
    params+=("ApplyPolicyArns=${APPLY_POLICY_ARNS}")
  fi
  # The Plan policy comes from its stack, when it is deployed.
  if aws cloudformation describe-stacks --region "${AWS_REGION}" --stack-name "${PLAN_STACK}" >/dev/null 2>&1; then
    params+=("PlanPolicyArns=$(stack_output "${PLAN_STACK}" PlanPolicyArn)")
  fi
  echo "==> ${BOOTSTRAP_STACK} (bootstrap.yaml)"
  aws cloudformation deploy "${deploy_args[@]}" \
    --stack-name "${BOOTSTRAP_STACK}" --template-file bootstrap.yaml \
    --parameter-overrides "${params[@]}" \
    "${tag_args[@]}"
}

for target in "${targets[@]}"; do
  case "${target}" in
    plan-policy) deploy_plan_policy ;;
    bootstrap) deploy_bootstrap ;;
  esac
done
echo "Done."
