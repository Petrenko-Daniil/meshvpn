#!/usr/bin/env bash
# Regenerates every reference vector suite from its independent generator and
# fails if any committed file differs. Compensating control for the gitleaks
# allowlist on spec/vectors/*/*.json (fake secrets must come from generators).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
fail=0
check() { # name, command producing file content, committed file
  local name=$1 cmd=$2 file=$3
  if ! diff -q <(eval "$cmd") "$file" >/dev/null; then echo "vectors-check: $file is stale ($name)"; fail=1; fi
}
check cbor "python3 spec/vectors/cbor/gen_reference.py" spec/vectors/cbor/canonical.json
check cbor-records "python3 spec/vectors/cbor/gen_reference.py --records" spec/vectors/cbor/records.json
python3 spec/vectors/creds/gen_reference.py --check || fail=1
python3 -I spec/vectors/crypto/gen_key_admission.py --check || fail=1
python3 spec/vectors/sealedbox/gen_reference.py --check || fail=1
python3 -I spec/vectors/chain/gen_reference.py --check || fail=1
python3 -I spec/vectors/bundle/gen_reference.py --check || fail=1
python3 -I spec/vectors/bundle/read_reference.py || fail=1
python3 -I spec/vectors/oplog/gen_reference.py --check || fail=1
python3 -I spec/vectors/oplog/read_reference.py || fail=1
python3 -I spec/vectors/authority/gen_reference.py --check || fail=1
python3 -I spec/vectors/authority/read_reference.py || fail=1
python3 -I spec/vectors/telemetry/gen_reference.py --check || fail=1
python3 -I spec/vectors/extsub/gen_reference.py --check || fail=1
python3 -I spec/vectors/extsub/read_reference.py || fail=1
python3 -I spec/vectors/devicepop/gen_reference.py --check || fail=1
python3 -I spec/vectors/localapi/gen_reference.py --check || fail=1

# crypto writes files in place: regenerate into the tree and compare with git.
zip215="$(cd core && go env GOMODCACHE)/github.com/hdevalence/ed25519consensus@v0.2.0/zip215_test.go"
if [[ -f "$zip215" ]]; then
  python3 spec/vectors/crypto/gen_reference.py "$zip215" >/dev/null
  if ! git diff --quiet -- spec/vectors/crypto; then
    echo "vectors-check: spec/vectors/crypto differs from generator output:"; git diff --stat -- spec/vectors/crypto; fail=1
  fi
else
  echo "vectors-check: warning: $zip215 missing (run go mod download in core), crypto suite skipped"
fi
[[ $fail -eq 0 ]] && echo "vectors-check: all suites match their generators"
exit $fail
