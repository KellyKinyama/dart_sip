import 'action.dart';
import 'dispatcher.dart';
import 'predicate.dart';
import 'pseudo_var.dart';
import 'rule.dart';
import 'template.dart';

/// Error raised by [RouteScript.parse] on a malformed source. The
/// [offset] is a 0-based UTF-16 index into the source string; [line]
/// and [column] are 1-based for human-friendly reporting.
class ScriptError implements Exception {
  ScriptError(this.message, this.offset, this.line, this.column);
  final String message;
  final int offset;
  final int line;
  final int column;

  @override
  String toString() => 'ScriptError($line:$column): $message';
}

/// Compiles a Kamailio-flavoured routing script into a [RuleSet].
///
/// Grammar (informal):
///
/// ```
/// script    := { top_level }
/// top_level := rule | route_def
/// rule      := ('when' expr | 'default') block
/// route_def := 'route' IDENT block
/// block     := '{' { stmt ';' } '}'
/// expr      := or_expr
/// or_expr   := and_expr { '||' and_expr }
/// and_expr  := unary_expr { '&&' unary_expr }
/// unary_expr:= '!' unary_expr | primary
/// primary   := 'true' | 'false' | '(' expr ')'
///            | call_expr                       # e.g. has_header("X")
///            | comparison
/// comparison:= operand ( '==' | '!=' | '=~' ) operand
/// operand   := pseudo_var | string
/// pseudo_var:= '$' IDENT [ '(' ( IDENT | string ) ')' ]
/// stmt      := IDENT '(' [arg { ',' arg }] ')'
/// arg       := string | NUMBER | IDENT
/// ```
///
/// `=~` compiles its right-hand side as a Dart regular expression at
/// parse time. String literals support `\\`, `\"`, `\n`, `\r`, `\t`
/// escapes and `$var` interpolation (same grammar as [Template]).
///
/// `route NAME { ... }` defines a named block that can be invoked
/// from a rule body (or from another route) via `route(NAME);`.
/// Calls are inlined at parse time; cycles are rejected with a
/// [ScriptError].
abstract final class RouteScript {
  /// Parse [source]. [extraVarNames] is forwarded to embedded
  /// [Template]s so the script can reference custom pseudo-vars.
  /// [dispatchers] is the registry consulted when a script uses
  /// `dispatch(GROUP_ID)` — missing IDs produce a [ScriptError].
  static RuleSet parse(
    String source, {
    Set<String> extraVarNames = const {},
    Map<int, DispatcherGroup> dispatchers = const {},
  }) {
    final p = _Parser(source, extraVarNames, dispatchers);
    final rules = p.parseScript();
    return RuleSet(rules);
  }
}

// ---------------------------------------------------------------------------
// Tokeniser
// ---------------------------------------------------------------------------

enum _Tok {
  ident,
  number,
  string,
  dollar,
  lparen,
  rparen,
  lbrace,
  rbrace,
  comma,
  semicolon,
  bang,
  andand,
  oror,
  eq,
  neq,
  match,
  eof,
}

final class _Token {
  _Token(this.type, this.text, this.offset);
  final _Tok type;
  final String text;
  final int offset;
}

final class _Lexer {
  _Lexer(this.src);
  final String src;
  int pos = 0;

  ({int line, int column}) _lineCol(int off) {
    var line = 1;
    var col = 1;
    for (var i = 0; i < off && i < src.length; i++) {
      if (src.codeUnitAt(i) == 0x0A) {
        line++;
        col = 1;
      } else {
        col++;
      }
    }
    return (line: line, column: col);
  }

  Never _error(String msg, int off) {
    final lc = _lineCol(off);
    throw ScriptError(msg, off, lc.line, lc.column);
  }

  bool _isIdentStart(int c) =>
      (c >= 0x41 && c <= 0x5A) ||
      (c >= 0x61 && c <= 0x7A) ||
      c == 0x5F; // A-Z a-z _

  bool _isIdentCont(int c) =>
      _isIdentStart(c) || (c >= 0x30 && c <= 0x39) || c == 0x2D; // - allowed

  bool _isDigit(int c) => c >= 0x30 && c <= 0x39;

