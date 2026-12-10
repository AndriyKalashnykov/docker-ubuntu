#!/bin/bash
#
# Runtime identity + credential setup, run by scripts/entry.sh at container start
# as a CHILD process (no umask/variable leaks into the user's shell). Every image
# inherits it from base. Nothing here is baked into an image: inputs are runtime
# env (identity only) and read-only mounts (keys, secret files); everything it
# writes goes to /dev/shm/docker-ubuntu (tmpfs, 0700), which `docker commit` does
# not capture. ONE exception: a runtime password is stored by chpasswd as a hash in
# /etc/shadow, i.e. in the container's writable layer, so `docker commit` of a
# container started with a password file DOES capture that hash (scripts/
# check-public-image.sh refuses an image whose accounts are not locked).
# Messages go to stderr; it never prints a secret or a key's UID. One exception,
# on request: SIGN_COMMITS=1 prints the throwaway SSH public key (its comment is
# the git email) so the operator can register it as a GitHub signing key.
#
# Inputs (all optional; a bare `docker run` gets the placeholder identity, a
# throwaway SSH key, no PAT and no signing). `make run-*` provides the agent
# sockets, ~/.ssh keys and the gh token only with TRUST_CONTAINER=1:
#   GIT_USER_NAME, GIT_USER_EMAIL  git identity (env; not secret)
#   GITHUB_USER                    login for the GitHub PAT (env; not secret)
#   SSH_AUTH_SOCK=/run/host-ssh-agent.sock       the host's ssh-agent (forwarded socket)
#   /run/host-gpg-agent.sock + /run/host-gpg/public.key + GPG_SIGNING_KEY
#                                  the host's gpg-agent (forwarded) + the public key
#   FALLBACK when no agent is forwarded:
#   /run/host-ssh/id_{ed25519,rsa,ecdsa}[.pub]   operator SSH keys (ro mount)
#   /run/secrets/github_pat        GitHub PAT (ro file mount, never an env var)
#   /run/host-gpg/secret.key, /run/host-gpg/ownertrust.txt   GPG key (ro mount)
#   /run/secrets/gpg_passphrase    GPG passphrase (ro file mount)
#   /run/secrets/user_password     login password for the image user (ro file mount)
#   /run/secrets/root_password     root password (ro file mount)
#   Without a password file the account stays locked (the images set none).
#   SIGN_COMMITS=1                 sign commits with this container's throwaway SSH
#                                  key (only when nothing is forwarded or mounted and
#                                  a real identity is set); prints its public key

set -uo pipefail
umask 077

RT=/dev/shm/docker-ubuntu
SSH_SRC=/run/host-ssh
GPG_SRC=/run/host-gpg
PAT_FILE=/run/secrets/github_pat
GPG_PASS_FILE=/run/secrets/gpg_passphrase
export GNUPGHOME="$RT/gnupg"
GITCFG="$RT/gitconfig"

# /dev/shm is private to the container unless it runs with --ipc=host/shareable
# (or shares a k8s pod): then another container or host user could own or
# pre-create this path. Refuse anything but a real directory we own, so nothing
# (keys, the credential helper) is written into a place someone else controls.
RUNTIME_INCLUDE="$HOME/.gitconfig.d/runtime"
rm -f "$RUNTIME_INCLUDE"   # nothing from the tmpfs is read until RT is verified below
if [ -L "$RT" ] || { [ -e "$RT" ] && [ ! -O "$RT" ]; }; then
    echo "setup-credentials: $RT exists and is not ours (a symlink, or /dev/shm is shared, e.g. --ipc=host); no identity or credentials set up." >&2
    exit 0
