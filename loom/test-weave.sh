#!/usr/bin/env bash
# Hermetic unit and integration tests for loom/weave.py.
set -euo pipefail

WEAVE_PY="$(cd "$(dirname "$0")" && pwd)/weave.py"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

export GIT_AUTHOR_NAME="Test Bot"
export GIT_AUTHOR_EMAIL="bot@example.com"
export GIT_COMMITTER_NAME="Test Bot"
export GIT_COMMITTER_EMAIL="bot@example.com"

CID_1="I0123456789abcdef0123456789abcdef01234567"
CID_2="I1111111111111111111111111111111111111111"
CID_3="I2222222222222222222222222222222222222222"
CID_4="I3333333333333333333333333333333333333333"

echo "=== 1. Setting up synthetic coreboot git repo ==="
git init -q -b main "$WORK/repo"
cd "$WORK/repo"

mkdir -p src/drivers/smmstore src/mainboard/google/brya payload
echo "smmstore-v1" > src/drivers/smmstore/Kconfig
echo "brya-v1" > src/mainboard/google/brya/Kconfig
echo "payload-v1" > payload/Kconfig
git add .
git commit -q -m "coreboot 26.12"
git tag 26.12

# Feature branch 1: feat/cfr-uefi-payload (will be merged upstream in 27.03)
git checkout -q -b feat/cfr-uefi-payload 26.12
echo "payload-is-uefi" >> payload/Kconfig
git commit -q -a -m "payload: add PAYLOAD_IS_UEFI

Change-Id: $CID_1
Signed-off-by: Test Bot <bot@example.com>"

# Feature branch 2 + stacked branch 3
git checkout -q -b fix/brya-base 26.12
echo "brya-fix" >> src/mainboard/google/brya/Kconfig
git commit -q -a -m "mb/google/brya: base fix

Change-Id: $CID_2
Signed-off-by: Test Bot <bot@example.com>"

git checkout -q -b fix/brya-child fix/brya-base
echo "smmstore-fix" >> src/drivers/smmstore/Kconfig
git commit -q -a -m "drivers/smmstore: child fix

Change-Id: $CID_3
Signed-off-by: Test Bot <bot@example.com>"

# local-ci branch
git checkout -q -b local-ci 26.12
mkdir -p loom .github/workflows
cp "$WEAVE_PY" loom/weave.py
chmod +x loom/weave.py
echo "name: rebase" > .github/workflows/rebase.yml
cat > loom/loom.toml << 'EOF'
base = "26.12"
integration_branch = "lab/integration"
upstream_url = "https://review.coreboot.org/coreboot"

[[branch]]
name = "feat/cfr-uefi-payload"
upstream = true

[[branch]]
name = "fix/brya-base"
upstream = true

[[branch]]
name = "fix/brya-child"
stacked_on = "fix/brya-base"
upstream = true

[[branch]]
name = "local-ci"
upstream = false
EOF
cat > flake.lock << 'EOF'
{
  "nodes": {
    "nixpkgs": {
      "locked": { "owner": "NixOS", "repo": "nixpkgs", "rev": "abc", "type": "github" },
      "original": { "owner": "NixOS", "repo": "nixpkgs", "type": "github" }
    },
    "root": { "inputs": { "nixpkgs": "nixpkgs" } }
  },
  "root": "root",
  "version": 7
}
EOF
git add loom/ .github/ flake.lock
git commit -q -m "loom: initial manifest"
INITIAL_LOCAL_CI_SHA="$(git rev-parse local-ci)"

echo "=== 2. Testing weave.py verify & apply ==="
./loom/weave.py verify
./loom/weave.py apply

git checkout -q lab/integration
grep -q "payload-is-uefi" payload/Kconfig
grep -q "brya-fix" src/mainboard/google/brya/Kconfig
grep -q "smmstore-fix" src/drivers/smmstore/Kconfig

echo "=== 3. Testing missing Signed-off-by rejection ==="
git checkout -q -b bad/no-sob 26.12
echo "bad" > payload/bad.c
git add payload/bad.c
git commit -q -m "payload: missing sob

