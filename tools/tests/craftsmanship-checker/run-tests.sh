#!/usr/bin/env bash
# Regression suite — tools/craftsmanship-checker.sh.
#
# Asserts:
#   C1 diff scoping (CRAFT-STAGED-PREEXISTING). --staged reports a finding only
#      when its span intersects a line the commit changed. A commit that
#      rewords one doc comment in a file holding a pre-existing over-long
#      function was refused over that function — code the commit did not touch
#      and could not fix in the same commit. Whole-file MEASUREMENT is kept;
#      only the blame narrows. Boundary cases, each asserted:
#        - pre-existing long function, untouched      -> allowed
#        - the same function, one line inside edited  -> blocked
#        - a newly added long function                -> blocked
#        - FILE_TOO_LONG (no span)                    -> attributed whenever the
#          file changed at all; see craft_d1_file_too_long for why
#        - --files / --full audit                     -> unchanged, whole-file
#      ZETETIC_DIFF_RANGES is the contract (tools/lib/diff-scope.sh): the commit
#      gate (hooks/lib/staged_checks.py) checks frozen index blobs in a
#      disposable repository, so it supplies the ranges rather than letting the
#      checker derive them from a `git diff --cached` that compares nothing.

set -uo pipefail

# Both resolved before any `cd`: the suite changes directory, after which a
# path derived from a relative $0 no longer resolves.
SUITE_DIR="$(cd "$(dirname "$0")" && pwd)"
CHECKER="$(cd "$SUITE_DIR/../.." && pwd)/craftsmanship-checker.sh"
FIXTURES="$SUITE_DIR/fixtures"
PASS=0; FAIL=0

run_case() {
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "PASS: $name"; PASS=$((PASS+1)); else echo "FAIL: $name"; FAIL=$((FAIL+1)); fi
}

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
cd "$tmp" || { echo "FAIL: could not cd to temp dir" >&2; exit 1; }

# A rust function of $1 trivial body lines, named $2, preceded by a doc comment.
long_fn() {
  local n="$1" name="$2" i
  echo "/// doc line for $name"
  echo "pub fn $name(x: u32) -> u32 {"
  for ((i = 1; i <= n; i++)); do echo "    let v$i = $i;"; done
  echo "    x"
  echo "}"
}

# ── C1 diff scoping ────────────────────────────────────────────────────
mkdir -p scope/app/src
( cd scope && git init -q . && git config user.email t@t && git config user.name t ) >/dev/null 2>&1
long_fn 60 handle > scope/app/src/api.rs
( cd scope && git add -A && git commit -qm base ) >/dev/null 2>&1

# The reported case: reword the doc comment on line 1 only.
sed -e '1s|.*|/// doc line for handle, reworded|' scope/app/src/api.rs > scope/tmp.rs
mv scope/tmp.rs scope/app/src/api.rs
( cd scope && git add -A ) >/dev/null 2>&1
out=$(cd scope && FUNC_MAX=50 "$CHECKER" --staged 2>&1); rc=$?
run_case "C1 doc-comment-only change: the untouched long function is not reported" \
  test "$(grep -c FUNCTION_TOO_LONG <<<"$out")" -eq 0
run_case "C1 doc-comment-only change: the commit is allowed (exit 0)" test "$rc" -eq 0
run_case "C1 the measured-but-unattributed finding is reported, not hidden" \
  grep -q "Pre-existing: 1 finding" <<<"$out"

# The same function, one line INSIDE it edited: the commit touched it, so it blocks.
sed -e '30s|.*|    let v28 = 999;|' scope/app/src/api.rs > scope/tmp.rs
mv scope/tmp.rs scope/app/src/api.rs
( cd scope && git add -A ) >/dev/null 2>&1
out=$(cd scope && FUNC_MAX=50 "$CHECKER" --staged 2>&1); rc=$?
run_case "C1 a line edited inside the long function: reported" \
  grep -q FUNCTION_TOO_LONG <<<"$out"
