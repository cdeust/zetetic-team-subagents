# craftsmanship-code.awk: the code of a line, for tools/lib/craftsmanship-detectors.sh.
# Loaded as text by that library and prepended to its awk programs; not a program on its own.
#
# Brace spans (FUNCTION, CLASS, NESTING) and parameter lists (PARAM_COUNT) are
# read from the CODE of each line: the contents of strings, characters,
# templates, comments and JS/TS regular expressions removed, so that a { or a ,
# there counts for nothing. A raw count let '{' keep a function open (never
# measured) and '}' close it at once (measured as 2 lines), and split
# `Record<string, string>` into two parameters (issue #286).
# Two states outlive a line: an open block comment (craft_bc), and an open
# string that may span lines (craft_ml, its closing delimiter; craft_raw when
# no backslash escapes it). By language:
# - comments: # in Python; // and /* */ elsewhere (// is floor division in Python);
# - strings over lines: templates `...` (JS/TS), raw strings `...` (Go), "..." and
#   r#"..."# (Rust), triple-quoted strings (Python, and Swift for the double quote);
# - strings on one line: "..." elsewhere, and '...' in JS/TS/Python;
# - a single quote elsewhere opens only a character literal ('{', '\n',
#   '\u{7b}'), never a Rust lifetime ('a);
# - a / opens a JS/TS regular expression where a value is expected, never after
#   a value (x / 2, x++ / 2) nor after < or } (the tags </li> and {i} /> of JSX);
# - a quoted string whose line ends in a backslash goes on to the next line.
function craft_code(s,   out, n, i, ch, nx, q, last, prior, d) {
  out = ""; n = length(s); i = 1; q = ""; last = ""; prior = ""
  while (i <= n) {
    ch = substr(s, i, 1); nx = substr(s, i + 1, 1)
    if (craft_bc) { if (ch == "*" && nx == "/") { craft_bc = 0; i++ }; i++; continue }
    if (craft_ml != "") {
      if (ch == "\\" && !craft_raw) i++
      else if (substr(s, i, length(craft_ml)) == craft_ml) { i += length(craft_ml) - 1; craft_ml = "" }
      i++; continue
    }
    if (q != "") { if (ch == "\\") i++; else if (ch == q) q = ""; i++; continue }
    if (lang == "python") { if (ch == "#") break }
    else if (ch == "/" && nx == "/") break
    else if (ch == "/" && nx == "*") { craft_bc = 1; i += 2; continue }
    d = craft_ml_open(s, i)
    if (d != "") { i += length(craft_ml_text); craft_ml = d; last = "s"; continue }
    if (ch == "\"" || (ch == "'" && (lang == "js" || lang == "ts" || lang == "python"))) { q = ch; last = "s"; i++; continue }
    if (ch == "'" && craft_char_end(s, i) > 0) { i = craft_char_end(s, i) + 1; last = "s"; continue }
    if (ch == "/" && (lang == "js" || lang == "ts") && (last == "" || index("(,=:[!&|?{;+-*%>~^", last) > 0) && !(last != "" && index("+-", last) > 0 && prior == last)) {
      i = craft_regex_end(s, i) + 1; last = "s"; continue
    }
    out = out ch; if (ch != " " && ch != "\t") { prior = last; last = ch }; i++
  }
  # A quoted string whose line ends in a backslash goes on to the next line.
  if (q != "" && substr(s, n, 1) == "\\") { craft_ml = q; craft_raw = 0 }
  return out
}
# The closing delimiter of a string that may span lines and opens at i, "" when
# none. Sets craft_ml_text, the text that opens it, and craft_raw.
function craft_ml_open(s, i,   ch, t) {
  ch = substr(s, i, 1); t = substr(s, i, 3); craft_raw = 0; craft_ml_text = ch
  if ((lang == "python" && (t == "\"\"\"" || t == "'''")) || (lang == "swift" && t == "\"\"\"")) { craft_ml_text = t; return t }
  if (ch == "`") { craft_raw = (lang != "js" && lang != "ts"); return ch }
  if (lang != "rust") return ""
  if (ch == "\"") return ch
  if (ch == "r" && substr(s, i - 1, 1) !~ /[A-Za-z0-9_]/ && match(substr(s, i), /^r#*"/)) {
    craft_raw = 1; craft_ml_text = substr(s, i, RLENGTH)
    return "\"" substr(s, i + 1, RLENGTH - 2)
  }
  return ""
}
function craft_char_end(s, i,   k) {
  if (substr(s, i + 1, 1) == "\\") { k = index(substr(s, i + 3), "'"); return k > 0 ? i + 2 + k : 0 }
  return substr(s, i + 2, 1) == "'" ? i + 2 : 0
}
function craft_regex_end(s, i,   n, ch, cls) {
  n = length(s); cls = 0
  for (i++; i <= n; i++) {
    ch = substr(s, i, 1)
    if (ch == "\\") { i++; continue }
    if (cls) { if (ch == "]") cls = 0; continue }
    if (ch == "[") cls = 1
    else if (ch == "/") return i
  }
  return n
}
