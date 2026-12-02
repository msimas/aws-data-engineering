#!/usr/bin/env bash
# Build the lakehouse jobs image and push it to ECR.
#
#   container/build.sh <ecr-repository-url> [tag]
#
#   repo: terraform output -raw ecr_repository_url
#   tag:  defaults to the git commit (12 chars), with -dirty appended for uncommitted changes.
#         Use the same value for Terraform's container_image_tag.
#
# PLATFORM (default linux/amd64) must match var.task_cpu_architecture (X86_64 / ARM64 = linux/arm64).
set -euo pipefail

repo="${1:?usage: $0 <ecr-repository-url> [tag]}"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [[ $# -ge 2 ]]; then
  tag="$2"
else
  tag="$(git -C "$here" rev-parse --short=12 HEAD)"
  if [[ -n "$(git -C "$here" status --porcelain -- .)" ]]; then
    tag="${tag}-dirty"
    echo "warning: uncommitted changes under container/, tagging ${tag}" >&2
  fi
fi

platform="${PLATFORM:-linux/amd64}"
registry="${repo%%/*}"                     # <acct>.dkr.ecr.<region>.amazonaws.com
region="$(cut -d. -f4 <<<"$registry")"

aws ecr get-login-password --region "$region" | docker login --username AWS --password-stdin "$registry"
docker build --platform "$platform" -t "${repo}:${tag}" "$here"
docker push "${repo}:${tag}"

echo "pushed ${repo}:${tag}"