run_case "C1 a line edited inside the long function: blocks (exit 1)" test "$rc" -eq 1

# A newly added long function blocks, and the untouched one still does not.
long_fn 70 fresh >> scope/app/src/api.rs
( cd scope && git checkout -q -- app/src/api.rs 2>/dev/null; git add -A ) >/dev/null 2>&1
long_fn 60 handle > scope/app/src/api.rs
long_fn 70 fresh >> scope/app/src/api.rs
( cd scope && git add -A ) >/dev/null 2>&1
out=$(cd scope && FUNC_MAX=50 "$CHECKER" --staged 2>&1)
run_case "C1 a newly added long function is reported" grep -q "fresh\|FUNCTION_TOO_LONG" <<<"$out"
run_case "C1 exactly one function is reported (the added one, not the untouched one)" \
  test "$(grep -c FUNCTION_TOO_LONG <<<"$out")" -eq 1

# --files audit is unchanged: it reports both.
out=$(cd scope && FUNC_MAX=50 "$CHECKER" --files app/src/api.rs 2>&1)
run_case "C1 --files audit still reports both functions (whole-file, unscoped)" \
  test "$(grep -c FUNCTION_TOO_LONG <<<"$out")" -eq 2

# FILE_TOO_LONG has no span: it is attributed whenever the file changed at all.
out=$(cd scope && FILE_MAX=10 FUNC_MAX=5000 SIZE_FLEX_BAND=1.0 "$CHECKER" --staged 2>&1)
run_case "C1 FILE_TOO_LONG (no span) is attributed to a commit that changed the file" \
  grep -q FILE_TOO_LONG <<<"$out"

# A caller-supplied range scopes --files too: this is the commit-gate path,
# where the checker runs on frozen blobs in a repository with no usable diff.
out=$(cd scope && ZETETIC_DIFF_RANGES="app/src/api.rs:1-1" FUNC_MAX=50 \
      "$CHECKER" --files app/src/api.rs 2>&1)
run_case "C1 a caller-supplied range scopes --files (the commit-gate path)" \
  test "$(grep -c FUNCTION_TOO_LONG <<<"$out")" -eq 0

# C5 FALSE NEGATIVES. Diff scoping can only ever hide a finding, so every bug in
# it is a MISSED violation -- the dangerous direction for a gate. These three
# were found by adversarial review and each is a real miss, not a theory.

# C5a path collision. ds_ranges_for matched a path SUFFIX, so with both `a/x.rs`
# and `z/a/x.rs` staged, `z/a/x.rs` ends with `/a/x.rs` and inherited the other
# file's ranges -- its own violation was suppressed. Only exact matches count
# now, with ZETETIC_DIFF_ROOT resolving an absolute path to the recorded form.
# `a/x.rs` is short and clean so it can contribute no finding of its own; the
# only finding available is z/a/x.rs's long function, edited at line 5. git lists
# `a/x.rs` first, so pre-fix z/a/x.rs took its far-away range and reported 0.
mkdir -p collide/a collide/z/a
( cd collide && git init -q . && git config user.email t@t && git config user.name t ) >/dev/null 2>&1
long_fn 80 inner > collide/z/a/x.rs
printf 'fn tiny() -> u32 {\n    1\n}\n' > collide/a/x.rs
for i in $(seq 1 200); do echo "// pad $i" >> collide/a/x.rs; done
( cd collide && git add -A && git commit -qm base ) >/dev/null 2>&1
sed -e '5s|.*|    let v4 = 999;|' collide/z/a/x.rs > collide/t && mv collide/t collide/z/a/x.rs
sed -e '150s|.*|// pad 147 reworded|' collide/a/x.rs > collide/t && mv collide/t collide/a/x.rs
( cd collide && git add -A ) >/dev/null 2>&1
run_case "C5a a path that ends with another staged path keeps its own ranges" \
  test "$(cd collide && FUNC_MAX=50 SIZE_FLEX_BAND=1.0 FILE_MAX=5000 "$CHECKER" --staged 2>&1 \
          | grep -c FUNCTION_TOO_LONG)" -eq 1

