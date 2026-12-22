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

# Stub gitleaks on PATH so the basic hook rule tests never depend on external tools.
orig_path="$PATH"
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

# Seed initial commit with a neutral root file and gitleaks config.
echo "# Test Repo" >"$repo/README.md"
printf '[extend]\nuseDefault = true\n' >"$repo/.gitleaks.toml"
git -C "$repo" add README.md .githooks .gitleaks.toml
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

# 7. gitleaks discovery and config resolution in umbrella and submodule commits.
sub_env="$tmp_dir/sub_env"
umbrella="$sub_env/umbrella"
sub_origin="$sub_env/sub-origin"
sub_noconf_origin="$sub_env/sub-noconf-origin"
spy_log="$sub_env/gitleaks.log"
mkdir -p "$umbrella/.githooks" "$umbrella/.tools" "$sub_origin" "$sub_noconf_origin"
cp "$hook_src" "$umbrella/.githooks/pre-commit"
chmod +x "$umbrella/.githooks/pre-commit"

cat >"$umbrella/.tools/gitleaks" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >"$spy_log"
exit "\${TEST_GITLEAKS_EXIT:-0}"
EOF
chmod +x "$umbrella/.tools/gitleaks"

# Seed submodule with its own .gitleaks.toml.
git -C "$sub_origin" init -q
git -C "$sub_origin" config user.name "Test User"
git -C "$sub_origin" config user.email "test@example.com"
git -C "$sub_origin" config commit.gpgsign false
printf '[extend]\nuseDefault = true\n' >"$sub_origin/.gitleaks.toml"
echo "seed" >"$sub_origin/file.txt"
git -C "$sub_origin" add .gitleaks.toml file.txt
git -C "$sub_origin" commit -q -m "sub: seed"

# Seed submodule without its own .gitleaks.toml.
git -C "$sub_noconf_origin" init -q
git -C "$sub_noconf_origin" config user.name "Test User"
git -C "$sub_noconf_origin" config user.email "test@example.com"
git -C "$sub_noconf_origin" config commit.gpgsign false
echo "seed" >"$sub_noconf_origin/file.txt"
git -C "$sub_noconf_origin" add file.txt
git -C "$sub_noconf_origin" commit -q -m "sub: seed"

# Seed umbrella repo and add both submodules.
git -C "$umbrella" init -q
git -C "$umbrella" config user.name "Test User"
git -C "$umbrella" config user.email "test@example.com"
git -C "$umbrella" config commit.gpgsign false
git -C "$umbrella" config core.hooksPath "$umbrella/.githooks"
printf '[extend]\nuseDefault = true\n' >"$umbrella/.gitleaks.toml"
echo "# Umbrella" >"$umbrella/README.md"
git -C "$umbrella" add .githooks .gitleaks.toml README.md
PATH="$orig_path" git -C "$umbrella" commit -q -m "repo: seed"

git -C "$umbrella" -c protocol.file.allow=always submodule add -q "$sub_origin" sub
git -C "$umbrella" -c protocol.file.allow=always submodule add -q "$sub_noconf_origin" sub_noconf
git -C "$umbrella/sub" config user.name "Test User"
git -C "$umbrella/sub" config user.email "test@example.com"
git -C "$umbrella/sub" config commit.gpgsign false
git -C "$umbrella/sub" config core.hooksPath "$umbrella/.githooks"
git -C "$umbrella/sub_noconf" config user.name "Test User"
git -C "$umbrella/sub_noconf" config user.email "test@example.com"
git -C "$umbrella/sub_noconf" config commit.gpgsign false
git -C "$umbrella/sub_noconf" config core.hooksPath "$umbrella/.githooks"
PATH="$orig_path" git -C "$umbrella" commit -q -m "repo: add submodules"