  void _skip() {
    while (pos < src.length) {
      final c = src.codeUnitAt(pos);
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D) {
        pos++;
      } else if (c == 0x23) {
        // '#' line comment
        while (pos < src.length && src.codeUnitAt(pos) != 0x0A) {
          pos++;
        }
      } else {
        break;
      }
    }
  }

  _Token next() {
    _skip();
    if (pos >= src.length) return _Token(_Tok.eof, '', pos);
    final start = pos;
    final c = src.codeUnitAt(pos);

    // Punctuation
    switch (c) {
      case 0x24: // $
        pos++;
        return _Token(_Tok.dollar, r'$', start);
      case 0x28:
        pos++;
        return _Token(_Tok.lparen, '(', start);
      case 0x29:
        pos++;
        return _Token(_Tok.rparen, ')', start);
      case 0x7B:
        pos++;
        return _Token(_Tok.lbrace, '{', start);
      case 0x7D:
        pos++;
        return _Token(_Tok.rbrace, '}', start);
      case 0x2C:
        pos++;
        return _Token(_Tok.comma, ',', start);
      case 0x3B:
        pos++;
        return _Token(_Tok.semicolon, ';', start);
      case 0x21:
        pos++;
        if (pos < src.length && src.codeUnitAt(pos) == 0x3D) {
          pos++;
          return _Token(_Tok.neq, '!=', start);
        }
        return _Token(_Tok.bang, '!', start);
      case 0x3D:
        pos++;
        if (pos < src.length && src.codeUnitAt(pos) == 0x3D) {
          pos++;
          return _Token(_Tok.eq, '==', start);
        }
        if (pos < src.length && src.codeUnitAt(pos) == 0x7E) {
          pos++;
          return _Token(_Tok.match, '=~', start);
        }
        _error('unexpected "="', start);
      case 0x26:
        pos++;
        if (pos < src.length && src.codeUnitAt(pos) == 0x26) {
          pos++;
          return _Token(_Tok.andand, '&&', start);
        }
        _error('expected "&&"', start);
      case 0x7C:
        pos++;
        if (pos < src.length && src.codeUnitAt(pos) == 0x7C) {
          pos++;
          return _Token(_Tok.oror, '||', start);
        }
        _error('expected "||"', start);
      case 0x22: // "
        return _readString(start);
    }

    if (_isDigit(c)) {
      while (pos < src.length && _isDigit(src.codeUnitAt(pos))) {
        pos++;
      }
      return _Token(_Tok.number, src.substring(start, pos), start);
    }
    if (_isIdentStart(c)) {
      while (pos < src.length && _isIdentCont(src.codeUnitAt(pos))) {
        pos++;
      }
      return _Token(_Tok.ident, src.substring(start, pos), start);
    }
    _error('unexpected character "${src[pos]}"', start);
  }

  _Token _readString(int start) {
    pos++; // opening "
    final sb = StringBuffer();
    while (true) {
      if (pos >= src.length) _error('unterminated string', start);
      final c = src.codeUnitAt(pos);
      if (c == 0x22) {
        pos++;
        return _Token(_Tok.string, sb.toString(), start);
      }
      if (c == 0x5C) {
        // \
        if (pos + 1 >= src.length) _error('dangling escape', pos);
        final n = src.codeUnitAt(pos + 1);
        switch (n) {
          case 0x5C:
            sb.write(r'\');
          case 0x22:
            sb.write('"');
          case 0x6E:
            sb.write('\n');
          case 0x72:
            sb.write('\r');
          case 0x74:
            sb.write('\t');
          case 0x24:
            // Keep \$ as literal '$$' so Template.parse treats it as escape.
            sb.write(r'$$');
          default:
            // Unknown escape: pass through literally (lets regex literals
            // like "\.example\.com" survive intact for use with =~).
            sb.writeCharCode(0x5C);
            sb.writeCharCode(n);
        }
        pos += 2;
      } else {
        sb.writeCharCode(c);
        pos++;
      }
    }
  }
}

// ---------------------------------------------------------------------------
// Parser
// ---------------------------------------------------------------------------

final class _Parser {
  _Parser(String src, this.extraVarNames, this.dispatchers)
    : lex = _Lexer(src) {
    _advance();
  }

  final _Lexer lex;
  final Set<String> extraVarNames;
  final Map<int, DispatcherGroup> dispatchers;
  final Map<String, List<Object>> _blocks = <String, List<Object>>{};
  late _Token cur;

  void _advance() {
    cur = lex.next();
  }

  Never _err(String msg, [int? off]) {
    final o = off ?? cur.offset;
    final lc = lex._lineCol(o);
    throw ScriptError(msg, o, lc.line, lc.column);
  }

  bool _accept(_Tok t) {
    if (cur.type == t) {
      _advance();
      return true;
    }
    return false;
  }

  _Token _expect(_Tok t, String label) {
    if (cur.type != t) _err('expected $label, got "${cur.text}"');
    final tok = cur;
    _advance();
    return tok;
  }

