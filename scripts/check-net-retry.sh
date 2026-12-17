#!/usr/bin/env bash
# Gate: every network step of CI declares how it survives a network hiccup, and the
# declarations that can be checked are checked (part of `make lint`, and of
# config-check in main.yml, so a PR that touches only a workflow runs it too).
#
# THE CONTROL is the declaration (a): the author decides per step, and the decision
# is reviewable in the diff. The verb scans (d, e) are a BACKSTOP: a fixed list of
# known network commands, green for every tool not on it.
#
# Workflows (.github/workflows/*.y*ml) and composite actions
# (.github/actions/**/action.y*ml; none exist today), tracked or untracked-not-ignored:
#   (a) every step with `run:` or `uses:` carries exactly ONE marker comment, and it
#       is the FIRST line inside the step's block (the line right after its `- `
#       line, indented under it). Grammar, exactly:
#         # net: none                         no network
#         # net: none <why>                   the same, with a note (allowed here)
#         # net: retry-helper                 calls one of HELPERS below
#         # net: internal-retry <evidence>    the tool retries itself (cite where)
#         # net: single-shot <reason>         accepted single-shot, with the reason
#       An unmarked step, a marker that is not the first line, a second marker, a
#       malformed `# net:` line, or an internal-retry/single-shot without its text
#       fails.
#   (b) a `retry-helper` step must name one of HELPERS (scripts/retry.sh,
#       docker-push-retry.sh, docker-pull-retry.sh, install-tool.sh,
#       publish-image.sh) on a non-comment line.
#   (c) every aquasecurity/trivy-action step sets `skip-setup-trivy: true` (the
#       action's own setup downloads trivy single-shot), and an EARLIER step of the
#       same job runs `scripts/install-tool.sh [--verify-signature] trivy`; a
#       trivy-action step that scans for vulnerabilities (a `scanners` list with
#       vuln, or NO `scanners` input: the action's default is vuln,secret) sets
#       TRIVY_SKIP_DB_UPDATE: 'true' and an earlier step of the job prefetches the
#       DB (`--download-db-only`) through scripts/retry.sh.
#   (d) BACKSTOP over every `run:` script line (comments dropped, `\` continuations
#       folded): a network command at a command position fails unless a helper runs
#       it, i.e. a HELPER appears earlier in the same shell command (split at
#       unquoted ; & | and newlines, not at parens; a quoted `bash -c '...'` stays one command,
#       so `scripts/retry.sh -- bash -c '... | docker login ...'` is through the
#       helper, and so is anything else inside that quoted string). The list:
#       docker [image] push|pull|login, docker buildx imagetools, cosign sign*|
#       verify*, crane, oras, skopeo, helm push|pull, wget, and curl without
#       `--retry` in the same command. Lines whose command word is echo/printf are
#       not scanned (messages).
#   (f) every `steps:` key is one this parser read: a quoted key ("steps":), an
#       anchor (steps: &s), an alias or flow style (steps: [...]) fails, and so does
#       a file with a `runs-on:` job but zero parsed steps.
# Makefile: (e) the same command-position model over every recipe line (comment
#   lines dropped, `\` continuations folded), for `docker [image] push` only: it
#   fails unless scripts/docker-push-retry.sh runs it.
# COMMAND POSITION (d, e): the tool word may follow anything that is not a word
#   character, `.` or `-`, as in scripts/check-apt-retry.sh: so FOO=1 docker, sudo
#   docker, if docker, then docker, ! docker, timeout 60 docker, command/exec/env/
#   xargs docker, /usr/bin/docker, "docker", and a variable named after the tool
#   ($DOCKER, ${DOCKER}, $(DOCKER), any case) are all seen; global options with or
#   without a value may sit between the tool and its verb (docker --context x push).
#
# NOT seen (stated, not solved): whether a `none`/`internal-retry`/`single-shot`
# declaration is TRUE (the gate checks it exists, not what it claims; review does);
# a network command not on the backstop list (git, gh, aws, kubectl, a docker build
# --push, ...); one behind a variable not named after the tool, an alias, a
# function, `eval`, or a word split by quotes (do'ck'er); one that a helper call
# earlier in the same quoted `bash -c` string "covers"; network calls inside an
# action's own code, or inside any script or make target a step runs (the step's
# marker carries that claim, e.g. the lint steps' `internal-retry`); Dockerfiles
# (scripts/check-apt-retry.sh covers apt and get.docker.com there; the other RUN
# downloads are covered only by their own retry flags, reviewed by hand); any
# Makefile network command other than docker push (the run-* `docker pull` of an
# absent image is single-shot and interactive); YAML whose steps come from
# anchors/aliases or flow style is REFUSED (f), not parsed.
# Tokens the gate looks for are composed at run time, so this file and its tests
# contribute no match of their own.
# Usage: scripts/check-net-retry.sh [--workflows DIR] [--makefile FILE]
# Exit: 0 pass; 1 a finding, or nothing to check (fail closed); 2 usage.
set -euo pipefail

