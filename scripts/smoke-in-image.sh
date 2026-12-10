#!/usr/bin/env bash
# Runs INSIDE the image (fed on stdin by smoke-image.sh). For every tool in
# `mise ls --current`, run its mapped check and assert the pinned version.
#   "cmd ..."   run it; rc must be 0 and the output must contain the version as a
#               whole token: 1.37.3 matches neither 1.37.30, 11.37.3 nor 1.37.3.1
#   "path:BIN"  for tools with no version flag (go: installs): `mise which BIN`
#               must resolve under that tool's pinned install dir and be executable
# A tool pinned at SEVERAL versions (an array in .mise.toml, e.g. dotnet) is
# checked once per version, and must also have a DEFAULT entry: that command's
# output must be exactly the highest pinned version (the one a bare invocation
# uses). Its listed versions must also EQUAL the manifests' list exactly
# (EXPECT_MULTI from smoke-image.sh), so a stale image still carrying a dropped
# version, or missing one, fails even though the tool count still clears MIN_TOOLS.
set -uo pipefail
: "${MIN_TOOLS:?MIN_TOOLS must be set}"
declare -A CMD=(
  [aqua:sharkdp/vivid]="vivid --version"
  [conftest]="conftest --version"
  [flux2]="flux --version"
  [github:openshift/source-to-image]="s2i version"
  [helm]="helm version --short"
  [hugo]="hugo version"
  [k9s]="k9s version --short"
  [kind]="kind version"
  [kubectl]="kubectl version --client"
  [kubectx]="kubectx --version"
  [kubens]="kubens --version"
  [kustomize]="kustomize version"
  [opa]="opa version"
  [pack]="pack --version"
  [skaffold]="skaffold version"
  [yq]="yq --version"
  [ytt]="ytt version"
  [java]="java -version"
  [maven]="mvn -v"
  [gradle]="gradle -v"
  [go]="go version"
  [kubebuilder]="kubebuilder version"
  [aqua:goreleaser/goreleaser]="goreleaser --version"
  [go:github.com/go-delve/delve/cmd/dlv]="path:dlv"
  [go:github.com/mgechev/revive]="path:revive"
  [go:github.com/swaggo/swag/cmd/swag]="path:swag"
  [go:github.com/pressly/goose/v3/cmd/goose]="path:goose"
  [go:github.com/jfeliu007/goplantuml/cmd/goplantuml]="path:goplantuml"
  [go:golang.org/x/tools/cmd/goimports]="path:goimports"
  [dotnet]="dotnet --list-sdks"
)
declare -A DEFAULT=(
  [dotnet]="dotnet --version"
)
bad=0; n=0
declare -A NVER=() TOP=() VERS=()
while IFS=$'\x1f' read -r tool ver; do
  n=$((n+1))
  VERS[$tool]="${VERS[$tool]:-} $ver"
  NVER[$tool]=$(( ${NVER[$tool]:-0} + 1 ))
  TOP[$tool]="$(printf '%s\n%s\n' "${TOP[$tool]:-}" "$ver" | sed '/^$/d' | sort -V | tail -n 1)"
  c="${CMD[$tool]:-}"
  want="${ver%%+*}"; want="${want#temurin-}"
  # An empty version (as listed, or after stripping +build / temurin-) would make the
  # whole-token regex below match ANY output.
  if [ -z "$want" ]; then
    echo "FAIL $tool: empty version from mise ls ('$ver')"; bad=$((bad+1)); continue
  fi
  if [ -z "$c" ]; then
    echo "FAIL $tool: no smoke check mapped (add it to scripts/smoke-in-image.sh)"; bad=$((bad+1)); continue
  fi
  if [ "${c#path:}" != "$c" ]; then
    p="$(mise which "${c#path:}" 2>&1)"; rc=$?
    if [ $rc -ne 0 ] || [ ! -x "$p" ]; then echo "FAIL $tool: ${p:0:200}"; bad=$((bad+1))
    elif [ "${p#*/"$ver"/}" = "$p" ]; then echo "FAIL $tool: want /$ver/ in $p"; bad=$((bad+1))
    else echo "ok   $tool $ver ($p)"; fi
    continue
  fi
  out="$(timeout 60 bash -c "$c" </dev/null 2>&1)"; rc=$?
  esc="$(printf '%s' "$want" | sed 's/[][\.*^$+?(){}|/]/\\&/g')"
  # A sentence-final "1.37.3." still matches (\.?$); "1.37.3.1" does not.
  re="(^|[^0-9.])v?${esc}([^0-9.]|\.[^0-9]|\.?$)"
  if [ $rc -ne 0 ]; then echo "FAIL $tool rc=$rc: ${out:0:200}"; bad=$((bad+1))
  elif ! grep -qE -- "$re" <<< "$out"; then echo "FAIL $tool: want $want in: ${out:0:200}"; bad=$((bad+1))
  else echo "ok   $tool $want"; fi
done < <(mise ls --current --json | jq -r 'to_entries[] | .key as $k | .value[] | $k + "\u001f" + .version')
# Multi-version tools: the bare command must run the highest pinned version.
for tool in "${!NVER[@]}"; do
  [ "${NVER[$tool]}" -gt 1 ] || continue
  d="${DEFAULT[$tool]:-}"
  if [ -z "$d" ]; then
    echo "FAIL $tool: ${NVER[$tool]} versions but no DEFAULT check mapped (add it to scripts/smoke-in-image.sh)"; bad=$((bad+1)); continue
  fi
  out="$(timeout 60 bash -c "$d" </dev/null 2>&1)"; rc=$?
  if [ $rc -ne 0 ]; then echo "FAIL $tool default rc=$rc: ${out:0:200}"; bad=$((bad+1))
  elif [ "$out" != "${TOP[$tool]}" ]; then echo "FAIL $tool default: want ${TOP[$tool]}, got: ${out:0:200}"; bad=$((bad+1))
  else echo "ok   $tool default ${TOP[$tool]} (of ${NVER[$tool]})"; fi
done
# EXPECT_MULTI: "tool=v1 v2;tool2=..." — every list-pinned tool, from the manifests.
IFS=';' read -r -a expect_multi <<< "${EXPECT_MULTI:-}"
for e in "${expect_multi[@]}"; do
  [ -n "$e" ] || continue
  tool="${e%%=*}"
  want_set="$(tr ' ' '\n' <<< "${e#*=}" | sed '/^$/d' | sort -V | paste -sd' ')"
  have_set="$(tr ' ' '\n' <<< "${VERS[$tool]:-}" | sed '/^$/d' | sort -V | paste -sd' ')"
  if [ "$want_set" != "$have_set" ]; then
    echo "FAIL $tool versions: image has [${have_set}], manifests pin [${want_set}]"; bad=$((bad+1))
  else echo "ok   $tool versions = manifests [${want_set}]"; fi
done
echo "checked=$n bad=$bad min=$MIN_TOOLS"
if [ "$n" -ge "$MIN_TOOLS" ] && [ "$bad" -eq 0 ]; then echo "SMOKE-PASS"; else echo "SMOKE-FAIL"; exit 1; fi