  List<Rule> parseScript() {
    final raw = <_RawRule>[];
    while (cur.type != _Tok.eof) {
      if (cur.type == _Tok.ident && cur.text == 'route') {
        _parseRouteDef();
      } else {
        raw.add(_parseRule());
      }
    }
    return [
      for (final r in raw)
        Rule(predicate: r.predicate, actions: _inline(r.items, <String>[])),
    ];
  }

  _RawRule _parseRule() {
    if (cur.type != _Tok.ident) _err('expected "when", "default" or "route"');
    final kw = cur.text;
    if (kw == 'when') {
      _advance();
      final pred = _parseExpr();
      final items = _parseBlock();
      return _RawRule(pred, items);
    }
    if (kw == 'default') {
      _advance();
      final items = _parseBlock();
      return _RawRule(Pred.always, items);
    }
    _err('expected "when", "default" or "route", got "$kw"');
  }

  void _parseRouteDef() {
    final off = cur.offset;
    _advance(); // 'route'
    if (cur.type != _Tok.ident) {
      _err('route definition expects an identifier name', off);
    }
    final name = cur.text;
    if (_blocks.containsKey(name)) {
      _err('duplicate route "$name"', off);
    }
    _advance();
    final items = _parseBlock();
    _blocks[name] = items;
  }

  List<Object> _parseBlock() {
    _expect(_Tok.lbrace, '"{"');
    final items = <Object>[];
    while (cur.type != _Tok.rbrace) {
      if (cur.type == _Tok.eof) _err('unterminated block (expected "}")');
      items.add(_parseStatement());
      _expect(_Tok.semicolon, '";"');
    }
    _expect(_Tok.rbrace, '"}"');
    return items;
  }

  Object _parseStatement() {
    if (cur.type != _Tok.ident) _err('expected statement keyword');
    final name = cur.text;
    final off = cur.offset;
    _advance();
    final args = _parseCallArgs();
    switch (name) {
      case 'forward':
        return _buildForward(args, off);
      case 'reply':
        return _buildReply(args, off);
      case 'drop':
        return _buildDrop(args, off);
      case 'set_header':
        return _buildSetHeader(args, off);
      case 'remove_header':
        return _buildRemoveHeader(args, off);
      case 'route':
        return _buildRouteCall(args, off);
      case 'dispatch':
        return _buildDispatch(args, off);
    }
    _err('unknown action "$name"', off);
  }

  _PendingCall _buildRouteCall(List<_Arg> args, int off) {
    if (args.length != 1 || args[0].kind != _ArgKind.ident) {
      _err('route(NAME) takes a single identifier', off);
    }
    return _PendingCall(args[0].ident, off);
  }

  DispatchSpec _buildDispatch(List<_Arg> args, int off) {
    if (args.length != 1 || args[0].kind != _ArgKind.number) {
      _err('dispatch(GROUP_ID) takes a single integer', off);
    }
    final id = args[0].number;
    final group = dispatchers[id];
    if (group == null) {
      _err('no dispatcher group registered for id $id', off);
    }
    return DispatchSpec(group);
  }

  List<ActionSpec> _inline(List<Object> items, List<String> stack) {
    final out = <ActionSpec>[];
    for (final it in items) {
      if (it is ActionSpec) {
        out.add(it);
      } else if (it is _PendingCall) {
        if (stack.contains(it.name)) {
          _err(
            'route call cycle: ${[...stack, it.name].join(" -> ")}',
            it.offset,
          );
        }
        final target = _blocks[it.name];
        if (target == null) {
          _err('unknown route "${it.name}"', it.offset);
        }
        out.addAll(_inline(target, [...stack, it.name]));
      }
    }
    return out;
  }

  List<_Arg> _parseCallArgs() {
    _expect(_Tok.lparen, '"("');
    final out = <_Arg>[];
    if (cur.type == _Tok.rparen) {
      _advance();
      return out;
    }
    out.add(_parseArg());
    while (_accept(_Tok.comma)) {
      out.add(_parseArg());
    }
    _expect(_Tok.rparen, '")"');
    return out;
  }

  _Arg _parseArg() {
    final tok = cur;
    switch (tok.type) {
      case _Tok.string:
        _advance();
        return _Arg.string(tok.text, tok.offset);
      case _Tok.number:
        _advance();
        return _Arg.number(int.parse(tok.text), tok.offset);
      case _Tok.ident:
        _advance();
        return _Arg.ident(tok.text, tok.offset);
      default:
        _err('expected argument');
    }
  }