cd "$(dirname "$0")/.."
wf_dir="" mk=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --workflows) [ "$#" -ge 2 ] || { echo "usage: $0 [--workflows DIR] [--makefile FILE]" >&2; exit 2; }; wf_dir="$2"; shift 2 ;;
    --makefile) [ "$#" -ge 2 ] || { echo "usage: $0 [--workflows DIR] [--makefile FILE]" >&2; exit 2; }; mk="$2"; shift 2 ;;
    *) echo "usage: $0 [--workflows DIR] [--makefile FILE]" >&2; exit 2 ;;
  esac
done
files=()
if [ -n "$wf_dir" ]; then
  while IFS= read -r f; do files+=("$f"); done < <(find "$wf_dir" -type f \( -name '*.yml' -o -name '*.yaml' \) | sort)
else
  while IFS= read -r f; do
    if [ -n "$f" ]; then files+=("$f"); fi
  done < <(git ls-files --cached --others --exclude-standard -- '.github/workflows/*.yml' '.github/workflows/*.yaml' \
             ':(glob).github/actions/**/action.yml' ':(glob).github/actions/**/action.yaml')
fi
mk="${mk:-Makefile}"
[ -r "$mk" ] || { echo "check-net-retry: FAIL: cannot read the Makefile '$mk'" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "check-net-retry: FAIL: python3 not found" >&2; exit 1; }

python3 -I - "$mk" "${files[@]}" <<'PY'
import re, sys

mk_path, wf_paths = sys.argv[1], sys.argv[2:]
# Composed at run time: no literal of the scanned forms in this file.
D, P = "dock" + "er", "pu" + "sh"
NET = "#" + r"\s*net:"
HELPERS = ["retry", "docker-push-retry", "docker-pull-retry", "install-tool", "publish-image"]
HELPER_RE = re.compile(r"(^|[^A-Za-z0-9_./-])(\./)?scripts/(" + "|".join(map(re.escape, HELPERS)) + r")\.sh([^A-Za-z0-9_.-]|$)")
MARK_ANY = re.compile(r"^\s*" + NET)
MARK_OK = re.compile(r"^\s*" + NET + r"[ \t]*(none(?:[ \t]+\S.*)?|retry-helper|internal-retry[ \t]+\S.*|single-shot[ \t]+\S.*)[ \t]*$")
TRIVY = re.compile(r"^\s*(-\s+)?uses:\s*['\"]?aquasecurity/trivy-" + "action@")
INSTALL_TRIVY = re.compile(r"(^|[^A-Za-z0-9_./-])(\./)?scripts/install-tool\.sh(\s+--verify-signature)?\s+['\"]?trivy['\"]?(\s|$)")

# --- the command-position model ---------------------------------------------------
def tool(t):
    """The tool word t at a command position, or a variable named after it."""
    return (r"(?<![A-Za-z0-9_.\-])(?:\$[({]?(?i:" + t + r")[)}]?|(?:[^\s;&|()'\"]*/)?" + t + r")['\"]?")
