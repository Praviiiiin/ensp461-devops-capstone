#!/usr/bin/env bash
# Local equivalent of .github/workflows/ci-cd.yml. Runs the same gates in the same order
# and stops at the first failing gate, so a failing gate blocks the release.
# Usage: scripts/pipeline.sh            # all gates, no deploy
#        DEPLOY=1 scripts/pipeline.sh   # gates, then blue-green deploy of the built image
set -euo pipefail
cd "$(dirname "$0")/.."

SHA="$(git rev-parse --short HEAD)"
VERSION="${VERSION:-$SHA}"
IMAGE="shortlink:${VERSION}"
PY="uv run --no-project --quiet --with-requirements $PWD/app/requirements.txt --with-requirements $PWD/app/requirements-dev.txt"
TRIVY="docker run --rm -v /var/run/docker.sock:/var/run/docker.sock -v pv-trivy-cache:/root/.cache -v $PWD:/src -w /src aquasec/trivy:0.76.2"
PG=pv-ci-postgres
SUMMARY=()

stage() {
  local name="$1"; shift
  local t0=$SECONDS
  echo "::group:: stage ${name}"
  if "$@"; then
    SUMMARY+=("PASS  ${name} ($((SECONDS - t0))s)")
    echo "::endgroup:: ${name} passed"
  else
    SUMMARY+=("FAIL  ${name} ($((SECONDS - t0))s)")
    echo "::error:: stage ${name} failed - release blocked"
    printf '%s\n' "${SUMMARY[@]}"
    exit 1
  fi
}

lint()       { uvx ruff@0.17.6 check app && uvx ruff@0.17.6 format --check app; }
unit()       { (cd app && $PY pytest -q -m "not integration" --cov --cov-report=term --cov-fail-under=80); }
sast()       { uvx --from 'bandit[toml]==1.9.4' bandit -q -r app/shortlink --severity-level medium; }
deps() {
  # resolve the full transitive set first, then audit it without building a throwaway venv
  uv pip compile --quiet --no-header app/requirements.txt -o "$TMPDIR/pv-locked-requirements.txt" &&
    uvx pip-audit==2.10.1 --strict --disable-pip --no-deps -r "$TMPDIR/pv-locked-requirements.txt"
}
secrets()    { gitleaks git --no-banner --redact --exit-code 1 .; }
build()      { docker build -q --build-arg APP_VERSION="$VERSION" -t "$IMAGE" . && docker image ls "$IMAGE"; }
image_scan() { $TRIVY image --quiet --scanners vuln --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1 "$IMAGE"; }
iac_scan() {
  # Scan our Dockerfile, Terraform and manifests, plus the Helm charts rendered with OUR values
  # (scanning the vendored chart archives would only check upstream defaults).
  rm -rf .rendered && mkdir .rendered
  for c in prometheus:prometheus-30.0.1 grafana:grafana-10.5.15 loki:loki-7.7.0 fluent-bit:fluent-bit-0.58.3; do
    helm template "pv-${c%%:*}" "infra/charts/${c#*:}.tgz" -n pv-monitoring -f "monitoring/${c%%:*}-values.yaml" >".rendered/${c%%:*}.yaml" 2>/dev/null
  done
  $TRIVY config --quiet --ignorefile .trivyignore.yaml --severity HIGH,CRITICAL --exit-code 1 --skip-dirs app,evidence,report,infra/charts,infra/terraform/.terraform .
}

integration() {
  docker rm -f "$PG" >/dev/null 2>&1 || true
  local pw; pw="$(openssl rand -hex 16)"
  docker run -d --name "$PG" -e POSTGRES_PASSWORD="$pw" -e POSTGRES_DB=shortlink -p 127.0.0.1:55432:5432 postgres:17-alpine >/dev/null
  trap 'docker rm -f '"$PG"' >/dev/null 2>&1 || true' RETURN
  for _ in $(seq 1 30); do docker exec "$PG" pg_isready -q -U postgres -d shortlink && break; sleep 1; done
  sleep 2  # the image restarts postgres once after initdb
  (cd app && PGHOST=127.0.0.1 PGPORT=55432 PGUSER=postgres PGPASSWORD="$pw" PGDATABASE=shortlink \
    $PY pytest -q -m integration -p no:cacheprovider)
}

deploy() { uv run --no-project --quiet scripts/bluegreen.py --image "$IMAGE" --version "$VERSION"; }

echo "pipeline for commit ${SHA}, image ${IMAGE}"
stage lint lint
stage unit-tests unit
stage sast-bandit sast
stage dependency-cves deps
stage secret-scan secrets
stage build-image build
stage image-scan image_scan
stage iac-scan iac_scan
stage integration-tests integration
if [[ "${DEPLOY:-0}" == "1" ]]; then stage deploy-bluegreen deploy; fi
echo "---- summary ----"
printf '%s\n' "${SUMMARY[@]}"