  ForwardSpec _buildForward(List<_Arg> args, int off) {
    if (args.isEmpty || args.length > 3) {
      _err('forward(host[, port[, transport]]) takes 1-3 args', off);
    }
    final host = _argTemplate(args[0], 'forward host');
    int? port;
    String? tx;
    if (args.length >= 2) {
      if (args[1].kind != _ArgKind.number) {
        _err('forward port must be a number', args[1].offset);
      }
      port = args[1].number;
    }
    if (args.length == 3) {
      if (args[2].kind == _ArgKind.string) {
        tx = args[2].rawString;
      } else if (args[2].kind == _ArgKind.ident) {
        tx = args[2].ident;
      } else {
        _err('transport must be a string or identifier', args[2].offset);
      }
    }
    return ForwardSpec(host: host, port: port, transport: tx);
  }

  ReplySpec _buildReply(List<_Arg> args, int off) {
    if (args.isEmpty || args.length > 2) {
      _err('reply(code[, reason]) takes 1-2 args', off);
    }
    if (args[0].kind != _ArgKind.number) {
      _err('reply code must be a number', args[0].offset);
    }
    Template? reason;
    if (args.length == 2) {
      reason = _argTemplate(args[1], 'reply reason');
    }
    return ReplySpec(statusCode: args[0].number, reason: reason);
  }

  DropSpec _buildDrop(List<_Arg> args, int off) {
    if (args.length > 1) _err('drop([reason]) takes 0-1 args', off);
    if (args.isEmpty) return DropSpec();
    return DropSpec(_argTemplate(args[0], 'drop reason'));
  }

  SetHeaderSpec _buildSetHeader(List<_Arg> args, int off) {
    if (args.length != 2) {
      _err('set_header(name, value) takes exactly 2 args', off);
    }
    if (args[0].kind != _ArgKind.string) {
      _err('set_header name must be a string', args[0].offset);
    }
    final value = _argTemplate(args[1], 'set_header value');
    return SetHeaderSpec(name: args[0].rawString, value: value);
  }

  RemoveHeaderSpec _buildRemoveHeader(List<_Arg> args, int off) {
    if (args.length != 1) {
      _err('remove_header(name) takes exactly 1 arg', off);
    }
    if (args[0].kind != _ArgKind.string) {
      _err('remove_header name must be a string', args[0].offset);
    }
    return RemoveHeaderSpec(args[0].rawString);
  }

  Template _argTemplate(_Arg a, String what) {
    if (a.kind != _ArgKind.string) {
      _err('$what must be a string literal', a.offset);
    }
    try {
      return Template.parse(a.rawString, extraNames: extraVarNames);
    } on TemplateError catch (e) {
      _err('invalid template in $what: ${e.message}', a.offset);
    }
  }

  // -------------------- expressions --------------------

  Predicate _parseExpr() => _parseOr();

  Predicate _parseOr() {
    var left = _parseAnd();
    while (_accept(_Tok.oror)) {
      final right = _parseAnd();
      left = Pred.or([left, right]);
    }
    return left;
  }

  Predicate _parseAnd() {
    var left = _parseUnary();
    while (_accept(_Tok.andand)) {
      final right = _parseUnary();
      left = Pred.and([left, right]);
    }
    return left;
  }

  Predicate _parseUnary() {
    if (_accept(_Tok.bang)) {
      return Pred.not(_parseUnary());
    }
    return _parsePrimary();
  }

  Predicate _parsePrimary() {
    if (cur.type == _Tok.lparen) {
      _advance();
      final inner = _parseExpr();
      _expect(_Tok.rparen, '")"');
      return inner;
    }
    if (cur.type == _Tok.ident) {
      final name = cur.text;
      final off = cur.offset;
      if (name == 'true') {
        _advance();
        return Pred.always;
      }
      if (name == 'false') {
        _advance();
        return Pred.never;
      }
      // Call-style predicate.
      _advance();
      if (cur.type != _Tok.lparen) {
        _err('bare identifier "$name" not allowed in expression', off);
      }
      final args = _parseCallArgs();
      return _buildExprCall(name, args, off);
    }
    if (cur.type == _Tok.dollar || cur.type == _Tok.string) {
      return _parseComparison();
    }
    _err('expected expression, got "${cur.text}"');
  }

  Predicate _parseComparison() {
    final left = _parseOperand();
    final opTok = cur;
    if (opTok.type != _Tok.eq &&
        opTok.type != _Tok.neq &&
        opTok.type != _Tok.match) {
      _err('expected comparison operator (==, !=, =~)', opTok.offset);
    }
    _advance();
    final right = _parseOperand();
    return _buildComparison(left, opTok, right);
  }

