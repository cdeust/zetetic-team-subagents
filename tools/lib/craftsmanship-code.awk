# craftsmanship-code.awk: the code of a line, for tools/lib/craftsmanship-detectors.sh.
# Loaded as text by that library and prepended to its awk programs; not a program on its own.
#
# Brace spans (FUNCTION, CLASS, NESTING) and parameter lists (PARAM_COUNT) are
# read from the CODE of each line: the contents of strings, characters,
# templates, comments and JS/TS regular expressions removed, so that a { or a ,
# there counts for nothing. A raw count let '{' keep a function open (never
# measured) and '}' close it at once (measured as 2 lines), and split
# `Record<string, string>` into two parameters. Two states outlive a line: an
# open block comment (craft_bc) and an open template or Rust string (craft_ml).
# A single quote opens a string in JS/TS/Python; elsewhere only a character
# literal ('{', '\n', '\u{7b}'), never a Rust lifetime. A / opens a regular
# expression in JS/TS where a value is expected, never after a value (x / 2).
function craft_code(s,   out, n, i, ch, nx, q, last) {
  out = ""; n = length(s); i = 1; q = ""; last = ""
  while (i <= n) {
    ch = substr(s, i, 1); nx = substr(s, i + 1, 1)
    if (craft_bc) { if (ch == "*" && nx == "/") { craft_bc = 0; i++ }; i++; continue }
    if (craft_ml != "" || q != "") {
      if (ch == "\\") i++
      else if (ch == craft_ml) craft_ml = ""
      else if (ch == q) q = ""
      i++; continue
    }
    if (ch == "/" && nx == "/") break
    if (ch == "#" && lang == "python") break
    if (ch == "/" && nx == "*") { craft_bc = 1; i += 2; continue }
    if (ch == "`" || (ch == "\"" && lang == "rust")) { craft_ml = ch; last = "s"; i++; continue }
    if (ch == "\"" || (ch == "'" && (lang == "js" || lang == "ts" || lang == "python"))) { q = ch; last = "s"; i++; continue }
    if (ch == "'" && craft_char_end(s, i) > 0) { i = craft_char_end(s, i) + 1; last = "s"; continue }
    if (ch == "/" && (lang == "js" || lang == "ts") && (last == "" || index("(,=:[!&|?{};+-*%<>~^", last) > 0)) {
      i = craft_regex_end(s, i) + 1; last = "s"; continue
    }
    out = out ch; if (ch != " " && ch != "\t") last = ch; i++
  }
  return out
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