# C5b a deletion-only commit. A `+n,0` hunk records no ADDED line, yet deleting
# a `def`/`fn` line merges two functions into one over-long one. The deletion
# SITE is now recorded as a point range, so that span is attributed.
mkdir -p del && ( cd del && git init -q . && git config user.email t@t && git config user.name t ) >/dev/null 2>&1
{ echo "def a():"; for i in $(seq 1 40); do echo "    x$i = $i"; done
  echo "def b():"; for i in $(seq 1 40); do echo "    y$i = $i"; done; } > del/p.py
( cd del && git add -A && git commit -qm base ) >/dev/null 2>&1
grep -v '^def b():' del/p.py > del/t && mv del/t del/p.py
( cd del && git add -A ) >/dev/null 2>&1
run_case "C5b a deletion that merges two functions into an over-long one: blocked" \
  test "$(cd del && FUNC_MAX=50 SIZE_FLEX_BAND=1.0 "$CHECKER" --staged 2>&1 \
          | grep -c FUNCTION_TOO_LONG)" -eq 1

# C5c spoofed diff header. The range parser read `+++ b/` lines out of a combined
# diff, so an ADDED CONTENT line reading `++ b/ignored` opened a bogus record and
# the real file's later hunks were credited to it. The file list now comes from
# --name-only -z, which file content cannot spoof.
mkdir -p spoof && ( cd spoof && git init -q . && git config user.email t@t && git config user.name t ) >/dev/null 2>&1
{ echo "// header"; echo "function big(a) {"
  for i in $(seq 1 80); do echo "    var v$i = $i;"; done
  echo "    return a;"; echo "}"; } > spoof/m.js
( cd spoof && git add -A && git commit -qm base ) >/dev/null 2>&1
{ echo "++ b/ignored"; tail -n +2 spoof/m.js; } > spoof/t && mv spoof/t spoof/m.js
sed -e '70s|.*|    var v69 = 999;|' spoof/m.js > spoof/t && mv spoof/t spoof/m.js
( cd spoof && git add -A ) >/dev/null 2>&1
run_case "C5c an added line that looks like a diff header cannot hide a finding" \
  test "$(cd spoof && FUNC_MAX=50 SIZE_FLEX_BAND=1.0 "$CHECKER" --staged 2>&1 \
          | grep -c FUNCTION_TOO_LONG)" -eq 1

