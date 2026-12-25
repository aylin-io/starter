#!/usr/bin/env bash
# The tests one CI layer runs: pr, queue or nightly.
# The CI workflow only calls this script; Aylin changes what each layer runs
# here as the project's tests grow. It fails when no test ran.
# `look` runs nothing: it says whether the project has a test file at all.
set -euo pipefail
layer="${1:-}"
case "$layer" in
  look|pr|queue|nightly) ;;
  *) echo "usage: ci/run-tests.sh look|pr|queue|nightly" >&2; exit 2 ;;
esac
export CI=true
ran=0

# The project's files whose name matches one of the patterns given.
files() {
  local names=() n
  for n in "$@"; do names+=(-o -name "$n"); done
  find . \( -name node_modules -o -name .git -o -name .venv -o -name venv \
    -o -name vendor -o -name target \) -prune -o -type f \( "${names[@]:1}" \) -print
}
has() { [ -n "$(files "$@")" ]; }
# Read to the end, never `| grep -q`: under pipefail a reader that stops early fails the look.
rust_tests() {
  [ -n "$(files '*.rs' | tr '\n' '\0' | xargs -0 grep -lE '#\[([a-z_]+::)?test' 2>/dev/null)" ]
}
# Django writes an empty `tests.py` into every app: only one that holds a test counts.
tests_py() {
  files 'tests.py' | tr '\n' '\0' |
    xargs -0 grep -lE '^[[:space:]]*(async[[:space:]]+def test|def test|class )' 2>/dev/null || true
}
code_in_a_test_folder() {
  files '*.*' | grep -E '/(tests?|specs?|__tests__)/' |
    grep -vE '\.(md|txt|json|ya?ml|toml|lock|csv|png|jpg|svg|gitkeep)$|/(__init__|tests)\.py$'
}
# A document or data named so (`api.spec.md`, `docker-compose.test.yml`) is none.
named_as_tests() {
  files 'test_*' '*_test.*' '*.test.*' '*-test.*' '*.spec.*' '*Test.*' '*Tests.*' \
    '*Spec.*' '*_spec.*' |
    grep -vE '\.(md|txt|json|ya?ml|toml|lock|csv|png|jpg|svg|gitkeep)$'
}
# A file named as a test, or any code in a folder named for tests: unsure is yes.
any_test() {
  [ -n "$(named_as_tests)" ] || rust_tests || [ -n "$(tests_py)" ] ||
    [ -n "$(code_in_a_test_folder)" ]
}
run() { echo "running: $* ($layer)"; "$@"; ran=$((ran + 1)); }
# Whether a tool's words, in the file named, count a test that ran: one that was only
# skipped, or only listed, did not.
some_ran() {
  local plain
  plain="$(sed "s/$(printf '\033')\[[0-9;]*m//g" "$1" | grep -viE '^ok .*# *(skip|todo)|tests run: ([0-9]+),.*skipped: \2([^0-9]|$)|(^|[^0-9])([0-9]+) (tests?|specs?|examples?), 0 failures, \5 (pending|skipped|excluded)|(^|[^0-9])([0-9]+) runs, .* \9 skips' |
    grep -viE 'executed ([0-9]+) tests?, with \1 tests? skipped|done ([0-9]+) tests?, \2 skipped' || true)"
  grep -iE '(^|[^0-9.])[1-9][0-9]* (tests? |specs? )?(pass|passed|passing|xfailed|xpassed)([^a-z]|$)|(passed|succeeded|passing): *[1-9]|(executed|done) [1-9][0-9]* (of [0-9]+|tests?)|(^|[^a-z])pass [1-9]|tests run: *[1-9]|tests: [1-9][0-9]*, assertions: [1-9]|(^|[^0-9])[1-9][0-9]* ((tests?|specs?|examples?), ([0-9]+ failures?|[1-9][0-9]* assertions?)|runs, [1-9][0-9]* assertions)|failed out of [1-9]|^ok [1-9]|^ *--- PASS' <<< "$plain" > /dev/null || unittest_ran <<< "$plain" ||
    { ! grep -E '^ *--- SKIP' <<< "$plain" > /dev/null &&
      [ -n "$(grep -E '^ok[[:space:]]' <<< "$plain" | grep -vF '[no tests to run]')" ]; }
}
# Python's own runner says `Ran 3 tests`, and below it `OK (skipped=3)`.
unittest_ran() {
  awk '/^Ran [0-9]+ test/ { n = $2; next }
    /^(OK|FAILED)/ { k = 0; if (match($0, /skipped=[0-9]+/)) k = substr($0, RSTART + 8, RLENGTH - 8)
      if (n - k > 0) some = 1; n = 0 }
    END { exit some || n > 0 ? 0 : 1 }'
}
# A command that ends well may have run no test: it only builds, or its tool passes with
# none. So it counts only where its own words say that a test ran.
run_counted() {
  local said
  said="$(mktemp)"
  echo "running: $* ($layer)"
  "$@" 2>&1 | tee "$said"
  if some_ran "$said"; then ran=$((ran + 1)); return 0; fi
  echo "\`$*\` ended well, but nothing it printed says that a test ran, so it is not counted"
}
# pytest ends well where it skipped every test, or was told only to list them, so its
# own record says how many ran.
run_pytest() {
  local code=0
  rm -f "$env/ran.xml"
  "$env/bin/python" -m pytest "$@" --junitxml="$env/ran.xml" || code=$?
  # 5: pytest found no test.
  if [ "$code" -eq 5 ]; then return 0; fi
  if [ "$code" -ne 0 ]; then exit "$code"; fi
  if "$env/bin/python" -c "$READ_RECORD" "$env/ran.xml"; then ran=$((ran + 1)); fi
}
READ_RECORD='
import sys
import xml.etree.ElementTree as tree
suites = list(tree.parse(sys.argv[1]).iter("testsuite"))
sys.exit(0 if sum(int(x.get("tests", 0)) - int(x.get("skipped", 0)) for x in suites) > 0 else 1)
'

