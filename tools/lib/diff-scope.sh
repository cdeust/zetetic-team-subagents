# shellcheck shell=bash
# The hook and both direct --staged commands use one frozen-index reader.
# The reader runs the requested checker(s) with --files in the snapshot.
ds_staged() {
  local root
  root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)" || exit 2
  exec bash "$root/hooks/run-python.sh" "$root/hooks/lib/staged_checks.py" "$root" "$PWD" "$1"
}

# Staged records: path:start-end,start-end;path:... . Encode delimiters
# in the same order as hooks/lib/staged_checks.py. Never expand globs.
# An absent record calls for a full check; an empty record (e.g. a prose
# deletion) has no new lines. A range ending in "-" reaches EOF.
# The scanner calls ds_touches once per prose line. Keep the current
# file's lookup in-process, without a subshell or path scan per line.
DS_TARGET=''
DS_RANGES='*'
ds_ranges_for() {
  DS_TARGET="$1"
  DS_RANGES='*'
  local target="$1" root="${ZETETIC_DIFF_ROOT:-}" record rest
  if [[ -n "$root" && "$target" == "$root"/* ]]; then
    target="${target#"$root"/}"
  fi
  target="${target//%/%25}"
  target="${target//:/%3A}"
  target="${target//;/%3B}"
  rest="${ZETETIC_DIFF_RANGES:-};"
  while [[ -n "$rest" ]]; do
    record="${rest%%;*}"
    rest="${rest#*;}"
    if [[ "${record%%:*}" == "$target" ]]; then
      DS_RANGES="${record#*:}"
      return 0
    fi
  done
  return 0
}

# Intersect the reported span with the ranges for this exact file.
ds_touches() {
  local target="$1" start="$2" end="${3:-$2}" ranges range from to
  [[ -n "${ZETETIC_DIFF_RANGES+set}" ]] || return 0
  [[ "$target" == "$DS_TARGET" ]] || ds_ranges_for "$target"
  [[ "$DS_RANGES" == '*' ]] && return 0
  # Bash arithmetic accepts expressions. Only bounded decimal integers may
  # enter it, and an invalid record must not suppress a finding.
  local decimal='^[0-9]{1,9}$'
  [[ "$start" =~ $decimal && "$end" =~ $decimal ]] || return 0
  start=$((10#$start)); end=$((10#$end))
  ranges="$DS_RANGES"
  [[ -n "$ranges" ]] || return 1
  [[ "$start" -gt "$end" ]] && { local swap="$start"; start="$end"; end="$swap"; }
  ranges+=","
  while [[ -n "$ranges" ]]; do
    range="${ranges%%,*}"
    ranges="${ranges#*,}"
    [[ "$range" == *-* ]] || return 0
    from="${range%%-*}"; to="${range#*-}"
    [[ "$from" =~ $decimal && ( -z "$to" || "$to" =~ $decimal ) ]] || return 0
    from=$((10#$from))
    if [[ -n "$to" ]]; then
      to=$((10#$to))
      [[ "$from" -le "$to" ]] || return 0
    fi
    [[ "$end" -ge "$from" && ( -z "$to" || "$start" -le "$to" ) ]] && return 0
  done
  return 1
}