# C6 A BRACE THAT IS NOT CODE (issue #286). FUNCTION_TOO_LONG and CLASS_TOO_LONG
# found the end of a span by counting every { and } of the raw line, so a brace
# inside a string, a character, a template, a regular expression or a comment
# moved the end: '{' left the function open, so it and every span after it went
# unmeasured; '}' closed it at once, so it measured 2 lines. Each case below is a
# function of 60 lines holding one such brace, then a second one of 60 lines:
# both must be reported, once each. A span still open at the end of the file is
# measured to its last line.
mkdir -p braces
# Two functions of 60 body lines in braces/$1, the first of which opens with $2.
ts_fn() {
  local i name
  for name in held after; do
    echo "export function $name(x: number): number {"; [[ $name == held ]] && echo "$2"
    for ((i = 1; i <= 58; i++)); do echo "  const v$i = $i;"; done
    echo "  return x;"; echo "}"
  done > "braces/$1"
}
ts_fn open-quote.ts "  const open = '{';"
ts_fn close-quote.ts "  const close = \"}\";"
ts_fn template.ts '  const t = `a ${x} {`;'
ts_fn regex.ts '  const r = /\{+/g;'
ts_fn line-comment.ts '  // the } of a comment'
ts_fn block-comment.ts "$(printf '%s\n' '  /* a comment' '     over two lines { */')"
# A division is no regular expression: its } still closes, and a regex read here would hide the {.
ts_fn division.ts '  if (x / 2 > 1) { return x / 3; }'
ts_fn template-lines.ts "$(printf '%s\n' '  const t = `a {' '  b`;')"
# The closing tag of JSX is no regular expression: read as one, it hid the } of {items.map(.
ts_fn jsx.tsx '  const el = <ul>{items.map((i) => <li key={i}>{i}</li>)}</ul>;'
ts_fn jsx-self.tsx '  const el = <ul>{items.map((i) => <Item key={i} />)}</ul>;'
# A postfix ++ ends a value: the / after it divides. A string ended by a backslash goes on.
ts_fn postfix.ts "$(printf '%s\n' '  if (x++ / 2) {' '  }')"
ts_fn continued.ts "$(printf '%s\n' '  if (x) { const s = "a \\' '  b"; }')"
# A signature over several lines, as a formatter writes a long one: no brace
# before the body, and an object type whose members end in ; and hold braces.
{ echo "export async function held("; echo "  a: number,"; echo "  o: {"; echo "    flag?: boolean;"; echo "  } = {},"
  echo "  b = read('x'),"; echo "): Promise<number> {"
  for ((i = 1; i <= 58; i++)); do echo "  const v$i = $i;"; done; echo "  return a;"; echo "}"
  echo "export function after(x: number): number {"
  for ((i = 1; i <= 59; i++)); do echo "  const v$i = $i;"; done; echo "  return x;"; echo "}"; } > braces/signature.ts