OPTS = r"(?:\s+--?[A-Za-z][^\s;&|]*(?:\s+[^-\s;&|][^\s;&|]*)?)*"
END = r"(?![A-Za-z0-9_-])"
NETCMDS = [
    (D + " push/pull/login", re.compile(tool(D) + OPTS + r"\s+(?:image\s+)?(?:" + P + "|pull|login)" + END)),
    (D + " buildx imagetools", re.compile(tool(D) + OPTS + r"\s+buildx" + OPTS + r"\s+imagetools" + END)),
    ("cosign sign/verify", re.compile(tool("cos" + "ign") + OPTS + r"\s+(?:sign|verify)[a-z-]*" + END)),
    ("crane", re.compile(tool("cra" + "ne") + r"(?=\s|$)")),
    ("oras", re.compile(tool("or" + "as") + r"(?=\s|$)")),
    ("skopeo", re.compile(tool("sko" + "peo") + r"(?=\s|$)")),
    ("helm push/pull", re.compile(tool("he" + "lm") + OPTS + r"\s+(?:" + P + "|pull)" + END)),
    ("wget", re.compile(tool("wg" + "et") + r"(?=\s|$)")),
]
CURL = re.compile(tool("cu" + "rl") + r"(?=\s|$)")
CURL_RETRY = re.compile(r"(?<![A-Za-z0-9_-])--retry(?=[\s=]|$)")
MK_PUSH = re.compile(tool(D) + OPTS + r"\s+(?:image\s+)?" + P + END)
LEAD = re.compile(r"^\s*(?:(?:!|[A-Za-z_][A-Za-z0-9_]*=(?:\"[^\"]*\"|'[^']*'|\S*)|if|then|else|elif|do|while|until|time|[@+-])\s+)*")

def segments(text):
    """Shell commands of TEXT: split at unquoted ; & | and newlines, unquoted
    comments dropped; quoted text stays inside its command."""
    out, cur, q, i = [], [], None, 0
    while i < len(text):
        c = text[i]
        if q == "'":
            cur.append(c); q = None if c == "'" else q
        elif q == '"':
            cur.append(c)
            if c == "\\" and i + 1 < len(text):
                cur.append(text[i + 1]); i += 1
            elif c == '"':
                q = None
        elif c == "\\" and i + 1 < len(text):
            cur.append(c); cur.append(text[i + 1]); i += 1
        elif c in "'\"":
            cur.append(c); q = c
        elif c == "#" and (not cur or cur[-1].isspace()):
            while i < len(text) and text[i] != "\n":
                i += 1
            continue
        elif c in ";&|\n":
            out.append("".join(cur)); cur = []
        else:
            cur.append(c)
        i += 1
    out.append("".join(cur))
    return [s for s in out if s.strip()]

def fold(text):
    return re.sub(r"\\[ \t]*\n", " ", text)

def bare_net(text, pats):
    """[(label, command)] for each network command in TEXT not run by a helper."""
    found = []
    for seg in segments(fold(text)):
        rest = seg[LEAD.match(seg).end():]
        if re.match(r"(echo|printf)(\s|$)", rest):
            continue
        h = HELPER_RE.search(seg)
        for label, rx in pats:
            for m in rx.finditer(seg):
                if label == "curl" and CURL_RETRY.search(seg):
                    continue
                if h and h.start() < m.start():
                    continue
                found.append((label, seg.strip()))
    return found

WF_PATS = NETCMDS + [("curl", CURL)]

bad, n_steps, n_marked, n_helper, n_helper_ok, n_trivy, n_trivy_ok = [], 0, 0, 0, 0, 0, 0
n_runs, n_net_ok, n_net_bare = 0, 0, 0
classes = {}

def indent(s):
    return len(s) - len(s.lstrip(" "))

def is_code(l):
    s = l.strip()
    return s != "" and not s.startswith("#")

STEPS_OK = re.compile(r"^(\s*)steps:\s*(#.*)?$")
STEPS_ANY = re.compile(r"""^\s*(-\s+)?["']?steps["']?\s*:""")