  _Operand _parseOperand() {
    if (cur.type == _Tok.dollar) {
      final off = cur.offset;
      _advance();
      if (cur.type != _Tok.ident) _err('expected pseudo-var name after \$');
      final name = cur.text;
      _advance();
      String? arg;
      if (_accept(_Tok.lparen)) {
        if (cur.type == _Tok.string) {
          arg = cur.text;
        } else if (cur.type == _Tok.ident) {
          arg = cur.text;
        } else {
          _err('pseudo-var argument must be a string or identifier');
        }
        _advance();
        _expect(_Tok.rparen, '")"');
      }
      if (!isKnownPseudoVar(name) && !extraVarNames.contains(name)) {
        _err('unknown pseudo-var "\$$name"', off);
      }
      return _Operand.pseudoVar(name, arg, off);
    }
    if (cur.type == _Tok.string) {
      final tok = cur;
      _advance();
      return _Operand.literal(tok.text, tok.offset);
    }
    _err('expected pseudo-var or string');
  }

  Predicate _buildComparison(_Operand left, _Token op, _Operand right) {
    // We support: pseudoVar OP literal, literal OP pseudoVar,
    // literal OP literal (constant-folded), pseudoVar OP pseudoVar (rare —
    // not supported, fail).
    if (left.isVar && right.isLiteral) {
      return _comp(left, op, right.literal);
    }
    if (right.isVar && left.isLiteral) {
      return _comp(right, op, left.literal);
    }
    if (left.isLiteral && right.isLiteral) {
      final l = left.literal;
      final r = right.literal;
      final match = switch (op.type) {
        _Tok.eq => l == r,
        _Tok.neq => l != r,
        _Tok.match => RegExp(r).hasMatch(l),
        _ => false,
      };
      return match ? Pred.always : Pred.never;
    }
    _err('comparison must have at least one literal operand', op.offset);
  }

  Predicate _comp(_Operand vop, _Token op, String literal) {
    switch (op.type) {
      case _Tok.eq:
        return Pred.pseudoVarEquals(
          vop.varName,
          arg: vop.varArg,
          value: literal,
        );
      case _Tok.neq:
        return Pred.not(
          Pred.pseudoVarEquals(vop.varName, arg: vop.varArg, value: literal),
        );
      case _Tok.match:
        return Pred.pseudoVarMatches(
          vop.varName,
          arg: vop.varArg,
          pattern: RegExp(literal),
        );
      default:
        _err('internal: bad op', op.offset);
    }
  }

  Predicate _buildExprCall(String name, List<_Arg> args, int off) {
    switch (name) {
      case 'has_header':
        if (args.length != 1 || args[0].kind != _ArgKind.string) {
          _err('has_header("name") takes exactly 1 string arg', off);
        }
        return Pred.hasHeader(args[0].rawString);
      case 'source_address':
        if (args.length != 1 || args[0].kind != _ArgKind.string) {
          _err('source_address("ip") takes exactly 1 string arg', off);
        }
        return Pred.sourceAddress(args[0].rawString);
      case 'source_in_cidr':
        if (args.length != 1 || args[0].kind != _ArgKind.string) {
          _err('source_in_cidr("cidr") takes exactly 1 string arg', off);
        }
        try {
          return Pred.sourceInCidr(args[0].rawString);
        } on FormatException catch (e) {
          _err('source_in_cidr: ${e.message}', off);
        }
    }
    _err('unknown expression function "$name"', off);
  }
}

// ---------------------------------------------------------------------------
// Internal arg / operand structs
// ---------------------------------------------------------------------------

final class _RawRule {
  _RawRule(this.predicate, this.items);
  final Predicate predicate;
  final List<Object> items;
}

final class _PendingCall {
  _PendingCall(this.name, this.offset);
  final String name;
  final int offset;
}

enum _ArgKind { string, number, ident }

final class _Arg {
  _Arg.string(this.rawString, this.offset)
    : kind = _ArgKind.string,
      number = 0,
      ident = '';
  _Arg.number(this.number, this.offset)
    : kind = _ArgKind.number,
      rawString = '',
      ident = '';
  _Arg.ident(this.ident, this.offset)
    : kind = _ArgKind.ident,
      rawString = '',
      number = 0;
  final _ArgKind kind;
  final String rawString;
  final int number;
  final String ident;
  final int offset;
}

final class _Operand {
  _Operand.pseudoVar(this.varName, this.varArg, this.offset)
    : isVar = true,
      isLiteral = false,
      literal = '';
  _Operand.literal(this.literal, this.offset)
    : isVar = false,
      isLiteral = true,
      varName = '',
      varArg = null;
  final bool isVar;
  final bool isLiteral;
  final String varName;
  final String? varArg;
  final String literal;
  final int offset;
}
