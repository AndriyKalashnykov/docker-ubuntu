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
#   (a) every list item of a `steps:` list is a step and is counted; each must have
#       an unquoted block-style `run:` or `uses:` key at the step's key indent (the
#       column after `- `, however many spaces follow the dash): a flow-mapping
#       item (`- {name: a, run: x}`), a quoted key ("run":) or an item with neither
#       key fails, never "not a step". Every step carries exactly ONE marker
#       comment, and it is the FIRST line inside the step's block (the line right
#       after its `- ` line, indented under it). Grammar, exactly:
#         # net: none                         no network
#         # net: none <why>                   the same, with a note (allowed here)
#         # net: retry-helper                 calls one of HELPERS below
#         # net: internal-retry <evidence>    the tool retries itself (cite where)
#         # net: single-shot <reason>         accepted single-shot, with the reason
#       An unmarked step, a marker that is not the first line, a second marker, a
#       malformed `# net:` line, or an internal-retry/single-shot without its text
#       fails. The run: script is read from a block scalar (run: |), a one-line
#       plain or quoted scalar, or a plain scalar continued on deeper-indented
#       lines (folded with spaces, as YAML does); `run :` (a space before the colon)
#       is the same key. A QUOTED scalar continued over several lines is refused:
#       its escapes and folding are not modelled, so it could hide a command; so
#       is a one-line double-quoted scalar holding a backslash (YAML decodes \t to
#       a TAB), and text after a closing quote other than ` # comment`. A
#       single-quoted one is decoded ('' is a quote). A block scalar is
#       de-indented as YAML does; a folded one (run: >) is scanned line by line,
#       not folded into one line, which errs toward flagging.
#   (b) a `retry-helper` step must call one of HELPERS (scripts/retry.sh,
#       docker-push-retry.sh, docker-pull-retry.sh, install-tool.sh,
#       publish-image.sh) at a command position of its run: script (HELPER
#       POSITION below), not merely name it. No pipe may feed a helper
#       (`x | scripts/retry.sh ...`): attempt 1 consumes stdin, so a retry reads
#       EOF (scripts/retry.sh header); workflows, the Makefile and scripts alike.
#   (c) every aquasecurity/trivy-action step sets `skip-setup-trivy: true` (the
#       action's own setup downloads trivy single-shot), and an EARLIER step of the
#       same job runs `scripts/install-tool.sh [--verify-signature] trivy`; a
#       trivy-action step that scans for vulnerabilities (a `scanners` list with
#       vuln, or NO `scanners` input: the action's default is vuln,secret) sets
#       TRIVY_SKIP_DB_UPDATE: 'true' and an earlier step of the job prefetches the
#       DB through scripts/retry.sh: a helper at a command position (HELPER
#       POSITION) whose own command carries `--download-db-only`.
#   (d) BACKSTOP over every `run:` script line (comments dropped, `\`-newline
#       continuations read as a blank outside single quotes): a network command at a command position fails unless a helper runs
#       it, i.e. a HELPER at a command position appears earlier in the same shell
#       command (split at
#       unquoted ; & | and newlines, not at parens; a quoted `bash -c '...'` stays one command,
#       so `scripts/retry.sh -- bash -c '... | docker login ...'` is through the
#       helper, and so is anything else inside that quoted string; a helper
#       started inside $( ), backticks or ( ) runs only what is inside them, so
#       `T="$(scripts/retry.sh -- x)" docker login` is bare). The list:
#       docker [image] push|pull|login, docker buildx imagetools, cosign sign*|
#       verify*, crane, oras, skopeo, helm push|pull, wget, and curl without
#       `--retry N` (N >= 1; a non-literal value such as "$VAR" is accepted, it
#       cannot be evaluated here) in the same command. A command whose word is
#       echo/printf is not scanned (a message) unless it holds `$(` or a backtick.
#   (f) every `steps:` key is one this parser read: a quoted key ("steps":), an
#       anchor (steps: &s), an alias or flow style (steps: [...]) fails, and so does
#       a file with a `runs-on:` job but zero parsed steps.
# Makefile: (e) the same command-position model over every recipe line (comment
#   lines dropped, `\` continuations joined), for `docker [image] push|pull`: it
#   fails unless a helper runs it. EXEMPT BY NAME: the `docker pull` in
#   `define run-image` (MK_PULL_EXEMPT_DEFINES): an interactive, local-only pull of
#   an absent image whose failure the operator sees at once (single-shot).
# Scripts: (g) every scripts/*.sh (--scripts DIR) except the helpers that run the
#   tool themselves by design (retry.sh, docker-push-retry.sh, docker-pull-retry.sh:
#   SCRIPT_EXEMPT, by name; install-tool.sh and publish-image.sh call it only
#   through those, so they are scanned) and the *-test.sh fixture
#   harnesses (their stub bodies and quoted expectations hold the tool words; the
#   only real network call in one, apt-retry-test.sh's image pull, goes through
#   scripts/docker-pull-retry.sh and is local-only): the backstop list at a STRICT
#   command position (segment start after assignments, if/then/!/sudo/command/
#   exec/env/timeout/xargs/nice/nohup/stdbuf [-i|-o|-e MODE]/time, or right after
#   `$(`, a backtick, `(`, `{`, or
#   a case arm's `) `; never inside a quoted string, except a `$(...)` or backtick
#   within double quotes),
#   not merely after a non-word character, since scripts quote the tool words in
#   messages and patterns. It prints scripts scanned N of M and the non-comment
#   lines they hold, and fails closed when that is 0 (an emptied script is not a
#   scanned one).
# COMMAND POSITION (d, e): the tool word may follow anything that is not a word
#   character, `.` or `-`, as in scripts/check-apt-retry.sh: so FOO=1 docker, sudo
#   docker, if docker, then docker, ! docker, timeout 60 docker, command/exec/env/
#   xargs docker, /usr/bin/docker, "docker", 'docker', \docker, and a variable named after the tool
#   ($DOCKER, ${DOCKER}, $(DOCKER), any case) are all seen; global options with or
#   without a value may sit between the tool and its verb (docker --context x push).
# QUOTING (every scan): '...', "...", $'...' (a backslash escapes the next
#   character) and heredoc bodies. The delimiter (<<WORD, <<-WORD) is a whole
#   shell word, `<<END-OF-FILE` included, with its quotes and backslashes removed
#   as bash does (E"O"F, "E"OF and E\OF are EOF, quoted; $EOF is the literal
#   $EOF, $'EOF' is EOF). A body with a terminator line ENDS there and the scan
#   resumes after it, so nothing in the body (an apostrophe, an open quote) can
#   desync the code after the terminator. A body with a shell word (sh, bash,
#   ...) in its command or the rest of its line (a ` #...` comment dropped first)
#   is scanned once as code, on its own. Any other body is DATA: scanned LINE BY LINE, each line on
#   its own, so every line is still seen by the bare-command and pipe scans
#   (whether a program runs the body is not decidable here: `cat <<EOF |` + `sh`
#   on a later line, `. /dev/stdin`, `eval "$x"`, `bash file`), but a helper on a
#   data line proves nothing for (b), (c) or the helper counts. Only a body with
#   no terminator line is scanned as code to the end of the text, as bash reads
#   it to EOF; there, a quote in the body can still swallow the lines after it.
#   Terminators are found on the raw text, before any continuation is joined; in
#   an UNQUOTED body a line ending in `\` joins the next, as bash does, so that
#   next line is never the terminator. `<<` inside $(( )) or (( )) is a shift,
#   not a heredoc.
# HELPER POSITION (b, d, e, g): a helper counts only at a command position: the
#   start of its command (after assignments and the prefixes above) or right after
#   `$(`, a backtick, `(` or `{ `, and only where that is shell code: unquoted, or
#   inside a `$(...)`/backtick within double quotes (code_mask). Started after
#   `$(`, a backtick or `(`, it covers only what is inside them. So
#   `H=scripts/retry.sh docker push x` (an assignment), `docker push x
#   scripts/retry.sh` (an argument) and `echo "failed (scripts/retry.sh exit $?)"`
#   (a string) are bare.
#
# NOT seen (stated, not solved): whether a `none`/`internal-retry`/`single-shot`
# declaration is TRUE (the gate checks it exists, not what it claims; review does);
# a network command not on the backstop list (git, gh, aws, kubectl, a docker build
# --push, ...); one behind a variable not named after the tool, an alias, a
# function, `eval`, or a word split by quotes (do'ck'er); one that a helper call
# earlier in the same quoted `bash -c` string "covers"; network calls inside an
# action's own code; in scripts, a tool inside a quoted `bash -c '...'` string
# (also on a heredoc body line: `python3 - <<EOF` holding os.system("...") is a
# quoted string there), or a tool not on the backstop list (git, gh, ...); a
# heredoc body read line by line splits any construct that spans its lines (a
# helper on one body line covers nothing on the next: that errs toward
# flagging); a delimiter holding a newline, or an escape inside $'...' (not
# decoded), is not recognised (its body is then scanned as code); a heredoc
# started inside a double-quoted $(...) (x="$(cat <<EOF) is not recognised
# either, so a `"` in its body flips the quote state and can hide the code
# after its terminator (the gate passes while bash runs it); the
# *-test.sh harnesses (g); scripts outside scripts/ (base/scripts runs in the
# image, not in CI); the make targets a step runs beyond the Makefile scan (e)
# (the step's marker carries that claim, e.g. the lint steps' `internal-retry`); Dockerfiles
# (scripts/check-apt-retry.sh covers apt and get.docker.com there; the other RUN
# downloads are covered only by their own retry flags, reviewed by hand); any
# Makefile network command other than docker push/pull; YAML whose steps come
# from anchors/aliases or flow style is REFUSED (f), not parsed.
# Tokens the gate looks for are composed at run time, so this file and its tests
# contribute no match of their own.
# Usage: scripts/check-net-retry.sh [--workflows DIR] [--makefile FILE] [--scripts DIR]
#   (relative paths are taken from the caller's directory)
# Exit: 0 pass; 1 a finding, or nothing to check (fail closed); 2 usage.
set -euo pipefail