# Rust and Go: a lifetime is no character, and a raw string escapes nothing.
other_fn() {
  local i name
  for name in held after; do
    echo "$2 $name$3 {"; [[ $name == held ]] && echo "$4"
    for ((i = 1; i <= 59; i++)); do echo "    $5$i = $i$6"; done
    echo "}"
  done > "braces/$1"
}
other_fn lifetime.rs fn "<'a>(x: &'a str) -> &'a str" "    let c = '{';" "let v" ";"
other_fn raw.rs fn "() -> u32" '    let s = r#"say "hi"#;' "let v" ";"
other_fn raw.go func "() int" '    p := `C:\`' "v" ""
for f in braces/*.ts braces/*.tsx braces/*.rs braces/*.go; do
  n=$(FUNC_MAX=50 SIZE_FLEX_BAND=1.0 FILE_MAX=5000 "$CHECKER" --files "$f" 2>&1 | grep -c FUNCTION_TOO_LONG)
  run_case "C6 a 60-line function holding a brace that is not code, then another ($f): both reported" test "$n" -eq 2
done
{ echo "class Held {"; echo "  private open = '{';"
  for ((i = 1; i <= 320; i++)); do echo "  v$i = $i;"; done; echo "}"; } > braces/class.ts
n=$(CLASS_MAX=300 SIZE_FLEX_BAND=1.0 FILE_MAX=5000 FUNC_MAX=5000 "$CHECKER" --files braces/class.ts 2>&1 \
    | grep -c CLASS_TOO_LONG)
run_case "C6 a 320-line class holding '{' in a string: reported once" test "$n" -eq 1
# A signature with no body (an overload, a declaration) opens no span: the
# object of 60 lines after it is no function, and only the long one is reported.
{ echo "export declare function over(a: string): void;"; echo "export const table = {"
  for ((i = 1; i <= 60; i++)); do echo "  k$i: $i,"; done; echo "};"
  echo "export function long(x: number): number {"
  for ((i = 1; i <= 59; i++)); do echo "  const v$i = $i;"; done; echo "  return x;"; echo "}"; } > braces/overload.ts
out=$(FUNC_MAX=50 SIZE_FLEX_BAND=1.0 FILE_MAX=5000 "$CHECKER" --files braces/overload.ts 2>&1)
run_case "C6 a bodiless signature, an object, a long function: the long one alone reported" \
  test "$(grep -c FUNCTION_TOO_LONG <<<"$out")" -eq 1 -a "$(grep -c 'overload.ts:64:' <<<"$out")" -eq 1
# A step: its function is an argument of a call still open on the header line.
{ echo "Then('a {string} step', function (kind: string) {"; for ((i = 1; i <= 60; i++)); do echo "  use(kind, $i);"; done
  echo "});"; echo "export function long(x: number): number {"
  for ((i = 1; i <= 59; i++)); do echo "  const v$i = $i;"; done; echo "  return x;"; echo "}"; } > braces/step.ts
out=$(FUNC_MAX=50 SIZE_FLEX_BAND=1.0 FILE_MAX=5000 "$CHECKER" --files braces/step.ts 2>&1)
run_case "C6 a long step function, then a long function: both reported" \
  test "$(grep -c 'step.ts:1:' <<<"$out")" -eq 1 -a "$(grep -c 'step.ts:63:' <<<"$out")" -eq 1
# A callback whose parameter has no ( ): its body opens all the same, and both
# it and the function after it are measured.
{ echo "items.forEach(item => {"; for ((i = 1; i <= 60; i++)); do echo "  use(item, $i);"; done; echo "});"
  echo "export function long(x: number): number {"
  for ((i = 1; i <= 59; i++)); do echo "  const v$i = $i;"; done; echo "  return x;"; echo "}"; } > braces/callback.ts
out=$(FUNC_MAX=50 SIZE_FLEX_BAND=1.0 FILE_MAX=5000 "$CHECKER" --files braces/callback.ts 2>&1)
run_case "C6 a long callback without ( ), then a long function: both reported" \
  test "$(grep -c 'callback.ts:1:' <<<"$out")" -eq 1 -a "$(grep -c 'callback.ts:63:' <<<"$out")" -eq 1
# A span still open at the end of the file is measured to its last line.
{ echo "export function cut(x: number): number {"
  for ((i = 1; i <= 61; i++)); do echo "  const v$i = $i;"; done; } > braces/unclosed.ts
n=$(FUNC_MAX=50 SIZE_FLEX_BAND=1.0 FILE_MAX=5000 "$CHECKER" --files braces/unclosed.ts 2>&1 | grep -c FUNCTION_TOO_LONG)
run_case "C6 a function the file never closes: reported once" test "$n" -eq 1

# C7 PARAM_COUNT COUNTS PARAMETERS, NOT COMMAS (issue #286). A comma inside a
# generic type, a default value, a string or a nested signature separates no
# parameter of the declaration. Each declaration of params/ok.* has at most 4.
# A destructured object or array is one parameter, whatever it names.
mkdir -p params
cat > params/ok.ts <<'TS'
export function a(p: number, q: string, r: Record<string, string>, s: Map<string, number>) {}
function b(root: string, name: string, at = join(root, 'repo', '.claude'), mode = 1) {}
function c(a = ',', b = ",", d = `,`) {}
function d(a = [1, 2, 3], b = { x: 1, y: 2 }) {}
const e = (a: number, cb = (x: number, y: number) => x + y, c = 1) => {};
function g({ a, b, c, d, e }: Options, [x, y]: Pair) {}
const post = (name, p, { headers = {}, body = '{"m":[{"r":"u","c":"x"}]}' } = {}) => fetch(name, p);
register(
  a,
  b,
  c,
  d,
  e,
);
const tuple = (
  a,
  b,
  c,
  d,
  e
);
TS
cat > params/ok.py <<'PY'
def f(self, a: Dict[str, int], b=(1, 2), c="x,y"):
    pass
rect_def = (x, y, w, h, angle)
fn = (a, b, c, d, e)
PY
cat > params/ok.rs <<'RS'
fn g(a: HashMap<String, u32>, b: Box<dyn Fn(u32, u32) -> u32>, c: (u8, u8)) {}
RS
for f in params/ok.ts params/ok.py params/ok.rs; do
  n=$("$CHECKER" --files "$f" 2>&1 | grep -c PARAM_COUNT)
  run_case "C7 commas inside types, defaults and strings are not parameters ($f): none reported" test "$n" -eq 0
done
cat > params/five.ts <<'TS'
function h(a: Map<string, number>, b: string, c = [1, 2], d = ',', e = 5) {}
TS
out=$("$CHECKER" --files params/five.ts 2>&1)
run_case "C7 five parameters among generics, arrays and strings: reported once" \
  test "$(grep -c PARAM_COUNT <<<"$out")" -eq 1
run_case "C7 five parameters among generics, arrays and strings: counted as 5" \
  grep -q '5 parameters (max 4)' <<<"$out"
# The count starts at the ( of the declaration, never at the first ( of the
# line: a call of five arguments that holds a declaration of none is no
# finding, and a declaration of five after a call of one is counted as 5.
cat > params/call.ts <<'TS'
  return new Promise((resolve) => srv.listen(0, '::', 1, 2, () => resolve({ port, log, close: () => srv.close() })));
TS
cat > params/after-call.ts <<'TS'
  register(server, { handle: (a: string, b: number, c: Map<string, number>, d = [1, 2], e = ',') => a });
TS
out=$("$CHECKER" --files params/call.ts 2>&1)
run_case "C7 a call of five arguments holding a declaration of none: none reported" \
  test "$(grep -c PARAM_COUNT <<<"$out")" -eq 0
out=$("$CHECKER" --files params/after-call.ts 2>&1)
run_case "C7 a declaration of five after a call of two: counted as 5" \
  grep -q '5 parameters (max 4)' <<<"$out"

# Each declaration below has five parameters and must be counted as 5: a < of a
# comparison or of a channel of Go opens no generic, // is floor division and
# /* is text in Python, and a generic, a tuple or a string hides none of them.
mkdir -p params/five
printf '%s\n' 'def f(a=10 // 2, b=0, c=0, d=0, e=0):' '    pass' > params/five/floor.py
printf '%s\n' 'def f(a=1 < 2, b=0, c=0, d=0, e=0):' '    pass' > params/five/compare.py
printf '%s\n' 'def g():' '    """Reads the files' '    src/*.py, then more.' '    """' '' \
  'def f(self, a: Dict[str, int], b=(1, 2), c="x,y", d=1, e=2):' '    pass' > params/five/docstring.py
printf '%s\n' 'func f(a <-chan int, b int, c int, d int, e int) {}' > params/five/chan.go
printf '%s\n' 'function f(a, b = a < 0, c, d, e) {}' > params/five/compare.ts
printf '%s\n' 'fn g(a: HashMap<String, u32>, b: u8, c: (u8, u8), d: &str, e: u8) {}' > params/five/generic.rs
# Signatures over several lines, as a formatter writes long ones.
printf '%s\n' 'export function laneCount(' '  throughput: Throughput,' '  scenarios: number,' '  total: ShardLoad,' \
  '  groups: number,' '  plan: (count: number) => readonly ShardLoad[],' '): number {' '  return 0;' '}' > params/five/multiline.ts
printf '%s\n' 'const f = (' '  a: number,' '  b: Map<string, number>,' '  c = 1,' '  d = [1, 2],' '  e = ",",' '): void => {' '};' \
  > params/five/multiline-arrow.ts
for f in params/five/*; do
  out=$("$CHECKER" --files "$f" 2>&1)
  run_case "C7 five parameters ($f): counted as 5" grep -q '5 parameters (max 4)' <<<"$out"
done

# C8 A SCAN THAT STOPS GIVES NO VERDICT. The records are produced in a process
# substitution whose exit status was never read: a command that failed ended the
# scan, the files after it were never measured, and the summary said PASSED.
# Under a UTF-8 locale, tr of macOS failed so on a snippet of 80 bytes that cut a
# character. The snippet is now cut by bash in the C locale, with no pipe, and a
# scan that does not reach its end exits 2.
mkdir -p stop && ( cd stop && git init -q . ) >/dev/null 2>&1
{ printf 'export function f(): void { // %s\xc3\xa9\n' "$(printf 'x%.0s' {1..48})"
  for i in $(seq 1 61); do echo "  const v$i = $i;"; done
  echo "}"; } > stop/a.ts
seq 1 700 > stop/b.txt
( cd stop && git add a.ts b.txt ) >/dev/null 2>&1
utf8=$(locale -a 2>/dev/null | grep -i -m1 -E '^(C|en_US)\.utf-?8$')
if [[ -n "$utf8" ]]; then
  out=$(cd stop && LC_ALL="$utf8" FUNC_MAX=50 FILE_MAX=500 "$CHECKER" --full 2>&1); rc=$?
  run_case "C8 under $utf8, a snippet cut inside a character: both files measured" \
    test "$(grep -c '(error)' <<<"$out")" -eq 2 -a "$rc" -eq 1
else
  echo "SKIP: C8 under a UTF-8 locale: this host has none"
fi
# A detector that fails stops the scan: an awk on PATH that always fails.
mkdir -p failing && printf '#!/bin/sh\nexit 1\n' > failing/awk && chmod +x failing/awk
out=$(cd stop && PATH="$tmp/failing:$PATH" "$CHECKER" --full 2>&1); rc=$?
run_case "C8 a scan that stops on a failing command: exit 2" test "$rc" -eq 2
run_case "C8 a scan that stops on a failing command: no PASSED" bash -c '! grep -q PASSED <<<"$1"' _ "$out"
# A scan that stops after an error was found still blocks (exit 1): the hooks
# pass an exit of 2. The awk here fails only on the second file.
mkdir -p stop2 failing-late && ( cd stop2 && git init -q . ) >/dev/null 2>&1
{ echo "export function f(): void {"; for i in $(seq 1 61); do echo "  const v$i = $i;"; done; echo "}"; } > stop2/a.ts
echo "export const z = 1;" > stop2/z.ts
( cd stop2 && git add a.ts z.ts ) >/dev/null 2>&1
printf '#!/bin/sh\ncase "$*" in *z.ts*) exit 1 ;; esac\nexec %s "$@"\n' "$(command -v awk)" > failing-late/awk
chmod +x failing-late/awk
out=$(cd stop2 && PATH="$tmp/failing-late:$PATH" FUNC_MAX=50 "$CHECKER" --full 2>&1); rc=$?
run_case "C8 a scan that stops after an error: exit 1, no verdict" \
  bash -c 'test "$1" -eq 1 && grep -q "no verdict" <<<"$2"' _ "$rc" "$out"
mkdir -p norepo
out=$(cd norepo && GIT_CEILING_DIRECTORIES="$tmp" "$CHECKER" --full 2>&1); rc=$?
run_case "C8 --full where git lists no tree: exit 2, never an empty tree that passes" test "$rc" -eq 2

# C9 A NAMED PATH THAT DOES NOT EXIST IS REFUSED. Under zsh, an unquoted
# --files $FILES passes the whole list as one argument: the checker skipped that
# path as absent and said PASSED, having read nothing.
out=$(cd stop && "$CHECKER" --files "a.ts b.txt" 2>&1); rc=$?
run_case "C9 a list passed as one path: exit 2" test "$rc" -eq 2
run_case "C9 a list passed as one path: named in the error" grep -q 'no such file: a.ts b.txt' <<<"$out"
out=$(cd stop && "$CHECKER" --files a.ts gone.ts 2>&1); rc=$?
run_case "C9 an absent path beside a present one: exit 2" test "$rc" -eq 2
mkdir -p stop/dir
out=$(cd stop && "$CHECKER" --files dir 2>&1); rc=$?
run_case "C9 a directory is no file to judge, and no error: exit 0" test "$rc" -eq 0

echo "----------------------------------------"
echo "craftsmanship-checker suite: $PASS passed, $FAIL failed"
[[ $FAIL -eq 0 ]]
