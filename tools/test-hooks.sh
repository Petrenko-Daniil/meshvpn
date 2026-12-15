#!/usr/bin/env bash
# Tests .githooks/pre-commit and .githooks/commit-msg rules in an isolated
# temporary git repository.
set -euo pipefail

unset MESHVPN_ALLOW_MULTI_COMPONENT

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$script_dir/.." && pwd)"
hook_src="$repo_root/.githooks/pre-commit"
msg_hook_src="$repo_root/.githooks/commit-msg"

for f in "$hook_src" "$msg_hook_src"; do
  if [[ ! -f "$f" ]]; then
    echo "test-hooks: missing hook at $f" >&2
    exit 1
  fi
done

tmp_dir="$(mktemp -d)"
cleanup() {
  rm -rf "$tmp_dir"
}
trap cleanup EXIT

# Stub gitleaks on PATH so the test never depends on external tools or findings.
bin_dir="$tmp_dir/bin"
mkdir -p "$bin_dir"
cat >"$bin_dir/gitleaks" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$bin_dir/gitleaks"
export PATH="$bin_dir:$PATH"

repo="$tmp_dir/repo"
mkdir -p "$repo/.githooks"
cp "$hook_src" "$repo/.githooks/pre-commit"
cp "$msg_hook_src" "$repo/.githooks/commit-msg"
chmod +x "$repo/.githooks/pre-commit" "$repo/.githooks/commit-msg"

git -C "$repo" init -q
git -C "$repo" config user.name "Test User"
git -C "$repo" config user.email "test@example.com"
git -C "$repo" config commit.gpgsign false
git -C "$repo" config core.hooksPath .githooks

# Seed initial commit with a neutral root file.
echo "# Test Repo" >"$repo/README.md"
git -C "$repo" add README.md .githooks
git -C "$repo" commit -q -m "repo: seed"

reset_worktree() {
  git -C "$repo" reset -q --hard HEAD
  git -C "$repo" clean -fdq
}

expect_pass() {
  local desc="$1"
  shift
  local out
  if ! out="$("$@" 2>&1)"; then
    echo "FAIL: $desc (expected success, got failure)" >&2
    echo "$out" >&2
    exit 1
  fi
  echo "PASS: $desc"
}

expect_fail_grep() {
  local desc="$1"
  local pattern="$2"
  shift 2
  local out
  if out="$("$@" 2>&1)"; then
    echo "FAIL: $desc (expected rejection, got exit 0)" >&2
    echo "$out" >&2
    exit 1
  fi
  if ! printf '%s\n' "$out" | grep -Eq "$pattern"; then
    echo "FAIL: $desc (rejected, but output did not match /$pattern/)" >&2
    echo "$out" >&2
    exit 1
  fi
  echo "PASS: $desc"
}

# 1. Commit touching core + spec must be rejected.
mkdir -p "$repo/core/chain" "$repo/spec"
echo "package chain" >"$repo/core/chain/a.go"
echo "syntax = \"proto3\";" >"$repo/spec/a.proto"
git -C "$repo" add core/chain/a.go spec/a.proto
expect_fail_grep \
  "core + spec rejected" \
  "one component per commit" \
  git -C "$repo" commit -m "core: touch core and spec"
reset_worktree

# 2. Commit touching spec/vectors + core/x.go must be rejected.
mkdir -p "$repo/spec/vectors" "$repo/core"
echo "{}" >"$repo/spec/vectors/v1.json"
echo "package core" >"$repo/core/x.go"
git -C "$repo" add spec/vectors/v1.json core/x.go
expect_fail_grep \
  "spec/vectors + core/x.go rejected" \
  "vectors and implementation" \
  git -C "$repo" commit -m "core: touch vectors and impl"
reset_worktree

# 3. Commit touching docs + core must be accepted.
mkdir -p "$repo/docs" "$repo/core/hlc"
echo "notes" >"$repo/docs/note.md"
echo "package hlc" >"$repo/core/hlc/clock.go"
git -C "$repo" add docs/note.md core/hlc/clock.go
expect_pass \
  "docs + core accepted" \
  git -C "$repo" commit -m "docs, core: docs and core"

# 4. Override env MESHVPN_ALLOW_MULTI_COMPONENT=1 must allow multi-component and vectors+impl.
mkdir -p "$repo/spec/vectors" "$repo/core"
echo "{}" >"$repo/spec/vectors/v2.json"
echo "package core" >"$repo/core/y.go"
git -C "$repo" add spec/vectors/v2.json core/y.go
expect_pass \
  "MESHVPN_ALLOW_MULTI_COMPONENT=1 accepted" \
  env MESHVPN_ALLOW_MULTI_COMPONENT=1 git -C "$repo" commit -m "core, spec: override multi-component"

# 5. MERGE_HEAD must auto-allow multi-component and vectors+impl.
mkdir -p "$repo/spec/vectors" "$repo/client"
echo "{}" >"$repo/spec/vectors/v3.json"
echo "package client" >"$repo/client/z.go"
git -C "$repo" add spec/vectors/v3.json client/z.go
merge_head_path="$(cd "$repo" && git rev-parse --git-path MERGE_HEAD)"
git -C "$repo" rev-parse HEAD >"$repo/$merge_head_path"
expect_pass \
  "MERGE_HEAD auto-allow accepted" \
  git -C "$repo" commit -m "Merge branch x"

reset_worktree

# 6. No .private/denylist.txt in the repository (the contributor case): accepted.
mkdir -p "$repo/core"
echo "package core" >"$repo/core/w.go"
git -C "$repo" add core/w.go
expect_pass \
  "pre-commit without a local denylist accepted" \
  git -C "$repo" commit -m "core: add w"

# commit-msg rules, checked by running the hook on a message file.
msg_file="$tmp_dir/msg"
check_msg() {
  printf '%b' "$1" >"$msg_file"
  "$repo/.githooks/commit-msg" "$msg_file"
}
msg_ok() { expect_pass "commit-msg accepts: $1" check_msg "$1"; }
msg_bad() { expect_fail_grep "commit-msg rejects: $1" "$2" check_msg "$1"; }

msg_ok 'core/oplog: apply future-dated ops only when their time comes\n'
msg_ok 'client, spec: rename the probe field\n'
msg_ok 'core,lab: fix two things\n'
msg_ok 'lab: add scenario\n\nLonger body.\n\nRefs: #12\nFixes: #3\n'
msg_ok 'Merge branch main\n'
msg_ok 'Revert "core: something"\n'
msg_ok 'fixup! core: something\n'
msg_ok 'squash! core: something\n'
msg_ok '# comment line\ncore: summary after a comment\n'
msg_bad 'ABC-1: core: ticket-id prefix\n' 'subject must look like'
msg_bad 'Core: capitalised scope\n' 'subject must look like'
msg_bad 'no scope here\n' 'subject must look like'
msg_bad 'core:missing space\n' 'subject must look like'
msg_bad "core: $(printf 'x%.0s' {1..100})\n" 'keep it <= 100'
msg_bad 'core: summary\n\n\u0442\u0435\u043a\u0441\u0442\n' 'Cyrillic'
msg_bad 'core: summary\n\nRefs: 12\n' 'issue trailers'
msg_bad 'core: summary\n\nCo-Authored-By: Claude <noreply@anthropic.com>\n' 'Co-Authored-By'
msg_bad 'core: summary\n\nco-authored-by: Bot <bot@openai.com>\n' 'Co-Authored-By'
msg_ok 'core: summary\n\nCo-Authored-By: Jane Doe <jane@example.com>\n'