fi
{ [ -d "$RT" ] || mkdir -m 700 "$RT"; } && mkdir -p "$RT/ssh" "$GNUPGHOME"
chmod 700 "$RT" "$RT/ssh" "$GNUPGHOME"
rm -f "$GITCFG"
: > "$GITCFG" && chmod 600 "$GITCFG"
# RT and GITCFG are verified ours: only now let ~/.gitconfig read the runtime config
# (everything below, e.g. the signing step, reads the identity set into it).
if [ -O "$RT" ] && [ ! -L "$RT" ] && [ ! -L "$GITCFG" ] && [ -O "$GITCFG" ]; then
    mkdir -p "$(dirname "$RUNTIME_INCLUDE")"
    printf '[include]\n\tpath = %s\n' "$GITCFG" > "$RUNTIME_INCLUDE"
fi
gitset() { git config --file "$GITCFG" "$@"; }

# --- passwords: from secret files only, via chpasswd on stdin (never argv) -----
setpw() {   # setpw ACCOUNT FILE
    [ -f "$2" ] && [ -r "$2" ] && [ -s "$2" ] || return 0
    if [ -z "$(head -n1 "$2" | tr -d '\r\n')" ]; then
        echo "setup-credentials: the password for $1 is empty; not set." >&2
        return 0
    fi
    if { printf '%s:' "$1"; head -n1 "$2" | tr -d '\r\n'; printf '\n'; } | sudo -n chpasswd 2>/dev/null; then
        echo "setup-credentials: password set for $1." >&2
    else
        echo "setup-credentials: could not set the password for $1 (needs passwordless sudo)." >&2
    fi
}
setpw "$(id -un)" /run/secrets/user_password
setpw root /run/secrets/root_password

# --- git identity (placeholder in the image's ~/.gitconfig otherwise) ---------
[ -n "${GIT_USER_NAME:-}" ] && gitset user.name "$GIT_USER_NAME"
[ -n "${GIT_USER_EMAIL:-}" ] && gitset user.email "$GIT_USER_EMAIL"

# --- SSH: the host's forwarded agent, else mounted keys, else a throwaway key --
agent=0
if [ "${SSH_AUTH_SOCK:-}" = /run/host-ssh-agent.sock ] && ssh-add -l >/dev/null 2>&1; then
    agent=1   # rc 0: the forwarded agent is reachable and holds keys
fi
mounted=0
for name in id_ed25519 id_rsa id_ecdsa; do
    [ -f "$SSH_SRC/$name" ] && [ -s "$SSH_SRC/$name" ] || continue
    if ! install -m 600 "$SSH_SRC/$name" "$RT/ssh/$name" 2>/dev/null; then
        echo "setup-credentials: cannot read the mounted $name (host uid differs from the image user's?); skipped." >&2
        continue
    fi
    [ -f "$SSH_SRC/$name.pub" ] && install -m 644 "$SSH_SRC/$name.pub" "$RT/ssh/$name.pub" 2>/dev/null
    mounted=1
done
# throwaway=1: SSH uses a key generated in this container (reused if this script
# runs again in the same container; make run-* uses --rm, so each run makes a new one).
throwaway=0
if [ "$agent" -eq 0 ] && [ "$mounted" -eq 0 ]; then
    [ -s "$RT/ssh/id_ed25519" ] \
        || ssh-keygen -q -t ed25519 -N '' -C "${GIT_USER_EMAIL:-user@test.com}" -f "$RT/ssh/id_ed25519" </dev/null
    [ -s "$RT/ssh/id_ed25519" ] && [ -s "$RT/ssh/id_ed25519.pub" ] && throwaway=1
fi

# --- GitHub PAT: a credential helper that reads the mounted file on demand ----
pat=0
if [ -f "$PAT_FILE" ] && [ -r "$PAT_FILE" ] && [ -s "$PAT_FILE" ]; then
    if [ -n "${GITHUB_USER:-}" ] && ! [[ "$GITHUB_USER" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]]; then
        echo "setup-credentials: GITHUB_USER is not a valid GitHub login; git will not use the PAT." >&2
    elif [ -n "${GITHUB_USER:-}" ]; then
        gitset credential.https://github.com.helper \
            "!f() { test \"\$1\" = get || exit 0; echo username=$GITHUB_USER; printf 'password=%s\\n' \"\$(cat $PAT_FILE)\"; }; f"
        pat=1
    else
        echo "setup-credentials: $PAT_FILE is mounted but GITHUB_USER is unset; git will not use the PAT." >&2
    fi