Change-Id: $CID_4"
cat > "$WORK/bad-sob.toml" << 'EOF'
base = "26.12"
integration_branch = "lab/integration"
[[branch]]
name = "bad/no-sob"
upstream = true
EOF
if ./loom/weave.py verify --manifest "$WORK/bad-sob.toml" 2>/dev/null; then
  echo "FAIL: expected missing Signed-off-by to fail verify" >&2
  exit 1
fi

echo "=== 4. Testing missing Change-Id rejection ==="
git checkout -q -b bad/no-change-id 26.12
echo "bad" > payload/bad2.c
git add payload/bad2.c
git commit -q -m "payload: missing change-id

Signed-off-by: Test Bot <bot@example.com>"
cat > "$WORK/bad-cid.toml" << 'EOF'
base = "26.12"
integration_branch = "lab/integration"
[[branch]]
name = "bad/no-change-id"
upstream = true
EOF
if ./loom/weave.py verify --manifest "$WORK/bad-cid.toml" 2>/dev/null; then
  echo "FAIL: expected missing Change-Id to fail verify" >&2
  exit 1
fi

echo "=== 5. Testing forbidden CI/fmd/nix file on upstream branch rejection ==="
git checkout -q -b bad/touches-ci 26.12
echo "ci" > redrix-vboot.fmd
git add redrix-vboot.fmd
git commit -q -m "ci: bad

Change-Id: $CID_4
Signed-off-by: Test Bot <bot@example.com>"
cat > "$WORK/bad-ci.toml" << 'EOF'
base = "26.12"
integration_branch = "lab/integration"
[[branch]]
name = "bad/touches-ci"
upstream = true
EOF
if ./loom/weave.py verify --manifest "$WORK/bad-ci.toml" 2>/dev/null; then
  echo "FAIL: expected upstream branch touching redrix-vboot.fmd to fail verify" >&2
  exit 1
fi

git checkout -q -b bad/touches-nix 26.12
mkdir -p nix
echo "{}" > nix/helper.nix
git add nix/helper.nix
git commit -q -m "nix: bad

Change-Id: $CID_4
Signed-off-by: Test Bot <bot@example.com>"
cat > "$WORK/bad-nix.toml" << 'EOF'
base = "26.12"
integration_branch = "lab/integration"
[[branch]]
name = "bad/touches-nix"
upstream = true
EOF
if ./loom/weave.py verify --manifest "$WORK/bad-nix.toml" 2>/dev/null; then
  echo "FAIL: expected upstream branch touching nix/ to fail verify" >&2
  exit 1
fi

echo "=== 6. Testing sensitive file rejection on upstream and local-ci branches ==="
git checkout -q -b bad/sensitive-upstream 26.12
mkdir -p blobs
echo "secret" > blobs/me.bin
git add blobs/me.bin
git commit -q -m "blobs: secret

Change-Id: $CID_4
Signed-off-by: Test Bot <bot@example.com>"
cat > "$WORK/bad-sens.toml" << 'EOF'
base = "26.12"
integration_branch = "lab/integration"
[[branch]]
name = "bad/sensitive-upstream"
upstream = true
EOF
if ./loom/weave.py verify --manifest "$WORK/bad-sens.toml" 2>/dev/null; then
  echo "FAIL: expected blobs/ file on upstream branch to fail verify" >&2
  exit 1
fi

git checkout -q -b bad/local-bin 26.12
echo "vpd" > sample.bin
git add sample.bin
git commit -q -m "local: add bin"
cat > "$WORK/bad-local-bin.toml" << 'EOF'
base = "26.12"
integration_branch = "lab/integration"
[[branch]]
name = "bad/local-bin"
upstream = false
EOF
if ./loom/weave.py verify --manifest "$WORK/bad-local-bin.toml" 2>/dev/null; then
  echo "FAIL: expected *.bin on non-upstream branch to fail verify" >&2
  exit 1
fi

