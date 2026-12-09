#!/bin/bash
# usage: Tools/check_lean_model.sh PROBLEM SOLUTION.s
#   env: TPTP     = root of the TPTP library (default ./TPTP); needs $TPTP/Scripts/tptp4X
#        LEAN     = lean command (default: lean +leanprover/lean4:v4.36.0 via elan)
#        MATHLIB  = a Lake project with Mathlib v4.36.0 built, or a built Mathlib v4.36.0 checkout (default Tools/mathlib; run
#                   'lake exe cache get' there once), only needed when the model imports Mathlib
# Regenerates Statement.lean from the TPTP problem, extracts Model.lean from the solution file,
# rejects constructs that could bypass the check (Tools/lint_model.py), compiles both, and prints the
# axioms that `sat` depends on (accepted: propext, Classical.choice, Quot.sound).
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
P=$1; S=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
export TPTP=${TPTP:-TPTP}; TPTP=$(cd "$TPTP" && pwd)
LEAN=${LEAN:-"lean +leanprover/lean4:v4.36.0"}
MATHLIB=$(cd "${MATHLIB:-$HERE/mathlib}" && pwd)
# LEAN_PATH for Mathlib: a built Mathlib checkout is read directly (nothing in it is touched); a Lake project
# that requires Mathlib (like Tools/mathlib) is asked with `lake env`
mathlib_path() { if [ -f "$MATHLIB/.lake/build/lib/lean/Mathlib.olean" ]; then local p=$MATHLIB/.lake/build/lib/lean d
  for d in "$MATHLIB"/.lake/packages/*/.lake/build/lib/lean; do p=$p:$d; done; echo "$p"
  else (cd "$MATHLIB" && lake env printenv LEAN_PATH); fi; }
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
python3 "$HERE/tptp2lean.py" "$TPTP/Problems/${P:0:3}/$P.p" > "$W/Statement.lean" || { echo "REJECT: cannot translate problem"; exit 1; }
"$HERE/extract_lean.sh" "$S" > "$W/Model.lean"
python3 "$HERE/lint_model.py" "$W/Model.lean" || exit 1   # forbidden constructs (see lint_model.py)
cd "$W"
$LEAN -o Statement.olean Statement.lean || { echo "REJECT: statement does not compile"; exit 1; }
SH=$(sha256sum Statement.olean Statement.lean)   # must be unchanged after compiling the model
LP=.
if grep -q '^import Mathlib' Model.lean; then LP=.:$(mathlib_path); fi
out=$(LEAN_PATH=$LP $LEAN -o Model.olean Model.lean 2>&1)
echo "$out" | grep -q error && { echo "$out" | grep -A10 error | head -30; echo "REJECT: model does not compile"; exit 1; }
[ "$(sha256sum Statement.olean Statement.lean)" = "$SH" ] || { echo "REJECT: compiling the model changed the statement"; exit 1; }
# kernel replay with leanchecker (shipped with the Lean toolchain; set LEANCHECKER=none to skip): catches declarations
# that bypassed kernel checking, which #print axioms does not see
LEANCHECKER=${LEANCHECKER:-"leanchecker +leanprover/lean4:v4.36.0"}
KREPLAY="not run (LEANCHECKER=none)"
if [ "$LEANCHECKER" != none ]; then
  for m in Statement Model; do
    kout=$(LEAN_PATH=$LP $LEANCHECKER $m 2>&1) || { echo "$kout" | tail -5; echo "REJECT: kernel replay (leanchecker) failed for $m"; exit 1; }
  done
  KREPLAY="kernel replay OK"
fi
printf 'import Statement\nimport Model\nexample : TPTP.Satisfiable ∨ TPTP.Satisfiable1 := by first | exact Or.inl sat | exact Or.inr sat\n#print axioms sat\n' > check.lean
out=$(LEAN_PATH=$LP $LEAN check.lean 2>&1)
echo "$out" | grep -q error && { echo "$out" | head -20; echo "REJECT"; exit 1; }
ax=$(echo "$out" | grep "depends on axioms\|does not depend on any axioms")
bad=$(echo "$ax" | grep "depends on axioms" | sed 's/.*\[//; s/\].*//' | tr ',' '\n' | tr -d ' ' | grep -vxE 'propext|Classical.choice|Quot.sound|')
[ -n "$bad" ] && { echo "REJECT: non-standard axioms: $bad"; exit 1; }
[ -z "$ax" ] && { echo "REJECT: no axiom report"; exit 1; }
echo "$P: model CERTIFIED ($ax; $KREPLAY)"