fi

# --- HTTPS -> SSH for github.com only with the operator's key (agent or mount) and
# no PAT (a throwaway key is unknown to GitHub; with a PAT, HTTPS is the working path).
if { [ "$agent" -eq 1 ] || [ "$mounted" -eq 1 ]; } && [ "$pat" -eq 0 ]; then
    gitset url.git@github.com:.insteadOf https://github.com/
fi

# --- GPG signing via the host's forwarded gpg-agent (private key stays on the host)
if [ -S /run/host-gpg-agent.sock ] && [ -s "$GPG_SRC/public.key" ] && [ -n "${GPG_SIGNING_KEY:-}" ]; then
    # Never start a local agent; use the forwarded one through the homedir socket.
    printf 'no-autostart\n' > "$GNUPGHOME/gpg.conf"
    ln -sfn /run/host-gpg-agent.sock "$GNUPGHOME/S.gpg-agent"
    gpg --batch --quiet --import "$GPG_SRC/public.key" >/dev/null 2>&1
    sfpr="$(gpg --batch --with-colons --list-keys -- "$GPG_SIGNING_KEY" 2>/dev/null | awk -F: '$1=="fpr"{print $10; exit}' || true)"
    # Trust our own public key, so verifying the commits we sign is not "not certified".
    [ -n "$sfpr" ] && printf '%s:6:\n' "$sfpr" | gpg --batch --quiet --import-ownertrust >/dev/null 2>&1
    # A real TEST SIGNATURE, not just "the agent answers": with an uncached passphrase
    # and no usable pinentry on the host, every commit would otherwise fail. No
    # --pinentry-mode error here: the restricted (extra) socket refuses it.
    if [ -n "$sfpr" ] && timeout 60 gpg --batch --local-user "$sfpr" --clearsign </dev/null >/dev/null 2>&1; then
        gitset user.signingkey "$sfpr"
        gitset commit.gpgsign true
        echo "setup-credentials: git commit signing enabled through the host's gpg-agent (key ...${sfpr: -16})." >&2
    else
        echo "setup-credentials: a test signature through the host's gpg-agent failed (key not found, passphrase not cached or no pinentry on the host); signing stays off. Enable later with: git config --file $GITCFG commit.gpgsign true" >&2
    fi
# --- FALLBACK: a mounted secret key: import, preset the passphrase, test-sign --
elif [ -f "$GPG_SRC/secret.key" ] && [ -s "$GPG_SRC/secret.key" ]; then
    printf 'allow-preset-passphrase\n' > "$GNUPGHOME/gpg-agent.conf"
    gpgconf --kill gpg-agent >/dev/null 2>&1
    fpr="$(gpg --batch --with-colons --import-options show-only --import "$GPG_SRC/secret.key" 2>/dev/null \
            | awk -F: '$1=="fpr"{print $10; exit}')"
    if [ -z "$fpr" ]; then
        echo "setup-credentials: $GPG_SRC/secret.key holds no readable key; signing stays off." >&2
    else
        gpg --batch --list-secret-keys "$fpr" >/dev/null 2>&1 \
            || gpg --batch --quiet --import "$GPG_SRC/secret.key" >/dev/null 2>&1
        [ -f "$GPG_SRC/ownertrust.txt" ] && [ -s "$GPG_SRC/ownertrust.txt" ] && gpg --batch --quiet --import-ownertrust "$GPG_SRC/ownertrust.txt" >/dev/null 2>&1
        if [ -f "$GPG_PASS_FILE" ] && [ -r "$GPG_PASS_FILE" ] && [ -s "$GPG_PASS_FILE" ]; then
            gpg-connect-agent /bye >/dev/null 2>&1
            gpg --batch --with-colons --with-keygrip --list-secret-keys "$fpr" 2>/dev/null \
                | awk -F: '$1=="grp"{print $10}' | while read -r grip; do
                    # stdin, never -P: the passphrase must not appear in argv.
                    /usr/lib/gnupg/gpg-preset-passphrase --preset "$grip" < "$GPG_PASS_FILE" >/dev/null 2>&1
                done
        fi
        # --pinentry-mode error: fail instead of prompting, exactly like a git
        # commit from an IDE or `docker exec` without a TTY would.
        if gpg --batch --pinentry-mode error --local-user "$fpr" --clearsign </dev/null >/dev/null 2>&1; then
            gitset user.signingkey "$fpr"
            gitset commit.gpgsign true
            echo "setup-credentials: git commit signing enabled (key ...${fpr: -16})." >&2
        else
            echo "setup-credentials: GPG key imported but a test signature failed (wrong or missing passphrase file); signing stays off." >&2
        fi
    fi
