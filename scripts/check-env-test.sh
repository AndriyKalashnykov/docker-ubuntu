#!/usr/bin/env bash
# RED-proof for the Makefile's .env controls, run by `make lint` (no docker needed
# beyond what check-env checks). Each case writes one .env into a throwaway copy of
# the Makefile and asserts the exact outcome and its reason:
#   - a secret set in .env, in every make assignment form, makes make refuse to run;
#   - a secret named in .env.example is refused by check-env;
#   - a publish switch or registry selector in .env is refused by its guard;
#   - a harmless .env passes, and `make help` still lists target names (with .env
#     present, help used to print the file name instead).
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
cp "$here/Makefile" "$tmp/"
git -C "$tmp" init -q && git -C "$tmp" remote add origin https://github.com/example-owner/docker-ubuntu.git
fails=0 n=0

# case NAME WANT(pass|fail) REASON-REGEX TARGET  (.env content on stdin)
case_() {
    local name="$1" want="$2" reason="$3" target="$4" out rc got
    n=$((n + 1))
    rm -f "$tmp/.env" "$tmp/.env.example"
    cat > "$tmp/.env"
    out="$(env -u GITHUB_PAT -u ALLOW_LOCAL_PUSH -u ALLOW_GO_PUSH make -s -C "$tmp" "$target" 2>&1)"; rc=$?
    got=pass; [ "$rc" -eq 0 ] || got=fail
    if [ "$got" = "$want" ] && grep -E "$reason" <<< "$out" >/dev/null; then
        printf '  %-24s want=%s got=%s OK\n' "$name" "$want" "$got"
    else
        printf '  %-24s want=%s got=%s WRONG: %s\n' "$name" "$want" "$got" "$(head -2 <<< "$out" | tr '\n' ' ')"
        fails=$((fails + 1))
    fi
}

S='set in .env or a makefile'
case_ healthy           pass 'docker'                 check-env        <<< 'USER_UID=1000'
case_ help-with-env     pass 'check-env[^ ]* +[^ ]* - Check'     help             <<< 'USER_UID=1000'
case_ secret-plain      fail "GITHUB_PAT $S"          check-env        <<< 'GITHUB_PAT=x'
case_ secret-export     fail "GITHUB_PAT $S"          check-env        <<< 'export GITHUB_PAT=x'
case_ secret-override   fail "USER_PWD $S"            check-env        <<< 'override USER_PWD := x'
case_ secret-private    fail "ROOT_PWD $S"            check-env        <<< 'private ROOT_PWD = x'
case_ secret-define     fail "GPG_PASSPHRASE $S"      check-env        < <(printf 'define GPG_PASSPHRASE\nx\nendef\n')
case_ secret-eval       fail "GH_TOKEN $S"            check-env        <<< '$(eval GH_TOKEN=x)'
case_ secret-crlf       fail "GITHUB_TOKEN $S"        check-env        < <(printf 'GITHUB_TOKEN=x\r\n')
case_ secret-help-too   fail "GITHUB_PAT $S"          help             <<< 'GITHUB_PAT=x'
case_ allow-local-push  fail 'ALLOW_LOCAL_PUSH is set in .env' check-local-push <<< 'export ALLOW_LOCAL_PUSH=1'
case_ allow-go-push     fail 'ALLOW_GO_PUSH is set in .env'    check-go-push    <<< 'ALLOW_GO_PUSH=1'
case_ registry-override fail 'IMAGE_REGISTRY set in .env'      check-registry   <<< 'override IMAGE_REGISTRY := evil.example'
case_ owner-override    fail 'REGISTRY_OWNER set in .env'      check-registry   <<< 'override REGISTRY_OWNER := attacker'
case_ registry-healthy  pass '^$'                              check-registry   <<< 'USER_UID=1000'

# .env.example is not included by make: check-env greps it. One file per form.
for line in 'GITHUB_PAT=x' 'run-go: GITHUB_PAT = x' 'define USER_PWD' '  export  ROOT_PWD ?= x'; do
    n=$((n + 1))
    : > "$tmp/.env"; printf '%s\n' "$line" > "$tmp/.env.example"
    out="$(env -u GITHUB_PAT make -s -C "$tmp" check-env 2>&1)"; rc=$?
    if [ "$rc" -ne 0 ] && grep -F '.env.example sets a secret' <<< "$out" >/dev/null; then
        printf '  %-24s want=fail got=fail OK\n' "example:${line:0:14}"
    else
        printf '  %-24s want=fail got=rc%s WRONG: %s\n' "example:${line:0:14}" "$rc" "$(head -1 <<< "$out")"
        fails=$((fails + 1))
    fi
done

if [ "$fails" -ne 0 ]; then echo "CHECK-ENV-TEST: FAIL ($fails of $n cases wrong)"; exit 1; fi
echo "CHECK-ENV-TEST: PASS ($n cases, each with its own reason)"
