# Plan: One-command automated install via an encrypted bundle

Status: **Proposal / Draft.** Two open questions (Q1, Q2) below must be
decided before implementation. Target repo: `asksven/steward` (this repo).
Executor: implement exactly as written; do not change the deployment model.
Follow the repo conventions in `.github/copilot-instructions.md`.

---

## 1. Problem

Bringing a new node into the fleet is currently a multi-step, host-side
provisioning job. The operator must, by hand:

1. `git clone` the steward repo into `STEWARD_DATA_DIR/stacks/steward`
2. write `.env` (`CONTROL_REPO_URL`, `GITOPS_NODE_NAME`, `STEWARD_DATA_DIR`,
   `STEWARD_UID`, `STEWARD_GID`, optional `METRICS_PORT`)
3. generate a dedicated SSH deploy key and register it on every git host and
   every repo steward will clone
4. write `credentials.yml` (multi-host) and/or the Docker-secret mounts
5. write `docker-compose.override.yml` with the secret file mounts
6. `docker compose up -d`
7. run `scripts/doctor.sh` to validate

Steps 2, 4, 5, 6 are mechanical and identical in shape every time. The keys
(step 3) are the only per-node secret material. This feature collapses steps
2-7 into one command by shipping a pre-seeded, password-protected bundle that
carries the keys plus the install/check script.

## 2. Goal / non-goals

Goal: **one command** provisions a fresh node or audits an existing one.

- `install.sh <bundle-file>` -> prompt for bundle password -> provision + start + validate.
- `install.sh --check` -> validate an existing installation (wrap `scripts/doctor.sh`).
- `install.sh <bundle-file> --check` -> prove a bundle's assets are sound and reachable without installing.

Non-goals (out of scope for this feature):

- Key *registration* on git platforms is **not** automated unless Q2 is
  answered "yes" (that requires git-host API tokens at build time and is a
  separate sub-feature).
- Docker + Compose + sudo installation on a bare node (current prerequisites
  already require Docker v2 present). Confirmed unless Q1 is answered "yes,"
  in which case a greenfield path is added.
- Any change to steward's runtime behavior or its reconcile/deploy model.

## 3. Chosen approach

Two companion shell scripts in this repo plus a bundle format, all in the
existing `scripts/` convention (`doctor.sh` is the model).

### 3.1 The bundle

Built **per node** (dedicated per-node deploy key, `GITOPS_NODE_NAME` baked
in). Layout inside the (unpacked) bundle:

```
steward-bundle-<node>/
  manifest.json            # schema_version, node, created_at, git_hosts, format
  install.sh               # this feature's installer (also usable as check)
  config.env               # CONTROL_REPO_URL, GITOPS_NODE_NAME, STEWARD_DATA_DIR,
                           # STEWARD_UID, STEWARD_GID, CONTROL_REPO_BRANCH, METRICS_PORT
  credentials.yml          # multi-host mapping (optional, single-key setups omit)
  keys/
    id_ed25519             # deploy key private, 0600
    id_ed25519.pub
    github_key             # only when multi-host; mirrors credentials.yml
    gitlab_key
  hosts/
    known_hosts            # ssh-keyscan output for every git host named in manifests
```

The whole directory is encrypted into a single archive with a password.

### 3.2 Encryption format + password

- **Strong (default): `.7z` with AES-256** (`7z a -t7z -p -mhe=on`).
  `-mhe=on` encrypts the archive *header* too (does not leak filenames).
- **Compatibility fallback: `.zip`** (`7z a -tzip -p`). Plain ZIP via Python
  stdlib `zipfile` only supports the weak ZipCrypto cipher, so a strong ZIP is
  not available without a third-party module. Proposed policy: `.7z` is always
  available and preferred; `.zip` exists only for environments that cannot
  install `7z`. Q2 decides whether that weak fallback is acceptable or whether
  every format must be strong.
- Builder requires the `7z` binary (`p7zip-full` / 7-Zip) on the operator
  machine. The installer discovers `7z`; if absent on the node it offers to
  `apt-get install -y p7zip-full` (requires sudo; Q1 governs whether a
  sudo-free path is required).