def steps_lists(lines):
    """Yield (key_line, [(start_line, [lines...]), ...]) per `steps:` list."""
    i = 0
    while i < len(lines):
        m = STEPS_OK.match(lines[i])
        if not m:
            i += 1
            continue
        key_ind = len(m.group(1))
        j, item_ind, steps = i + 1, None, []
        while j < len(lines):
            l = lines[j]
            if not is_code(l):
                if steps and l.strip() and indent(l) > item_ind:
                    steps[-1][1].append(l)
                elif steps and not l.strip():
                    steps[-1][1].append(l)
                j += 1
                continue
            ind = indent(l)
            if item_ind is None:
                if not l.lstrip().startswith("- ") or ind < key_ind:
                    break
                item_ind = ind
            if ind < item_ind or (ind == item_ind and not l.lstrip().startswith("- ")):
                break
            if ind == item_ind:
                steps.append((j + 1, [l]))
            else:
                steps[-1][1].append(l)
            j += 1
        yield i + 1, steps
        i = j if j > i else i + 1

def run_script(body):
    """The `run:` script of a step body (block or inline), or None."""
    head = body[0]
    key_ind = indent(head) + 2 if head.lstrip().startswith("- ") else indent(head)
    for k, l in enumerate(body):
        m = re.match(r"^(\s*)(-\s+)?run:\s*(.*)$", l)
        if not m:
            continue
        ind = len(m.group(1)) + (len(m.group(2)) if m.group(2) else 0)
        if ind != key_ind:
            continue
        val = m.group(3)
        if re.match(r"^[|>][-+0-9]*\s*(#.*)?$", val):
            block = []
            for l2 in body[k + 1:]:
                if l2.strip() and indent(l2) <= ind:
                    break
                block.append(l2)
            return "\n".join(block)
        v = val.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in "'\"":
            v = v[1:-1]
        return v
    return None

for path in wf_paths:
    with open(path, encoding="utf-8") as fh:
        lines = fh.read().split("\n")
    parsed_keys, n_file_steps = set(), 0
    for key_line, steps in steps_lists(lines):
        parsed_keys.add(key_line)
        n_file_steps += len(steps)
        installed, prefetched = False, False
        for start, body in steps:
            code = [l for l in body if is_code(l)]
            keyed = [l for l in code if re.match(r"^\s*(-\s+)?(run|uses):", l)]
            text = "\n".join(code)
            where = f"{path}:{start}"
            if keyed:
                n_steps += 1
                marks = [l for l in body if MARK_ANY.match(l)]
                if len(marks) == 0:
                    bad.append(f"{where}: step has no '# net: <class>' marker")
                elif len(marks) > 1:
                    bad.append(f"{where}: step has {len(marks)} '# net:' markers, want 1")
                elif len(body) < 2 or body[1] is not marks[0]:
                    bad.append(f"{where}: the '# net:' marker must be the first line inside the step (right after its '- ' line)")
                elif not MARK_OK.match(marks[0]):
                    bad.append(f"{where}: malformed marker '{marks[0].strip()}' (none | retry-helper | internal-retry <evidence> | single-shot <reason>)")
                else:
                    n_marked += 1
                    cls = MARK_OK.match(marks[0]).group(1).split()[0]
                    classes[cls] = classes.get(cls, 0) + 1
                    if cls == "retry-helper":
                        n_helper += 1
                        if any(HELPER_RE.search(l) for l in code):
                            n_helper_ok += 1
                        else:
                            bad.append(f"{where}: marked retry-helper but calls none of scripts/{{{','.join(HELPERS)}}}.sh")
            script = run_script(body)
            if script is not None:
                n_runs += 1
                n_net_ok += sum(1 for s in segments(fold(script)) if HELPER_RE.search(s))
                for label, cmd in bare_net(script, WF_PATS):
                    n_net_bare += 1
                    bad.append(f"{where}: '{label}' not run by a helper (backstop list): {cmd[:120]}")
            if any(TRIVY.match(l) for l in code):
                n_trivy += 1
                ok = True
                if not any(re.match(r"^\s*skip-setup-trivy:\s*['\"]?true['\"]?\s*(#.*)?$", l) for l in code):
                    bad.append(f"{where}: trivy-action without skip-setup-trivy: true (its own setup downloads trivy single-shot)"); ok = False
                if not installed:
                    bad.append(f"{where}: trivy-action with no earlier scripts/install-tool.sh trivy step in this job"); ok = False
                sc = [re.sub(r"\s*#.*$", "", l) for l in code if re.match(r"^\s*scanners:", l)]
                vuln = not sc or any(re.search(r"\bvuln\b", l) for l in sc)
                if vuln:
                    why = "" if sc else " (no scanners: input; the action's default includes vuln)"
                    if not any(re.match(r"^\s*TRIVY_SKIP_DB_UPDATE:\s*['\"]?true['\"]?\s*(#.*)?$", l) for l in code):
                        bad.append(f"{where}: vuln trivy-action without TRIVY_SKIP_DB_UPDATE: 'true'{why} (the DB download is single-shot in the action)"); ok = False
                    if not prefetched:
                        bad.append(f"{where}: vuln trivy-action with no earlier DB prefetch (scripts/retry.sh ... --download-db-only) in this job{why}"); ok = False
                if ok:
                    n_trivy_ok += 1
            if any(INSTALL_TRIVY.search(l) for l in code):
                installed = True
            if any(re.search(r"scripts/retry\.sh", l) for l in code) and "--download-db-only" in text:
                prefetched = True
    for n, l in enumerate(lines, 1):
        if STEPS_ANY.match(l) and n not in parsed_keys:
            bad.append(f"{path}:{n}: a 'steps' key this gate cannot parse (quoted, anchored, aliased or flow style): '{l.strip()}'")
    if n_file_steps == 0 and any(re.match(r"^\s*runs-on:", l) for l in lines):
        bad.append(f"{path}: has a runs-on: job but zero parsed steps")