assert_spy() {
  local desc="$1"
  local expected="$2"
  local actual
  if [[ ! -f "$spy_log" ]]; then
    echo "FAIL: $desc (gitleaks was not invoked)" >&2
    exit 1
  fi
  actual="$(cat "$spy_log")"
  if [[ "$actual" != "$expected" ]]; then
    echo "FAIL: $desc" >&2
    echo "  expected: $expected" >&2
    echo "  actual:   $actual" >&2
    exit 1
  fi
  echo "PASS: $desc"
}

# 7a. Umbrella commit finds umbrella .tools/gitleaks and umbrella config.
rm -f "$spy_log"
echo "change" >>"$umbrella/README.md"
git -C "$umbrella" add README.md
expect_pass \
  "umbrella commit uses .tools/gitleaks" \
  env PATH="$orig_path" git -C "$umbrella" commit -q -m "repo: update readme"
assert_spy \
  "umbrella commit passed umbrella config" \
  "git --staged --no-banner --redact --config $umbrella/.gitleaks.toml $umbrella"

# 7b. Submodule with its own .gitleaks.toml finds umbrella .tools/gitleaks and submodule config.
rm -f "$spy_log"
echo "change" >>"$umbrella/sub/file.txt"
git -C "$umbrella/sub" add file.txt
expect_pass \
  "submodule commit with own config uses .tools/gitleaks" \
  env PATH="$orig_path" git -C "$umbrella/sub" commit -q -m "sub: update file"
assert_spy \
  "submodule commit passed submodule config" \
  "git --staged --no-banner --redact --config $umbrella/sub/.gitleaks.toml $umbrella/sub"

# 7c. Submodule without its own .gitleaks.toml falls back to umbrella config.
rm -f "$spy_log"
echo "change" >>"$umbrella/sub_noconf/file.txt"
git -C "$umbrella/sub_noconf" add file.txt
expect_pass \
  "submodule commit without own config falls back to umbrella config" \
  env PATH="$orig_path" git -C "$umbrella/sub_noconf" commit -q -m "sub: update file"
assert_spy \
  "submodule commit passed umbrella fallback config" \
  "git --staged --no-banner --redact --config $umbrella/.gitleaks.toml $umbrella/sub_noconf"

# 7d. Non-zero gitleaks exit in submodule rejects the commit.
echo "more" >>"$umbrella/sub/file.txt"
git -C "$umbrella/sub" add file.txt
expect_fail_grep \
  "submodule commit rejected when gitleaks fails" \
  "gitleaks found possible secrets" \
  env PATH="$orig_path" TEST_GITLEAKS_EXIT=1 git -C "$umbrella/sub" commit -q -m "sub: blocked"

# 7e. Missing .gitleaks.toml in both submodule and umbrella rejects the commit.
mv "$umbrella/.gitleaks.toml" "$umbrella/.gitleaks.toml.bak"
echo "more" >>"$umbrella/sub_noconf/file.txt"
git -C "$umbrella/sub_noconf" add file.txt
expect_fail_grep \
  "submodule commit rejected when gitleaks config is missing" \
  "gitleaks config not found" \
  env PATH="$orig_path" git -C "$umbrella/sub_noconf" commit -q -m "sub: missing config"
mv "$umbrella/.gitleaks.toml.bak" "$umbrella/.gitleaks.toml"

# 7f. Missing gitleaks binary rejects the commit (never silently skipped).
rm "$umbrella/.tools/gitleaks"
no_gl_path="$sub_env/no_gitleaks_bin"
mkdir -p "$no_gl_path"
for cmd in bash git grep sed cat dirname pwd env; do
  if cmd_path="$(PATH="$orig_path" command -v "$cmd" 2>/dev/null)"; then
    ln -sf "$cmd_path" "$no_gl_path/$cmd"
  fi
done
expect_fail_grep \
  "submodule commit rejected when gitleaks binary is missing" \
  "gitleaks is required" \
  env PATH="$no_gl_path" git -C "$umbrella/sub" commit -q -m "sub: missing gitleaks"