- **Password is never stored.** Entered interactively (prompt) or via the
  `STEWARD_BUNDLE_PASS` env var for non-interactive installs. The bundle and
  its password ship over separate channels.

### 3.3 Builder (`scripts/build_bundle.sh`) - runs ONCE on the control/operator machine

1. Assert the operator's own steward credentials already work here (the
   control-machine `git ls-remote` check from `doctor.sh`).
2. Read node-scoped inputs (cli args/env): `GITOPS_NODE_NAME`, `STEWARD_DATA_DIR`,
   UID/GID, control repo URL, git hosts.
3. Use the node's dedicated private key (paths passed in) and the operator's
   `known_hosts`; collect into the bundle layout above.
4. `7z a` the directory with a fresh password; print the `manifest.json`
   summary and instruction to ship password out-of-band.

Scope (Q2): building may either package **already-registered** keys (default)
or additionally **generate + register** a fresh node key against the git hosts
via GitHub/GitLab API tokens if the operator opts in.

### 3.4 Installer (`scripts/install.sh`) - runs ONCE per node

Modes:

- **install (default):** decrypt -> place files under `STEWARD_DATA_DIR/stacks/steward`
  (clone the steward repo there if absent) -> write `.env`, `credentials.yml`,
  `docker-compose.override.yml`, the SSH `known_hosts` -> `docker compose up -d`
  -> run `doctor.sh`, exit non-zero on any FAIL. Idempotent: safe to re-run;
  an existing live install is re-checked and updated (keys/config refresh)
  rather than duplicated.
- **`--check`:** no decryption requirement; run `doctor.sh` against the live
  deployment and print the pass/warn/fail summary. This is the "check an
  existing installation" path.
- **`<bundle> --check`:** decrypt the bundle but do not patch the node; prove
  the assets exist, are well-formed, and `git ls-remote` the control repo
  through the bundle's key to confirm it is authorized. Non-destructive.

## 4. Files to add

```
scripts/build_bundle.sh   # new, executable, bash
scripts/install.sh        # new, executable, bash (model on scripts/doctor.sh)
PLAN_auto_install_bundle.md  # this document
README.md                 # add "Automated install via bundle" section under Quick start
tests/?                   # shellcheck gate only (repo has no bash unit-test harness)
```

No change to `steward.py`, `docker-compose.yml`, `entrypoint.sh`, or the
reconcile model. `scripts/install.sh` only creates the same host files the
README today tells the operator to create by hand.

## 5. Validation / gates

- `bash -n` both scripts; the repo's existing shellcheck gate.
- Both scripts pass their own lint (see the SKILL-section pitfall: a freshly
  added script must be tracked before the gate sees it).
- Manual end-to-end on a scratch node: build a bundle -> fresh install ->
  `doctor.sh` green -> reconcile `ok=N failed=0`.
- Existing-install `--check` on a live node reports the same verdicts as
  running `doctor.sh` there.
- Plain-ASCII gate on every committed file (incl. this doc).

## 6. Open questions (must decide before implementation)

- **Q1 - Greenfield vs docker-present.** May the installer also install Docker
  + Compose and obtain sudo on a bare node, or does it assume Docker v2 is
  already present (current README prerequisite)?
- **Q2 - Format/strong-encryption policy.** Is `.7z` AES-256 via auto-installed
  `p7zip-full` (sudo) the sole supported strong format, and is a plain-ZIP
  (weak ZipCrypto) fallback acceptable for no-sudo environments - or must every
  format be strong (requiring a third-party AES ZIP module)?
- **Q3 - Bundle scope.** Confirm the bundle is **per node** (dedicated key +
  node name baked in) rather than a single generic fleet-wide bundle with
  node params passed at install time. Per-node is the proposed default because
  GitLab deploy keys are per-project and each node should hold least-privilege
  dedicated keys.
- **Q4 - Password delivery.** Confirm interactive prompt at install (default)
  plus `STEWARD_BUNDLE_PASS` env for automation, password shipped out-of-band
  from the bundle.
- **Q5 - Key registration in the builder.** Should `build_bundle.sh` only
  package already-registered keys (default), or also generate + register a
  fresh node key via GitHub/GitLab API tokens for true zero-touch?