# Credentials in run-* containers

Defaults, `TRUST_CONTAINER` and what it exposes:
[README](../README.md#identity-and-credentials).

## GPG key file (host without a gpg-agent)

Setting the file is the opt-in; no `TRUST_CONTAINER` needed. Signing turns on only if a
test signature succeeds.

```bash
rm -f ~/gpg-secret.key   # umask protects only a NEW file
(umask 077; gpg --export-secret-keys --armor KEYID > ~/gpg-secret.key)
(read -rs GPG_PASSPHRASE && export GPG_PASSPHRASE GPG_SECRET_KEY_FILE=~/gpg-secret.key && make run-go)   # type the passphrase (not echoed)
```

Keep the file outside the repository and delete it when you stop using it. Trust:
`gpg --export-ownertrust > ~/gpg-ownertrust.txt`, then `export GPG_OWNERTRUST_FILE=~/gpg-ownertrust.txt`.

## Signing

- **Forwarded gpg-agent** (`TRUST_CONTAINER=1`): if the passphrase is not cached, your
  host's pinentry prompts at container start (60 s limit); if the test signature fails,
  commits stay unsigned. `GPG_SIGNING_KEY= make run-go
  TRUST_CONTAINER=1` forwards SSH without signing.
- **`SIGN_COMMITS=1`**: applies only when no gpg-agent is forwarded, no GPG key file is
  set, and SSH uses the throwaway key (no forwarded agent holding keys, no mounted
  `~/.ssh` key), and needs a real git identity. Add the printed public key on GitHub under
  Settings > SSH and GPG keys as a **Signing Key**, never as an authentication key; until
  then commits show as Unverified. Every start (including `docker restart`) makes a new key.

## Passwords

Accounts are locked; passwordless `sudo` works. To set passwords for one run:

```bash
(read -rs USER_PWD && read -rs ROOT_PWD && export USER_PWD ROOT_PWD && make run-base)   # type both passwords (not echoed)
```

A `docker commit` of that container captures the password hash.

## Bare `docker run`

Without the private tmpfs `make run-*` mounts, only your git name and email
(`-e GIT_USER_NAME -e GIT_USER_EMAIL`) are applied. If you offered more (a key, an agent,
a secret, signing), the container prints the `--tmpfs` flag to add.

## Leftover secret directory

If `make run-*` is killed hard (SIGKILL, OOM, power loss), its `docker-ubuntu.*` directory
in `$XDG_RUNTIME_DIR` (or `/dev/shm`) stays until you delete it or reboot.
