/// The single glob matcher shared by `browse --name` and `pull --filter`.
///
/// Supports `*` (any run, including empty) and `?` (any single char), anchored
/// over the whole input. Implemented as an iterative two-pointer match with
/// single-star backtracking — worst case O(pattern × input), never the
/// exponential regex backtracking a naive `*` → `.*` translation exposes to an
/// operator-supplied pattern like `*a*a*a*a*b` (and it keeps the two verbs'
/// filter semantics identical by construction).
library;

/// Whether glob [pattern] matches all of [input] (case-sensitive).
bool globMatch(String pattern, String input) {
  var p = 0, s = 0;
  var star = -1, mark = 0;
  while (s < input.length) {
    if (p < pattern.length &&
        (pattern[p] == '?' || pattern[p] == input[s])) {
      p++;
      s++;
    } else if (p < pattern.length && pattern[p] == '*') {
      star = p++;
      mark = s;
    } else if (star >= 0) {
      // Backtrack: let the last `*` swallow one more input char.
      p = star + 1;
      s = ++mark;
    } else {
      return false;
    }
  }
  while (p < pattern.length && pattern[p] == '*') {
    p++;
  }
  return p == pattern.length;
}