# --- SIGN_COMMITS=1: SSH-sign with the throwaway key. Only when no GPG source was
# offered above (never a fallback after a forwarded or mounted attempt), so it can
# never touch a host agent. No gpg-agent, no expiry: the key lives as long as the
# container. Registered on GitHub as a SIGNING key it grants no repository access.
elif [ "${SIGN_COMMITS:-}" = 1 ]; then
    name="$(git config --get user.name 2>/dev/null || true)"
    email="$(git config --get user.email 2>/dev/null || true)"
    if [ -e /run/host-gpg-agent.sock ]; then
        echo "setup-credentials: SIGN_COMMITS=1 is ignored while a host gpg-agent is forwarded (TRUST_CONTAINER=1); signing stays off." >&2
    elif [ "$throwaway" -ne 1 ]; then
        echo "setup-credentials: SIGN_COMMITS=1 signs only with a throwaway key, but your own SSH keys are forwarded or mounted; signing stays off." >&2
    elif [ -z "$name" ] || [ -z "$email" ] || [ "$email" = user@test.com ] \
         || ! [[ "$email" =~ ^[^\<\>@[:space:]]+@[^\<\>[:space:]]+$ ]] || [[ "$name" == *[\<\>]* ]]; then
        echo "setup-credentials: SIGN_COMMITS=1 needs a real git identity (GIT_USER_NAME and GIT_USER_EMAIL; make run-* passes yours); signing stays off." >&2
    else
        pub="$RT/ssh/id_ed25519.pub"
        printf '%s %s\n' "$email" "$(cat "$pub")" > "$RT/ssh/allowed_signers"
        if printf 'docker-ubuntu signing test\n' | ssh-keygen -Y sign -q -n git -f "$RT/ssh/id_ed25519" >/dev/null 2>&1; then
            gitset gpg.format ssh
            gitset user.signingkey "$pub"
            gitset gpg.ssh.allowedSignersFile "$RT/ssh/allowed_signers"
            gitset commit.gpgsign true
            fp="$(ssh-keygen -lf "$pub" 2>/dev/null | awk '{print $2}' || true)"
            {
                echo "setup-credentials: commits are signed with this container's throwaway SSH key ($fp)."
                echo "  GitHub shows them as Verified only if you add this key as a SIGNING key"
                echo "  (Settings > SSH and GPG keys > New SSH key > Key type: Signing Key; it grants no"
                echo "  repository access). Do not add it as an authentication key. Public key:"
                cat "$pub"
            } >&2
        else
            echo "setup-credentials: a test signature with the throwaway SSH key failed; signing stays off." >&2
        fi
    fi
fi

chmod 600 "$GITCFG" 2>/dev/null
exit 0