# Makefile: fold continuations, drop comment lines, the same model for D P.
with open(mk_path, encoding="utf-8") as fh:
    raw = fh.read().split("\n")
logical, buf, start = [], "", 0
for n, l in enumerate(raw, 1):
    if not buf:
        start = n
    if l.endswith("\\"):
        buf += l[:-1] + " "
        continue
    logical.append((start, buf + l))
    buf = ""
n_recipe, n_push, n_push_ok = 0, 0, 0
for start, l in logical:
    if not l.startswith("\t"):
        continue
    body = l.lstrip("\t").lstrip("@+- ")
    if body.startswith("#") or not body.strip():
        continue
    n_recipe += 1
    for label, cmd in bare_net(body, [(D + " " + P, MK_PUSH)]):
        n_push += 1
        bad.append(f"{mk_path}:{start}: '{D} {P}' at a command position; push through scripts/docker-push-retry.sh: {cmd[:120]}")
    if HELPER_RE.search(body) and "docker-push-retry" in body:
        n_push_ok += 1

if not wf_paths:
    print("check-net-retry: FAIL: no workflow files to check (fail closed)"); sys.exit(1)
if n_steps == 0:
    print(f"check-net-retry: FAIL: 0 run/uses steps in {len(wf_paths)} workflow file(s) (fail closed)"); sys.exit(1)
if n_recipe == 0:
    print(f"check-net-retry: FAIL: 0 recipe lines in {mk_path} (fail closed)"); sys.exit(1)
summary = (f"steps marked {n_marked} of {n_steps} in {len(wf_paths)} file(s) "
           f"({', '.join(f'{k}={v}' for k, v in sorted(classes.items()))}); "
           f"retry-helper calls verified {n_helper_ok} of {n_helper}; "
           f"trivy-action steps with skip-setup-trivy + install {n_trivy_ok} of {n_trivy}; "
           f"backstop: {n_runs} run: scripts, {n_net_ok} helper command(s), {n_net_bare} bare network command(s); "
           f"Makefile push commands via docker-push-retry.sh {n_push_ok}, bare {n_push} (in {n_recipe} recipe lines)")
if bad:
    for b in bad:
        print("  " + b)
    print(f"check-net-retry: FAIL: {len(bad)} problem(s) above; {summary}")
    sys.exit(1)
print(f"check-net-retry: PASS: {summary}")
PY
