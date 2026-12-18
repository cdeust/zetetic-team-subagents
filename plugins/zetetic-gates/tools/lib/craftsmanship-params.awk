# craftsmanship-params.awk: the parameters of the declarations of a line, for the
# PARAM_COUNT detector of tools/lib/craftsmanship-detectors.sh. Loaded as text by
# that library after craftsmanship-code.awk and prepended to its awk program; not
# a program on its own. Each function reads the code of a line, as craft_code
# gives it, and the language in lang.
# The ( of the next declaration from `from`, 0 when none: a named def/function/func/fn/method/sub, or
# `name = (...) =>` / `name: (...) =>`. Never the first ( of the line, a call that may hold it (issue #286). Its
# parentheses may close on a later line: the caller then gathers the lines until they do (pending). decl_arrow says
# which form it is, since only the second needs its => checked.
function next_decl(code, from,   rest, at, p, shut) {
  while (from <= length(code)) {
    rest = substr(code, from)
    if (!match(rest, /(^|[^A-Za-z0-9_])(def|function|func|fn|method|sub)[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\(|[A-Za-z_][A-Za-z0-9_$]*[[:space:]]*[:=][[:space:]]*\(/)) return 0
    at = from + RSTART - 1; p = at + RLENGTH - 1
    # The keyword form only when a keyword, a space and a name lead to the (: `fn = (` is an assignment.
    decl_arrow = (substr(code, at, RLENGTH) !~ /^([^A-Za-z0-9_])?(def|function|func|fn|method|sub)[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\($/)
    if (!decl_arrow) return p
    shut = closing(code, p)
    if (shut == 0 || is_arrow(code, shut)) return p
    from = p + 1
  }
  return 0
}
function closing(code, p,   k, d, c) {
  for (k = p; k <= length(code); k++) { c = substr(code, k, 1); if (c == "(") d++; else if (c == ")" && --d == 0) return k }
  return 0
}
# A parameter is a part of the ( ) at i between commas at depth 0 of < >, [ ] and { }: a comma of a generic
# type, a default value or a nested signature separates none; a destructured object or array is one
# parameter. A < opens a generic only right after a name (Map<), in a language that writes generics so:
# never a comparison (a < 0) nor a channel of Go (<-chan). => and -> close no <.
function count(code, i,   n,k,c,p,d,g,cur,real,angled) {
  n=length(code); d=0; g=0; cur=""; real=0; angled=(lang=="ts" || lang=="js" || lang=="rust" || lang=="swift")
  for(k=i;k<=n;k++){ c=substr(code,k,1); p=substr(code,k-1,1)
    if(c=="("){ d++; if(d==1) continue }
    else if(c==")"){ d--; if(d==0) break }
    else if((c=="<" && angled && p ~ /[A-Za-z0-9_]/) || c=="[" || c=="{") g++
    else if((c==">" && p!="=" && p!="-") || c=="]" || c=="}"){ if(g>0) g-- }
    if(d==1 && g==0 && c==","){ real+=is_param(cur); cur=""; continue }
    cur=cur c }
  return real+is_param(cur)
}
function is_param(p) { gsub(/^[[:space:]]+|[[:space:]]+$/,"",p); return (p!="" && p!="self" && p!="cls") }
# Whether the ) at shut is followed by =>, after an optional return type.
function is_arrow(code, shut) { return substr(code, shut + 1) ~ /^[[:space:]]*(:[^=;{]*)?=>/ }
# The parameters gathered over several lines (pend, from the line pline): 0 while they do not close; once they do,
# the declaration is counted at its first line, unless it is the second form without =>.
function pending(   shut, n) {
  shut = closing(pend, 1)
  if (shut == 0) return 0
  if (!parrow || is_arrow(pend, shut)) { n = count(pend, 1); if (n > max) printf "%d\t%d\t%s\n", pline, n, praw }
  pend = ""
  return 1
}