usage() { echo "usage: $0 [--workflows DIR] [--makefile FILE] [--scripts DIR]" >&2; exit 2; }
# abs P: P made absolute against the CALLER's directory (resolved before the cd below).
abs() { case "$1" in /*) printf '%s' "$1" ;; *) printf '%s/%s' "$PWD" "$1" ;; esac; }
wf_dir="" mk="" sc_dir=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --workflows) [ "$#" -ge 2 ] && [ -n "$2" ] || usage; wf_dir="$(abs "$2")"; shift 2 ;;
    --makefile) [ "$#" -ge 2 ] && [ -n "$2" ] || usage; mk="$(abs "$2")"; shift 2 ;;
    --scripts) [ "$#" -ge 2 ] && [ -n "$2" ] || usage; sc_dir="$(abs "$2")"; shift 2 ;;
    *) usage ;;
  esac
done
cd "$(dirname "$0")/.."
files=()
if [ -n "$wf_dir" ]; then
  while IFS= read -r f; do files+=("$f"); done < <(find "$wf_dir" -type f \( -name '*.yml' -o -name '*.yaml' \) | sort)
else
  while IFS= read -r f; do
    if [ -n "$f" ]; then files+=("$f"); fi
  done < <(git ls-files --cached --others --exclude-standard -- '.github/workflows/*.yml' '.github/workflows/*.yaml' \
             ':(glob).github/actions/**/action.yml' ':(glob).github/actions/**/action.yaml')
fi
mk="${mk:-$PWD/Makefile}"
sc_dir="${sc_dir:-$PWD/scripts}"
[ -r "$mk" ] || { echo "check-net-retry: FAIL: cannot read the Makefile '$mk'" >&2; exit 1; }
[ -d "$sc_dir" ] || { echo "check-net-retry: FAIL: no scripts directory '$sc_dir'" >&2; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "check-net-retry: FAIL: python3 not found" >&2; exit 1; }

python3 -I - "$mk" "$sc_dir" "${files[@]}" <<'PY'
import os, re, sys

mk_path, sc_dir, wf_paths = sys.argv[1], sys.argv[2], sys.argv[3:]
# Composed at run time: no literal of the scanned forms in this file.
D, P = "dock" + "er", "pu" + "sh"
NET = "#" + r"\s*net:"
HELPERS = ["retry", "docker-push-retry", "docker-pull-retry", "install-tool", "publish-image"]
# The helpers that run the network tool THEMSELVES, at a command position, by
# design: exempt from the scripts scan (g). install-tool.sh and publish-image.sh run
# every network call through retry.sh / the docker-*-retry.sh wrappers, so they are
# scanned like any other script.
SCRIPT_EXEMPT = {"retry", "docker-push-retry", "docker-pull-retry"}
HELPER_PATH = r"(?P<hp>(?:\./)?scripts/(?:" + "|".join(map(re.escape, HELPERS)) + r")\.sh(?![A-Za-z0-9_.-]))"
# Words that may precede a command word: assignments, keywords, wrappers.
WRAP = (r"\s*(?:(?:[A-Za-z_][A-Za-z0-9_]*=(?:\"[^\"]*\"|'[^']*'|[^\s\"';&|]*)|!|if|then|else|elif|do|while|until"
        r"|sudo(?:\s+-\S+)*|exec|nice|nohup|time|command(?!\s+-[vV])|env(?:\s+-\S+)*|timeout(?:\s+-\S+)*\s+\S+|xargs(?:\s+-\S+)*"
        r"|stdbuf(?:\s+(?:-[ioe]\s*[^\s;&|]+|--(?:input|output|error)=[^\s;&|]+))*)\s+)*")
# A helper at a command position: the start of its command, or right after $( ` (
# or `{ ` -- and only where that is shell code (helper_at): never inside a quoted
# string. The anchor (group a) decides what the helper runs (helpers_at): from `$(`,
# a backtick or `(`, only what sits inside that substitution or subshell; from the
# start of the command or `{ `, the rest of the command.
HELPER_POS = re.compile(r"(?P<a>^|\$\(|`|\(|\{\s)" + WRAP + HELPER_PATH)
# A command position inside a segment, for the STRICT script model (g): after $(
# ` ( {, or a case arm's `) ` -- again only where that is shell code.
CMD_START = re.compile(r"\$\(|`|(?<![$\w])\(|\{\s|\)\s")
MARK_ANY = re.compile(r"^\s*" + NET)
MARK_OK = re.compile(r"^\s*" + NET + r"[ \t]*(none(?:[ \t]+\S.*)?|retry-helper|internal-retry[ \t]+\S.*|single-shot[ \t]+\S.*)[ \t]*$")
TRIVY = re.compile(r"^\s*(-\s+)?uses:\s*['\"]?aquasecurity/trivy-" + "action@")
INSTALL_TRIVY = re.compile(r"(^|[^A-Za-z0-9_./-])(\./)?scripts/install-tool\.sh(\s+--verify-signature)?\s+['\"]?trivy['\"]?(\s|$)")

# --- the command-position model ---------------------------------------------------
def tool(t):
    """The tool word t at a command position, or a variable named after it; a
    leading backslash (alias bypass) or quote ("docker", 'docker') included."""
    return (r"(?<![A-Za-z0-9_.\-])(?:\\|[\"'])?(?:\$[({]?(?i:" + t + r")[)}]?|(?:[^\s;&|()'\"]*/)?" + t + r")['\"]?")
OPTS = r"(?:\s+--?[A-Za-z][^\s;&|]*(?:\s+[^-\s;&|][^\s;&|]*)?)*"
END = r"(?![A-Za-z0-9_-])"
NETCMDS = [
    (D + " push/pull/login", re.compile(tool(D) + OPTS + r"\s+(?:image\s+)?(?:" + P + "|pull|login)" + END)),
    (D + " buildx imagetools", re.compile(tool(D) + OPTS + r"\s+buildx" + OPTS + r"\s+imagetools" + END)),
    ("cos" + "ign sign/verify", re.compile(tool("cos" + "ign") + OPTS + r"\s+(?:sign|verify)[a-z-]*" + END)),
    ("crane", re.compile(tool("cra" + "ne") + r"(?=\s|$)")),
    ("oras", re.compile(tool("or" + "as") + r"(?=\s|$)")),
    ("skopeo", re.compile(tool("sko" + "peo") + r"(?=\s|$)")),
    ("he" + "lm push/pull", re.compile(tool("he" + "lm") + OPTS + r"\s+(?:" + P + "|pull)" + END)),
    ("wget", re.compile(tool("wg" + "et") + r"(?=\s|$)")),
]
CURL = re.compile(tool("cu" + "rl") + r"(?=\s|$)")
CURL_RETRY = re.compile(r"(?<![A-Za-z0-9_-])--retry(?:=|\s+)(\S+)")
MK_NET = re.compile(tool(D) + OPTS + r"\s+(?:image\s+)?(" + P + r"|pull)" + END)
MK_PULL_EXEMPT_DEFINES = {"run-image"}

def curl_retries(seg):
    """True when SEG gives curl a --retry of at least 1 (a non-literal counts)."""
    m = CURL_RETRY.search(seg)
    if not m:
        return False
    v = m.group(1).strip("\"'")
    return not v.isdigit() or int(v) >= 1
LEAD = re.compile(r"^\s*(?:(?:!|[A-Za-z_][A-Za-z0-9_]*=(?:\"[^\"]*\"|'[^']*'|\S*)|if|then|else|elif|do|while|until|time|[@+-])\s+)*")

# The delimiter is a whole shell word (`<<END-OF-FILE` is END-OF-FILE, never END):
# it ends at a blank, an operator or the end of the line, and may mix plain text,
# '...', "..." and backslash escapes (E"O"F, "E"OF, E\OF are all EOF, quoted; $EOF
# is the literal $EOF, unquoted; $'EOF' is EOF: measured, bash 5.3). heredoc_word()
# removes the quotes; any quote or backslash makes the body literal.
HEREDOC_OP = re.compile(r"<<(-?)[ \t]*(?P<w>(?:'[^'\n]*'|\"(?:[^\"\\\n]|\\.)*\"|\\.|[^\s;&|<>()'\"\\])+)(?=[\s;&|<>()]|$)")
# The separator segments() gives a line of a DATA heredoc body (see code_segments).
BODY = "<<"
SHELL_WORD = re.compile(r"(?<![A-Za-z0-9_.-])(?:[^\s;&|()'\"]*/)?(?:ba|z|da|k)?sh(?![A-Za-z0-9_.-])")

def heredoc_word(raw):
    """(word, quoted) of a heredoc delimiter RAW as HEREDOC_OP matched it: quotes
    and backslashes removed, as bash does; quoted when RAW held any of them."""
    out, i, quoted = [], 0, False
    while i < len(raw):
        c = raw[i]
        if c == "$" and raw.startswith("'", i + 1):
            i += 1  # $'EOF' is EOF (measured, bash 5.3); its escapes are not decoded
            continue
        if c == "'":
            j = raw.index("'", i + 1); out.append(raw[i + 1:j]); i = j + 1; quoted = True
        elif c == '"':
            j, quoted = i + 1, True
            while raw[j] != '"':
                if raw[j] == "\\" and raw[j + 1] in '"\\$`':
                    out.append(raw[j + 1]); j += 2
                else:
                    out.append(raw[j]); j += 1
            i = j + 1
        elif c == "\\":
            out.append(raw[i + 1]); i += 2; quoted = True
        else:
            out.append(c); i += 1
    return "".join(out), quoted

def strip_comment(s):
    """S without an unquoted ` #...` comment (a # at the start or after a blank)."""
    q, i = None, 0
    while i < len(s):
        c = s[i]
        if q:
            if c == "\\" and q == '"':
                i += 1
            elif c == q:
                q = None
        elif c == "\\":
            i += 1
        elif c in "'\"":
            q = c
        elif c == "#" and (i == 0 or s[i - 1].isspace()):
            return s[:i]
        i += 1
    return s

def heredoc_body_end(text, start, word, dash, quoted):
    """Index of the newline ending the terminator line of a heredoc body starting at
    START (or len(TEXT) when that line is the last), or None when no line is the
    terminator (then the body is NOT a data body). An UNQUOTED delimiter's body
    joins a line ending in an odd number of backslashes with the next, as bash
    does before it compares the terminator (measured, bash 5.3: `a \\` then `EOF`
    is the body line `a EOF`); a quoted one's body is literal."""
    pos, joined = start, False
    while pos <= len(text):
        nl = text.find("\n", pos)
        line = text[pos:] if nl < 0 else text[pos:nl]
        if not joined and (line.lstrip("\t") if dash else line) == word:
            return len(text) if nl < 0 else nl
        if nl < 0:
            return None
        joined = not quoted and (len(line) - len(line.rstrip("\\"))) % 2 == 1
        pos = nl + 1
    return None

def segments(text, seps=False):
    """Shell commands of TEXT: split at unquoted ; & | and newlines, unquoted
    comments dropped; quoted text ('...', "...", $'...' with its backslash
    escapes) stays inside its command, and a backslash-newline outside single
    quotes is a line continuation (read as a blank). A heredoc body (<<WORD,
    <<-WORD, quoted or not) ends at its terminator line, and the scan resumes
    after it: whatever the body holds (an apostrophe, an open "), the code after
    the terminator is read in sync. A body whose command or rest of line (its
    comment dropped) holds a shell word (sh, bash, ...) is scanned once as code,
    on its own; any other body is DATA, scanned LINE BY LINE, each line its own
    segments() call, so every line is still seen (a body fed to a program that
    runs it is not always recognisable: `cat <<EOF |` with `sh` after the
    terminator, `. /dev/stdin`, `eval "$x"`). Its segments carry the separator
    BODY, which code_segments() drops. Only a body no line terminates is scanned
    as code to the end of TEXT, as bash reads it to EOF. `<<` inside $(( )) or
    (( )) is a shift, not a heredoc. With seps, a list of (separator before it,
    command): '|' and '|&' mark a pipe INTO the command."""
    out, cur, q, i, sep, sepl, pend, ar = [], [], None, 0, "", [], [], 0
    while i < len(text):
        c = text[i]
        if q == "'":
            cur.append(c); q = None if c == "'" else q
        elif q == "$'":
            cur.append(c)
            if c == "\\" and i + 1 < len(text):
                cur.append(text[i + 1]); i += 1
            elif c == "'":
                q = None
        elif q == '"':
            if c == "\\" and text.startswith("\n", i + 1):
                cur.append(" "); i += 1
            elif c == "\\" and i + 1 < len(text):
                cur.append(c); cur.append(text[i + 1]); i += 1
            else:
                cur.append(c)
                if c == '"':
                    q = None
        elif c == "\\" and text.startswith("\n", i + 1):
            cur.append(" "); i += 1
        elif c == "\\" and i + 1 < len(text):
            cur.append(c); cur.append(text[i + 1]); i += 1
        elif c == "$" and text.startswith("$'", i):
            cur.append("$'"); q = "$'"; i += 2
            continue
        elif c in "'\"":
            cur.append(c); q = c
        elif c == "#" and (not cur or cur[-1].isspace()):
            while i < len(text) and text[i] != "\n":
                i += 1
            continue
        elif text.startswith("((", i) or (ar and c == "("):
            # Arithmetic: $(( )) or (( )); `((` with no blank is arithmetic in bash.
            n = 2 if text.startswith("((", i) and not ar else 1
            cur.append(text[i:i + n]); ar += n; i += n
            continue
        elif ar and c == ")":
            cur.append(c); ar -= 1
        elif c == "<" and text.startswith("<<", i) and not text.startswith("<<<", i) and not (cur and cur[-1] == "<") and not ar:
            m = HEREDOC_OP.match(text, i)
            if m:
                nl = text.find("\n", m.end())
                rest = strip_comment(text[m.end():] if nl < 0 else text[m.end():nl])
                shell_fed = SHELL_WORD.search("".join(cur)) or SHELL_WORD.search(rest)
                word, quoted = heredoc_word(m.group("w"))
                pend.append((word, m.group(1) == "-", quoted, bool(shell_fed)))
                cur.append(m.group(0)); i = m.end()
                continue
            cur.append(c)
        elif c in ";&|\n":
            body = None
            if c == "\n" and pend:
                # Every pending body is bounded at its terminator, in order; the
                # first body no line terminates, and everything after it, is left
                # to this loop (scanned as code, as bash reads it to EOF).
                j, spans = i + 1, []
                for word, dash, quoted, shell_fed in pend:
                    e = heredoc_body_end(text, j, word, dash, quoted)
                    if e is None:
                        break
                    spans.append((j, e, shell_fed))
                    j = e + 1
                if spans:
                    body = (spans, j - 1)
                pend = []
            out.append("".join(cur)); sepl.append(sep); cur = []
            nxt = text[i + 1] if i + 1 < len(text) else ""
            if c == "|" and nxt in "|&":
                sep = c + nxt; i += 1
            elif c == "&" and nxt == "&":
                sep = "&&"; i += 1
            else:
                sep = c
            if body is not None:
                spans, skip_to = body
                for b0, b1, fed in spans:
                    # The body lines (the terminator line excluded).
                    lines = text[b0:b1].split("\n")[:-1] if b1 > b0 else []
                    if fed:
                        # Fed to a shell: code, scanned once, bounded at its terminator.
                        sub = segments("\n".join(lines), seps=True)
                        out.extend(sg for _, sg in sub); sepl.extend(sp for sp, _ in sub)
                        continue
                    for bl in lines:
                        sub = segments(bl)
                        out.extend(sub); sepl.extend([BODY] * len(sub))
                i = skip_to  # the terminator line's newline (or the end): a separator
                sep = "\n"
                continue
        else:
            cur.append(c)
        i += 1
    out.append("".join(cur)); sepl.append(sep)
    pairs = [(sp, s) for sp, s in zip(sepl, out) if s.strip()]
    return pairs if seps else [s for _, s in pairs]

def code_segments(text):
    """The segments of TEXT that are shell code: every one but the lines of a DATA
    heredoc body (separator BODY). The positive claims (a retry-helper step calls a
    helper, the helper-command counts, the Trivy DB prefetch) read these, so a
    helper written into a body that `cat` prints proves nothing; the bare-command
    and pipe scans read every segment, data or not."""
    return [s for sp, s in segments(text, seps=True) if sp != BODY]

def code_mask(seg):
    """[bool] per character of SEG: True where it is shell code, i.e. unquoted, or
    inside a $(...) or `...` (also one nested in double quotes); False inside
    single quotes, $'...' (ANSI-C: a backslash escapes the next character) and in
    the literal part of double quotes. The same quote states as segments(), plus
    the command substitutions a double-quoted string can hold."""
    st, mask, i = [["top", 0]], [], 0
    while i < len(seg):
        k, c = st[-1][0], seg[i]
        if k == "aq":
            if c == "\\" and i + 1 < len(seg):
                mask += [False, False]; i += 2; continue
            mask.append(False)
            if c == "'":
                st.pop()
            i += 1
            continue
        if k == "sq":
            mask.append(False)
            if c == "'":
                st.pop()
            i += 1
            continue
        if k == "dq":
            if c == "\\" and i + 1 < len(seg):
                mask += [False, False]; i += 2; continue
            if c == '"':
                st.pop(); mask.append(False)
            elif seg.startswith("$(", i):
                st.append(["cs", 0]); mask += [True, True]; i += 2; continue
            elif c == "`":
                st.append(["bt", 0]); mask.append(True)
            else:
                mask.append(False)
            i += 1
            continue
        # code: top level, $(...) or `...`
        if c == "\\" and i + 1 < len(seg):
            mask += [True, True]; i += 2; continue
        if seg.startswith("$'", i):
            st.append(["aq", 0]); mask += [False, False]; i += 2; continue
        if c == "'":
            st.append(["sq", 0]); mask.append(False)
        elif c == '"':
            st.append(["dq", 0]); mask.append(False)
        elif seg.startswith("$(", i):
            st.append(["cs", 0]); mask += [True, True]; i += 2; continue
        elif c == "`":
            if k == "bt":
                st.pop()
            else:
                st.append(["bt", 0])
            mask.append(True)
        else:
            if k == "cs" and c == "(":
                st[-1][1] += 1
            elif k == "cs" and c == ")":
                if st[-1][1] == 0:
                    st.pop()
                else:
                    st[-1][1] -= 1
            mask.append(True)
        i += 1
    return mask

def helper_at(seg):
    """The first helper at a command position of SEG that is shell code, or None:
    `echo "... (scripts/retry.sh exit $?)"` names a helper inside a string, which
    runs nothing."""
    hs = helpers_at(seg)
    return hs[0][0] if hs else None

def group_close(seg, mask, a, at):
    """The index of the character that closes the $( ` or ( opened at AT (anchor
    A of HELPER_POS), or len(SEG): the end of what a helper started there runs.
    Only shell code (MASK) counts, and the character after every backslash in
    code is skipped: a `)` after an escaped backslash still closes, an escaped
    `)` does not."""
    if a not in ("$(", "(", "`"):
        return len(seg)  # the start of the command, or `{ `: the rest of it
    depth, j = 0, at + (1 if a == "`" else len(a) - 1)
    while j < len(seg):
        if not mask[j]:
            j += 1
            continue
        if seg[j] == "\\":
            j += 2
            continue
        if a == "`":
            if seg[j] == "`":
                return j
        elif seg[j] == "(":
            depth += 1
        elif seg[j] == ")":
            depth -= 1
            if depth == 0:
                return j
        j += 1
    return len(seg)

def helpers_at(seg):
    """[(match, close)] per helper at a command position of SEG that is shell code;
    the helper runs what lies between its match and CLOSE (group_close)."""
    mask = code_mask(seg)
    return [(m, group_close(seg, mask, m.group("a"), m.start("a")))
            for m in HELPER_POS.finditer(seg) if mask[m.start("hp")]]

ASSIGN = re.compile(r"\s*[A-Za-z_][A-Za-z0-9_]*=")
# One wrapper word (WRAP without its assignment alternative).
WRAP_ITEM = re.compile(r"\s*(?:!|if|then|else|elif|do|while|until"
        r"|sudo(?:\s+-\S+)*|exec|nice|nohup|time|command(?!\s+-[vV])|env(?:\s+-\S+)*|timeout(?:\s+-\S+)*\s+\S+|xargs(?:\s+-\S+)*"
        r"|stdbuf(?:\s+(?:-[ioe]\s*[^\s;&|]+|--(?:input|output|error)=[^\s;&|]+))*)\s+")

def word_end(s, i):
    """The index just past the shell word starting at I: quotes ('...', "...",
    $'...'), $( ), ${ }, backticks and the parentheses inside $( ) are followed to
    their close, so `T="$(x ")")"` is one word."""
    st = []
    while i < len(s):
        c, k = s[i], (st[-1] if st else None)
        if k == "sq":
            if c == "'":
                st.pop()
        elif k == "aq":
            if c == "\\":
                i += 1
            elif c == "'":
                st.pop()
        elif k == "dq":
            if c == "\\":
                i += 1
            elif c == '"':
                st.pop()
            elif s.startswith("$(", i) or s.startswith("${", i):
                st.append("cs" if s[i + 1] == "(" else "br"); i += 1
            elif c == "`":
                st.append("bt")
        else:
            if c == "\\":
                i += 1
            elif k is None and (c.isspace() or c in ";&|<>()"):
                return i
            elif s.startswith("$'", i):
                st.append("aq"); i += 1
            elif c == "'":
                st.append("sq")
            elif c == '"':
                st.append("dq")
            elif s.startswith("$(", i) or s.startswith("${", i):
                st.append("cs" if s[i + 1] == "(" else "br"); i += 1
            elif c == "`":
                if k == "bt":
                    st.pop()
                else:
                    st.append("bt")
            elif c == "(" and k == "cs":
                st.append("cs")
            elif c == ")" and k == "cs":
                st.pop()
            elif c == "}" and k == "br":
                st.pop()
        i += 1
    return len(s)

def wrap_end(seg, p):
    """The strict model's command word position at or after P: past assignments
    (each value read by word_end, not by a regex that stops at a nested quote)
    and the wrapper words of WRAP."""
    while True:
        m = ASSIGN.match(seg, p)
        if m:
            e = word_end(seg, m.end())
            if e < len(seg) and seg[e].isspace():
                p = e
                continue
            return e
        m = WRAP_ITEM.match(seg, p)
        if m:
            p = m.end()
            continue
        return re.compile(r"\s*").match(seg, p).end()

def cmd_starts(seg):
    """Command positions of SEG for the STRICT model (g): its start, and each
    CMD_START match that is shell code."""
    mask = code_mask(seg)
    return [0] + [m.end() for m in CMD_START.finditer(seg) if mask[m.start()]]

def piped_helpers(text):
    """Commands of TEXT that start with a helper and are fed by a pipe."""
    return [s.strip() for sp, s in segments(text, seps=True)
            if sp in ("|", "|&") and (lambda m: m and m.start() == 0)(helper_at(s))]

def is_message(rest):
    return re.match(r"(echo|printf)(\s|$)", rest) and "$(" not in rest and "`" not in rest

def bare_net(text, pats, strict=False):
    """[(label, command)] for each network command in TEXT not run by a helper.
    strict: the tool must sit at a command position (scripts, g); else anywhere
    after a non-word character (workflows d, Makefile e)."""
    found = []
    for seg in segments(text):
        rest = seg[LEAD.match(seg).end():]
        if is_message(rest):
            continue
        hs = helpers_at(seg)
        if strict:
            starts = cmd_starts(seg)
            hits = []
            for p0 in starts:
                p = wrap_end(seg, p0)
                for label, rx in pats:
                    m = rx.match(seg, p)
                    if m:
                        hits.append((label, m))
        else:
            hits = [(label, m) for label, rx in pats for m in rx.finditer(seg)]
        for label, m in hits:
            if label == "curl" and curl_retries(seg):
                continue
            # Run by a helper only inside what that helper runs: after it, and before
            # the end of its own $( ), backtick or ( ) when it was started there.
            if any(hm.start() < m.start() < hc for hm, hc in hs):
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

def key_indent(head):
    """The column of a step's keys: after its dash and ALL the spaces that follow."""
    m = re.match(r"^\s*-\s+", head)
    return len(m.group(0)) if m else indent(head)

KEY = re.compile(r"""^(["']?)([A-Za-z_][A-Za-z0-9_-]*)(["']?)\s*:(\s|$)""")

def step_keys(body):
    """[(name, quoted)] of the step's own keys (at its key indent)."""
    ki, keys = key_indent(body[0]), []
    for n, l in enumerate(body):
        if n == 0:
            t = l[ki:]
        elif is_code(l) and indent(l) == ki:
            t = l[ki:]
        else:
            continue
        m = KEY.match(t)
        if m:
            keys.append((m.group(2), bool(m.group(1) or m.group(3))))
    return keys

def quoted_scalar(v):
    """(value, rest, problem) of the one-line YAML quoted scalar opening V. A
    single-quoted one is decoded ('' is a quote). A double-quoted one holding a
    backslash is refused: YAML decodes its escapes (\\t is a TAB, \\n a newline),
    which this gate does not model, so it could hide a command. rest is the text
    after the closing quote; None for the value when it does not close here."""
    q, j, out = v[0], 1, []
    while j < len(v):
        c = v[j]
        if q == "'" and c == "'":
            if v[j + 1:j + 2] == "'":
                out.append("'"); j += 2; continue
            return "".join(out), v[j + 1:], None
        if q == '"' and c == "\\":
            return None, "", "a double-quoted run: scalar with a backslash escape, which this gate does not decode: use a block scalar (run: |)"
        if q == '"' and c == '"':
            return "".join(out), v[j + 1:], None
        out.append(c); j += 1
    return None, "", None

def run_script(body):
    """(script, problem) of a step body's `run:` key (block, plain or quoted
    scalar; `run :` too): script None when there is no run: key. A block scalar
    is de-indented by its first line's indent, as YAML does; a folded one (`>`) is
    still scanned line by line, not folded into one line: that errs toward
    flagging (each line is its own command, so a helper on one line covers
    nothing on the next). A plain scalar continued on deeper-indented lines is
    folded as YAML does (lines joined by a space); a QUOTED scalar continued over
    several lines is refused (problem set): its escapes and folding are not
    modelled here, so it could hide a command; so is a one-line double-quoted
    scalar holding a backslash (quoted_scalar). A ` # comment` after the closing
    quote is dropped; any other text after it is refused."""
    key_ind = key_indent(body[0])
    for k, l in enumerate(body):
        m = re.match(r"^(\s*)(-\s+)?run\s*:(?:\s+(.*))?$", l)
        if not m:
            continue
        ind = len(m.group(1)) + (len(m.group(2)) if m.group(2) else 0)
        if ind != key_ind:
            continue
        val = m.group(3) or ""
        more = []
        for l2 in body[k + 1:]:
            if l2.strip() and indent(l2) <= ind:
                break
            more.append(l2)
        if re.match(r"^[|>][-+0-9]*\s*(#.*)?$", val):
            first = next((x for x in more if x.strip()), "")
            cut = indent(first)
            return "\n".join(x[min(cut, indent(x)):] for x in more), None
        v = val.strip()
        cont = [x.strip() for x in more if x.strip()]
        if v[:1] in ("'", '"'):
            multi = "a quoted run: scalar continued over several lines, which this gate does not read: use a block scalar (run: |)"
            if cont:
                return v, multi
            sv, rest, prob = quoted_scalar(v)
            if prob:
                return v, prob
            if sv is None:
                return v, multi
            if rest.strip() and not re.match(r"^\s+#", rest):
                return v, "text after a quoted run: scalar's closing quote, which this gate does not read: use a block scalar (run: |)"
            return sv, None
        if re.match(r"^#", v):
            v = ""
        return " ".join([v] + cont).strip(), None
    return None, None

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
            text = "\n".join(code)
            where = f"{path}:{start}"
            n_steps += 1
            keys = step_keys(body)
            keyed = any(k in ("run", "uses") and not q for k, q in keys)
            if re.match(r"^\s*-\s*\{", body[0]):
                bad.append(f"{where}: a flow-mapping step ('- {{...}}') this gate cannot parse: write it in block style")
            elif any(k in ("run", "uses") and q for k, q in keys):
                bad.append(f"{where}: a quoted run/uses key this gate does not read: unquote it")
            elif not keyed:
                bad.append(f"{where}: a step with no run: or uses: key at its key indent (this gate counts every list item as a step)")
            if keyed:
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
                        rs, _ = run_script(body)
                        if rs is not None and any(helper_at(sg) for sg in code_segments(rs)):
                            n_helper_ok += 1
                        else:
                            bad.append(f"{where}: marked retry-helper but calls none of scripts/{{{','.join(HELPERS)}}}.sh")
            script, problem = run_script(body)
            if problem:
                bad.append(f"{where}: {problem}")
            if script is not None:
                n_runs += 1
                n_net_ok += sum(1 for s in code_segments(script) if helper_at(s))
                for cmd in piped_helpers(script):
                    bad.append(f"{where}: a pipe feeds a helper (attempt 1 consumes stdin; a retry reads EOF): {cmd[:120]}")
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
            # The prefetch: a helper (shell code, not a string) whose own command
            # carries --download-db-only.
            if script is not None and any((lambda h: h and "--download-db-only" in sg[h.end():])(helper_at(sg))
                                          for sg in code_segments(script)):
                prefetched = True
    for n, l in enumerate(lines, 1):
        if STEPS_ANY.match(l) and n not in parsed_keys:
            bad.append(f"{path}:{n}: a 'steps' key this gate cannot parse (quoted, anchored, aliased or flow style): '{l.strip()}'")
    if n_file_steps == 0 and any(re.match(r"^\s*runs-on:", l) for l in lines):
        bad.append(f"{path}: has a runs-on: job but zero parsed steps")

# Makefile: fold continuations, drop comment lines, the same model for D push|pull.
with open(mk_path, encoding="utf-8") as fh:
    raw = fh.read().split("\n")
logical, buf, start, define, in_def = [], "", 0, None, {}
for n, l in enumerate(raw, 1):
    if not buf:
        start = n
        m = re.match(r"^define\s+([A-Za-z0-9_.-]+)", l)
        if m:
            define = m.group(1)
        elif re.match(r"^endef\b", l):
            define = None
    if l.endswith("\\"):
        buf += l[:-1] + " "
        continue
    logical.append((start, buf + l, define))
    buf = ""
n_recipe, n_mk_net, n_mk_ok, n_mk_exempt = 0, 0, 0, 0
for start, l, define in logical:
    if not l.startswith("\t"):
        continue
    body = l.lstrip("\t").lstrip("@+- ")
    if body.startswith("#") or not body.strip():
        continue
    n_recipe += 1
    for label, cmd in bare_net(body, [(D + " push/pull", MK_NET)]):
        if define in MK_PULL_EXEMPT_DEFINES and re.search(r"\bpull\b", cmd) and not re.search(P, cmd):
            n_mk_exempt += 1
            continue
        n_mk_net += 1
        bad.append(f"{mk_path}:{start}: '{D} push/pull' at a command position; run it through scripts/docker-push-retry.sh or docker-pull-retry.sh: {cmd[:120]}")
    for cmd in piped_helpers(body):
        bad.append(f"{mk_path}:{start}: a pipe feeds a helper (attempt 1 consumes stdin; a retry reads EOF): {cmd[:120]}")
    if any(helper_at(sg) for sg in code_segments(body)):
        n_mk_ok += 1

# Scripts (g): every scripts/*.sh but the helpers and the *-test.sh harnesses.
all_sc = sorted(f for f in os.listdir(sc_dir) if f.endswith(".sh"))
scanned = [f for f in all_sc if not f.endswith("-test.sh") and f[:-3] not in SCRIPT_EXEMPT]
n_sc_bare, n_sc_lines = 0, 0
for f in scanned:
    with open(os.path.join(sc_dir, f), encoding="utf-8") as fh:
        text = fh.read()
    # The denominator is LINES, not files: an emptied script must not count.
    n_sc_lines += sum(1 for l in text.split("\n") if is_code(l))
    for label, cmd in bare_net(text, WF_PATS, strict=True):
        n_sc_bare += 1
        bad.append(f"{os.path.join(sc_dir, f)}: '{label}' at a command position, not run by a helper: {cmd[:120]}")
    for cmd in piped_helpers(text):
        bad.append(f"{os.path.join(sc_dir, f)}: a pipe feeds a helper (attempt 1 consumes stdin; a retry reads EOF): {cmd[:120]}")

if not wf_paths:
    print("check-net-retry: FAIL: no workflow files to check (fail closed)"); sys.exit(1)
if n_steps == 0:
    print(f"check-net-retry: FAIL: 0 run/uses steps in {len(wf_paths)} workflow file(s) (fail closed)"); sys.exit(1)
if n_recipe == 0:
    print(f"check-net-retry: FAIL: 0 recipe lines in {mk_path} (fail closed)"); sys.exit(1)
if not scanned:
    print(f"check-net-retry: FAIL: 0 scripts to scan in {sc_dir} ({len(all_sc)} *.sh, all helpers or *-test.sh) (fail closed)"); sys.exit(1)
if n_sc_lines == 0:
    print(f"check-net-retry: FAIL: 0 non-comment lines in the {len(scanned)} script(s) to scan in {sc_dir} (fail closed)"); sys.exit(1)
summary = (f"steps marked {n_marked} of {n_steps} in {len(wf_paths)} file(s) "
           f"({', '.join(f'{k}={v}' for k, v in sorted(classes.items()))}); "
           f"retry-helper calls verified {n_helper_ok} of {n_helper}; "
           f"trivy-action steps with skip-setup-trivy + install {n_trivy_ok} of {n_trivy}; "
           f"backstop: {n_runs} run: scripts, {n_net_ok} helper command(s), {n_net_bare} bare network command(s); "
           f"Makefile recipe lines calling a helper {n_mk_ok}, bare push/pull {n_mk_net}, exempt run-image pull {n_mk_exempt} (in {n_recipe} recipe lines); "
           f"scripts scanned {len(scanned)} of {len(all_sc)} ({', '.join(sorted(x + '.sh' for x in SCRIPT_EXEMPT))} and *-test.sh exempt), bare {n_sc_bare}, in {n_sc_lines} non-comment line(s)")
if bad:
    for b in bad:
        print("  " + b)
    print(f"check-net-retry: FAIL: {len(bad)} problem(s) above; {summary}")
    sys.exit(1)
print(f"check-net-retry: PASS: {summary}")
PY