# The commands that may run a test: not one that only prints, or checks the code's form.
no_words() {
  grep -vE '^[[:space:]]*(npx[[:space:]]+)?(echo|printf|true|:|exit|eslint|tsc|prettier|standard|biome|stylelint|ruff|black|flake8|mypy)([[:space:]][^&;|]*)?$|^[[:space:]]*$' || true
}

node_tests() {
  local script pm=npm
  script="$(node -p '((require("./package.json").scripts || {}).test || "")')"
  case "$script" in ''|*'no test specified'*) return 0 ;; esac
  # One that only says something, or checks the code's form, tests nothing.
  if [ -z "$(no_words <<< "${script//&&/$'\n'}")" ]; then return 0; fi
  if [ -f pnpm-lock.yaml ]; then pm=pnpm; elif [ -f yarn.lock ]; then pm=yarn; fi
  case "$pm" in
    pnpm) corepack enable; pnpm install --frozen-lockfile ;;
    yarn) corepack enable; yarn install --frozen-lockfile ;;
    npm) if [ -f package-lock.json ]; then npm ci; else npm install; fi ;;
  esac
  run_counted "$pm" test
}

# Whether `make test` runs anything but words.
make_tests() {
  [ -f Makefile ] && grep -qE '^test[[:space:]]*:([^=]|$)' Makefile &&
    [ -n "$(make -n test 2>/dev/null | grep -vE '^make(\[[0-9]+\])?: ' |
      no_words)" ]
}

# What a pyproject.toml says the project and its tests need, a line each.
READ_PYPROJECT='
try:
    import tomllib
except ImportError:
    from pip._vendor import tomli as tomllib
with open("pyproject.toml", "rb") as f:
    project = tomllib.load(f).get("project", {})
extra = project.get("optional-dependencies", {})
wanted = [project.get("dependencies", []), *(extra.get(x, []) for x in ("dev", "test", "tests"))]
print(*(line for lines in wanted for line in lines), sep="\n")
'
python_tests() {
  local env code=0 r named=()
  env="$(mktemp -d)"
  python3 -m venv "$env"
  "$env/bin/python" -m pip install -q pytest
  for r in requirements.txt requirements-dev.txt requirements-test.txt; do
    if [ -f "$r" ]; then "$env/bin/python" -m pip install -q -r "$r"; fi
  done
  if [ -f setup.py ] || { [ -f pyproject.toml ] && grep -q '^\[project\]' pyproject.toml; }; then
    if ! "$env/bin/python" -m pip install -q -e '.[dev,test,tests]'; then
      # A project that is no package (several folders side by side) runs from its tree.
      echo "this project does not install as a package: its tests run from its folder"
      if [ -f pyproject.toml ]; then
        "$env/bin/python" -c "$READ_PYPROJECT" > "$env/needs"
        "$env/bin/python" -m pip install -q -r "$env/needs"
      fi
    fi
  fi
  if [ -f manage.py ] && grep -q django manage.py && ! "$env/bin/python" -c 'import pytest_django' 2>/dev/null; then
    echo "running: manage.py test ($layer)"
    "$env/bin/python" manage.py test 2>&1 | tee "$env/said" || code=$?
    # 5: it found no test; it may also say so and end well.
    if [ "$code" -ne 0 ] && [ "$code" -ne 5 ]; then exit "$code"; fi
    if unittest_ran < "$env/said"; then ran=$((ran + 1)); return 0; fi
    code=0
  fi
  echo "running: pytest ($layer)"
  run_pytest
  # pytest reads a `tests.py` only where it is named.
  while IFS= read -r r; do if [ -n "$r" ]; then named+=("$r"); fi; done <<< "$(tests_py)"
  if [ "${#named[@]}" -gt 0 ]; then run_pytest "${named[@]}"; fi
}

shopt -s nullglob
shell_tests=(tests/test_*.sh)
if [ "$layer" = look ]; then
  if any_test || [ "${#shell_tests[@]}" -gt 0 ]; then echo "found=yes"; else echo "found=no"; fi
  exit 0
fi

if any_test; then
  if make_tests; then
    run_counted make test
  else
    if [ -f package.json ]; then node_tests; fi
    if has 'test_*.py' '*_test.py' || [ -n "$(tests_py)" ]; then python_tests; fi
    if [ -f go.mod ] && has '*_test.go'; then run_counted go test -v ./...; fi
    if [ -f Cargo.toml ] && rust_tests; then run_counted cargo test; fi
    if has '*.csproj' && has '*Test.cs' '*Tests.cs'; then run_counted dotnet test; fi
  fi
fi
for t in tests/test_*.sh; do
  # An empty one, or one of comments alone, tests nothing.
  while read -r line || [ -n "$line" ]; do
    case "$line" in ''|'#'*) ;; *) run bash "$t" < /dev/null; break ;; esac
  done < "$t"
done

if [ "$ran" -eq 0 ]; then
  echo "::error title=aylin-no-tests::no test ran: a change to this project brings its tests"
  echo "no test ran: this script found no tests to run ($layer)" >&2
  exit 1
fi
echo "$ran test run(s) passed ($layer)"
