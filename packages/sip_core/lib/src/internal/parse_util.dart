/// Internal scanner / splitter helpers used by the higher-level header
/// parsers (URI, Via, Address, Auth). These operate on `String` rather
/// than `Uint8List` because they run on already-extracted header values
/// where allocation pressure is far lower than on the wire path.
library;

/// Splits [s] on top-level occurrences of the single-character [sep],
/// ignoring occurrences nested inside:
///  - double-quoted strings (with `\` escape)
///  - angle-bracketed addr-spec `<...>`
///  - parenthesised comments `(...)`
///
/// Returns substrings *without* surrounding whitespace trimmed; callers
/// trim as needed.
List<String> splitTopLevel(String s, String sep) {
  assert(sep.length == 1);
  final out = <String>[];
  final sepCode = sep.codeUnitAt(0);
  var depthAngle = 0;
  var depthParen = 0;
  var inQuote = false;
  var start = 0;
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (inQuote) {
      if (c == 0x5C && i + 1 < s.length) {
        i++; // skip escaped char
        continue;
      }
      if (c == 0x22) inQuote = false;
      continue;
    }
    switch (c) {
      case 0x22: // "
        inQuote = true;
      case 0x3C: // <
        depthAngle++;
      case 0x3E: // >
        if (depthAngle > 0) depthAngle--;
      case 0x28: // (
        depthParen++;
      case 0x29: // )
        if (depthParen > 0) depthParen--;
      default:
        if (c == sepCode && depthAngle == 0 && depthParen == 0) {
          out.add(s.substring(start, i));
          start = i + 1;
        }
    }
  }
  out.add(s.substring(start));
  return out;
}

/// Find the first top-level occurrence of any of [needles] in [s],
/// honouring the same nesting rules as [splitTopLevel]. Returns -1 if
/// none is found.
int indexOfTopLevel(String s, List<int> needles, [int from = 0]) {
  var depthAngle = 0;
  var depthParen = 0;
  var inQuote = false;
  for (var i = from; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (inQuote) {
      if (c == 0x5C && i + 1 < s.length) {
        i++;
        continue;
      }
      if (c == 0x22) inQuote = false;
      continue;
    }
    // Needle match must be checked BEFORE we update nesting depth, so
    // that an opening `<` (or `(`) can itself be a needle.
    if (depthAngle == 0 && depthParen == 0 && needles.contains(c)) {
      return i;
    }
    switch (c) {
      case 0x22: // "
        inQuote = true;
      case 0x3C: // <
        depthAngle++;
      case 0x3E: // >
        if (depthAngle > 0) depthAngle--;
      case 0x28: // (
        depthParen++;
      case 0x29: // )
        if (depthParen > 0) depthParen--;
    }
  }
  return -1;
}

/// Strip surrounding double quotes from [s] and undo backslash escapes.
/// If [s] is not a quoted-string it is returned unchanged.
String unquoteIfQuoted(String s) {
  if (s.length < 2 || s.codeUnitAt(0) != 0x22) return s;
  if (s.codeUnitAt(s.length - 1) != 0x22) return s;
  final buf = StringBuffer();
  for (var i = 1; i < s.length - 1; i++) {
    final c = s.codeUnitAt(i);
    if (c == 0x5C && i + 1 < s.length - 1) {
      buf.writeCharCode(s.codeUnitAt(++i));
    } else {
      buf.writeCharCode(c);
    }
  }
  return buf.toString();
}

/// Trim ASCII LWS (space, tab, CR, LF) from both ends of [s].
String trimLws(String s) {
  var l = 0;
  var r = s.length;
  while (l < r) {
    final c = s.codeUnitAt(l);
    if (c == 0x20 || c == 0x09 || c == 0x0D || c == 0x0A) {
      l++;
    } else {
      break;
    }
  }
  while (r > l) {
    final c = s.codeUnitAt(r - 1);
    if (c == 0x20 || c == 0x09 || c == 0x0D || c == 0x0A) {
      r--;
    } else {
      break;
    }
  }
  return (l == 0 && r == s.length) ? s : s.substring(l, r);
}