git checkout -q -b bad/local-leak 26.12
echo 'path = "/home/dev/redrix-blobs"' > flake.nix
git add flake.nix
git commit -q -m "local: leaked host path"
cat > "$WORK/bad-local-leak.toml" << 'EOF'
base = "26.12"
integration_branch = "lab/integration"
[[branch]]
name = "bad/local-leak"
upstream = false
EOF
if ./loom/weave.py verify --manifest "$WORK/bad-local-leak.toml" 2>/dev/null; then
  echo "FAIL: expected /home/dev/ leak on non-upstream branch to fail verify" >&2
  exit 1
fi

git checkout -q -b bad/local-path-lock 26.12
cat > flake.lock << 'EOF'
{
  "nodes": {
    "nixpkgs": {
      "locked": { "path": "/tmp/nixpkgs", "type": "path" },
      "original": { "path": "/tmp/nixpkgs", "type": "path" }
    },
    "root": { "inputs": { "nixpkgs": "nixpkgs" } }
  },
  "root": "root",
  "version": 7
}
EOF
git add flake.lock
git commit -q -m "local: path flake.lock"
cat > "$WORK/bad-lock.toml" << 'EOF'
base = "26.12"
integration_branch = "lab/integration"
[[branch]]
name = "bad/local-path-lock"
upstream = false
EOF
if ./loom/weave.py verify --manifest "$WORK/bad-lock.toml" 2>/dev/null; then
  echo "FAIL: expected path flake.lock to fail verify" >&2
  exit 1
fi

echo "=== 7. Testing denylisted branch-prefix rejection ==="
for denied in apu2-ftpm cwwk-adln cyan-public-fsp tom master main; do
  cat > "$WORK/bad-deny.toml" << EOF
base = "26.12"
integration_branch = "lab/integration"
[[branch]]
name = "$denied"
upstream = false
EOF
  if ./loom/weave.py verify --manifest "$WORK/bad-deny.toml" 2>/dev/null; then
    echo "FAIL: expected denylisted branch '$denied' to fail verify" >&2
    exit 1
  fi
done

echo "=== 8. Testing conflict detection ==="
git checkout -q -b bad/conflict 26.12
echo "payload-conflicting-change" >> payload/Kconfig
git commit -q -a -m "payload: conflict

Change-Id: $CID_4
Signed-off-by: Test Bot <bot@example.com>"
if ./loom/weave.py verify --manifest "$WORK/repo/loom/loom.toml" --extra-branch bad/conflict 2>/dev/null; then
  echo "FAIL: expected conflicting extra branch to fail verify" >&2
  exit 1
fi

echo "=== 9. Testing rebase with upstreamed branch auto-drop ==="
git checkout -q main
echo "payload-is-uefi" >> payload/Kconfig
git commit -q -a -m "payload: add PAYLOAD_IS_UEFI (merged upstream)"
echo "unrelated-upstream-change" > src/mainboard/google/brya/README
git add src/mainboard/google/brya/README
git commit -q -m "coreboot 27.03"
git tag 27.03

git checkout -q local-ci
./loom/weave.py rebase 27.03

git merge-base --is-ancestor "$INITIAL_LOCAL_CI_SHA" local-ci
CHANGED_ON_LOCAL_CI="$(git diff --name-only "$INITIAL_LOCAL_CI_SHA..local-ci")"
if [ "$CHANGED_ON_LOCAL_CI" != "loom/loom.toml" ]; then
  echo "FAIL: expected local-ci rebase commit to touch only loom/loom.toml, got: $CHANGED_ON_LOCAL_CI" >&2
  exit 1
fi

if grep -q "feat/cfr-uefi-payload" loom/loom.toml; then
  echo "FAIL: expected upstreamed branch feat/cfr-uefi-payload to be dropped from loom.toml" >&2
  exit 1
fi
grep -q 'base = "27.03"' loom/loom.toml

git checkout -q lab/integration
git merge-base --is-ancestor 27.03 lab/integration
test -f .github/workflows/rebase.yml
grep -q "unrelated-upstream-change" src/mainboard/google/brya/README
grep -q "payload-is-uefi" payload/Kconfig
grep -q "brya-fix" src/mainboard/google/brya/Kconfig
grep -q "smmstore-fix" src/drivers/smmstore/Kconfig

echo "ALL LOOM TESTS PASSED"
