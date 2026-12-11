/// Uplink's automod (`js/src/automod.ts`, `automod/README.md`): whether a message is fine, held for review, or
/// blocked, and whether a name is one to show, worked out the same way on every device and in every Uplink library
/// from the lexicon in `automod/lexicon.json`. It is no language model: it reads words, after undoing the usual ways of
/// hiding them (look-alike letters, accents, digits for letters, letters spaced out, letters repeated), and weighs what
/// it finds. Swearing on its own is let through; slurs and hate are blocked; threats, targeted abuse and scams are
/// held for a moderator, who may then let them through.
///
/// Plain Dart with nothing but `dart:convert` and the lexicon's copy (`automod_lexicon.dart`), so the app and the relay
/// can carry these two files as they are. Text is read a code point at a time (`runes`), as the JavaScript reads it.
library;

import 'dart:convert';

import 'automod_lexicon.dart';

/// How hard the automod looks: off, only the worst blocked, the default, or more held and blocked. On the wire: its
/// name.
enum AutomodLevel { off, relaxed, standard, strict }

/// What becomes of a message: shown, held for a moderator, or not shown at all.
enum AutomodAction { allow, hold, block }

/// What a local model reviewing held messages may do: nothing, say what it thinks, or let through and take away.
enum AutomodAi { off, suggest, act }

/// A space's own lists hold this many words each, of up to this many characters (code points).
const automodWordsMost = 200, automodWordLength = 64;

/// A space's automod as its owner or an admin set it.
class AutomodRules {
  /// On unless an owner says otherwise: the standard level, names looked at, a local model only suggesting.
  const AutomodRules({
    this.level = AutomodLevel.standard,
    this.block = const [],
    this.hold = const [],
    this.names = true,
    this.ai = AutomodAi.suggest,
  });

  static const defaults = AutomodRules();

  final AutomodLevel level;

  /// Words or phrases of the space's own that are blocked, and that are held.
  final List<String> block;
  final List<String> hold;

  /// Whether names are looked at too: one that isn't fit is shown as "Member" and a few letters of the id.
  final bool names;
  final AutomodAi ai;

  /// On the wire: `{l, b, h, n, ai}`, in that order.
  Map<String, Object> toJson() => {'l': level.name, 'b': [...block], 'h': [...hold], 'n': names, 'ai': ai.name};

  /// Rules from the wire; what is missing or not understood is the default's. Words are trimmed, cut to
  /// [automodWordLength] code points, and the first [automodWordsMost] kept.
  static AutomodRules fromJson(Object? j) {
    final o = j is Map ? j : const {};
    List<String> words(Object? v) => [
          for (final w in v is List ? v : const [])
            if (w is String && _trim(w).isNotEmpty) String.fromCharCodes(_trim(w).runes.take(automodWordLength)),
        ].take(automodWordsMost).toList(growable: false);
    final l = o['l'], n = o['n'], ai = o['ai'];
    return AutomodRules(
      level: (l is String ? AutomodLevel.values.asNameMap()[l] : null) ?? defaults.level,
      block: words(o['b']),
      hold: words(o['h']),
      names: n is bool ? n : defaults.names,
      ai: (ai is String ? AutomodAi.values.asNameMap()[ai] : null) ?? defaults.ai,
    );
  }

  AutomodRules copyWith({AutomodLevel? level, List<String>? block, List<String>? hold, bool? names, AutomodAi? ai}) =>
      AutomodRules(
        level: level ?? this.level,
        block: block ?? this.block,
        hold: hold ?? this.hold,
        names: names ?? this.names,
        ai: ai ?? this.ai,
      );

  @override
  bool operator ==(Object other) =>
      other is AutomodRules &&
      other.level == level &&
      _sameList(other.block, block) &&
      _sameList(other.hold, hold) &&
      other.names == names &&
      other.ai == ai;

  @override
  int get hashCode => Object.hash(level, Object.hashAll(block), Object.hashAll(hold), names, ai);

  @override
  String toString() => 'AutomodRules(${jsonEncode(toJson())})';
}

bool _sameList(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// JavaScript's `String.prototype.trim`: its white space is Dart's but for U+0085, which Dart's `trim` takes off too.
String _trim(String s) {
  bool space(int c) =>
      c == 0x20 ||
      (c >= 0x09 && c <= 0x0d) ||
      c == 0xa0 ||
      c == 0x1680 ||
      (c >= 0x2000 && c <= 0x200a) ||
      c == 0x2028 ||
      c == 0x2029 ||
      c == 0x202f ||
      c == 0x205f ||
      c == 0x3000 ||
      c == 0xfeff;
  var a = 0, b = s.length;
  while (a < b && space(s.codeUnitAt(a))) {
    a++;
  }
  while (b > a && space(s.codeUnitAt(b - 1))) {
    b--;
  }
  return s.substring(a, b);
}

/// One thing found. [match] is the word found with its middle letters hidden, or the phrase as written. [category] is
/// one of `slur`, `hate`, `threat`, `selfharm`, `harassment`, `sexual`, `profanity`, `spam`, `custom`.
class AutomodReason {
  const AutomodReason(this.category, this.severity, this.match);
  final String category;
  final int severity;
  final String match;

  @override
  String toString() => 'AutomodReason($category, $severity, $match)';
}

/// What becomes of a message, and why.
class AutomodVerdict {
  const AutomodVerdict(this.action, this.severity, this.reasons);
  final AutomodAction action;

  /// 0 to 4: the worst found.
  final int severity;

  /// The worst first.
  final List<AutomodReason> reasons;

  @override
  String toString() => 'AutomodVerdict(${action.name}, $severity, $reasons)';
}

/// Whether a name is one to show, and if not, why.
class AutomodNameVerdict {
  const AutomodNameVerdict(this.ok, this.category, this.match);
  final bool ok;
  final String? category;
  final String? match;

  @override
  String toString() => 'AutomodNameVerdict($ok, $category, $match)';
}

// --- the lexicon ---------------------------------------------------------------------------------------------------

class _Term {
  _Term(this.t, this.c, this.s, this.x, this.n, this.suffixes) : pattern = t.contains(' ') ? t.split(' ') : null;
  final String t;
  final String c;
  final int s;

  /// Matched inside a word too.
  final bool x;

  /// How a name is looked at for it (`sub`, `word`); null: names aren't.
  final String? n;

  /// The suffixes a word may have after it: the lexicon's, and the term's own.
  final List<String> suffixes;

  /// A phrase's words; null for one word.
  final List<String>? pattern;
}

class _Combo {
  _Combo(this.all, this.none, this.c, this.s);
  final List<List<String>> all;
  final List<List<String>> none;
  final String c;
  final int s;
}

class _Lexicon {
  _Lexicon(Map<String, Object?> j)
      : levels = {
          for (final l in AutomodLevel.values)
            l: (hold: _int(_map(_map(j['levels'])[l.name])['hold']), block: _int(_map(_map(j['levels'])[l.name])['block'])),
        },
        drop = _ranges(j['drop']),
        breaks = _ranges(j['breaks']),
        symbols = (j['symbols'] as String).runes.toSet(),
        leet = _byCodePoint(j['leet']),
        homoglyphs = _byCodePoint(j['homoglyphs']),
        fold = _byCodePoint(j['fold']),
        suffixes = _strings(j['suffixes']),
        you = _strings(j['you']).toSet(),
        allow = _strings(j['allow']).toSet(),
        links = _int(_map(j['limits'])['links']),
        mentions = _int(_map(j['limits'])['mentions']),
        repeat = _int(_map(j['limits'])['repeat']),
        sets = {for (final e in _map(j['sets']).entries) e.key: _strings(e.value)},
        terms = [],
        combos = [] {
    for (final x in j['terms'] as List) {
      final t = _map(x), sx = t['sx'], n = t['n'];
      terms.add(_Term(
        t['t'] as String,
        t['c'] as String,
        _int(t['s']),
        t['x'] == true,
        n is String && n.isNotEmpty ? n : null,
        sx is List ? [...suffixes, ..._strings(sx)] : suffixes,
      ));
    }
    for (final x in j['combos'] as List) {
      final c = _map(x);
      List<List<String>> groups(Object? g) => [for (final w in g is List ? g : const []) _strings(w)];
      combos.add(_Combo(groups(c['all']), groups(c['none']), c['c'] as String, _int(c['s'])));
    }
  }

  final Map<AutomodLevel, ({int hold, int block})> levels;
  final List<(int, int)> drop, breaks;
  final Set<int> symbols;
  final Map<int, String> leet, homoglyphs, fold;
  final List<String> suffixes;
  final Set<String> you, allow;
  final int links, mentions, repeat;
  final Map<String, List<String>> sets;
  final List<_Term> terms;
  final List<_Combo> combos;

  static Map<String, Object?> _map(Object? v) => v is Map<String, Object?> ? v : const {};
  static int _int(Object? v) => v as int;
  static List<String> _strings(Object? v) => [for (final x in v as List) x as String];
  static List<(int, int)> _ranges(Object? v) => [
        for (final r in v as List) (_int((r as List)[0]), _int(r[1])),
      ];

  /// A table keyed by one character: by its code point (a key of more than one could never be looked up).
  static Map<int, String> _byCodePoint(Object? v) => {
        for (final e in _map(v).entries)
          if (e.key.runes.length == 1) e.key.runes.first: e.value as String,
      };
}

/// Read once, the first time it is needed.
final _Lexicon _lex = _Lexicon(jsonDecode(automodLexicon) as Map<String, Object?>);

// --- reading the words ---------------------------------------------------------------------------------------------

bool _within(int cp, List<(int, int)> ranges) {
  for (final (a, b) in ranges) {
    if (cp >= a && cp <= b) return true;
  }
  return false;
}

int _lower(int cp) {
  if (cp >= 0x41 && cp <= 0x5a) return cp + 0x20;
  if (cp >= 0x410 && cp <= 0x42f) return cp + 0x20;
  if (cp >= 0x400 && cp <= 0x40f) return cp + 0x50;
  if (cp >= 0x391 && cp <= 0x3a9 && cp != 0x3a2) return cp + 0x20;
  return cp;
}

/// Each character as it is compared: marks and invisible ones gone, wide ones narrow, accents off, lower case.
String _mapped(String text) {
  final out = <int>[];
  for (var cp in text.runes) {
    if (_within(cp, _lex.drop)) continue;
    if (cp >= 0xff01 && cp <= 0xff5e) cp -= 0xfee0;
    final f = _lex.fold[cp];
    if (f == null) {
      out.add(_lower(cp));
    } else {
      for (final c in f.runes) {
        out.add(_lower(c));
      }
    }
  }
  // As JavaScript's string does, a lone surrogate beside its other half (once what stood between went) makes a pair.
  return String.fromCharCodes(out);
}

bool _isSpace(int c) => c == 0x20 || c == 0x09 || c == 0x0a || c == 0x0d || c == 0x0c || c == 0x0b;

/// Each web address as the one word `httplink`, and how many there were.
(String, int) _linksOut(String s) {
  final text = StringBuffer();
  var links = 0;
  var i = 0;
  while (i < s.length) {
    if (s.startsWith('http://', i) || s.startsWith('https://', i) || s.startsWith('www.', i)) {
      var j = i;
      while (j < s.length && !_isSpace(s.codeUnitAt(j))) {
        j++;
      }
      text.write(' httplink ');
      links++;
      i = j;
    } else {
      text.write(s[i]);
      i++;
    }
  }
  return (text.toString(), links);
}

bool _isLatin(int cp) => cp >= 0x61 && cp <= 0x7a;
bool _isLetter(int cp) => _isLatin(cp) || cp >= 0xc0;

bool _tokenChar(int cp) {
  if (_isLatin(cp) || (cp >= 0x30 && cp <= 0x39)) return true;
  if (cp < 0x80) return _lex.symbols.contains(cp);
  return cp >= 0xc0 && !_within(cp, _lex.breaks);
}

/// A text as the automod reads it.
class _Read {
  _Read(this.tokens, this.joined, this.links, this.mentions);

  /// Its words, in order.
  final List<String> tokens;

  /// Letters written apart ("n i c e"), each run of three or more as one word.
  final List<String> joined;
  final int links;
  final int mentions;

  /// The words, then the joined ones.
  late final List<String> all = [...tokens, ...joined];
}

_Read _read(String text) {
  final (s, links) = _linksOut(_mapped(text));
  final raw = <String>[];
  final cur = <int>[];
  for (final cp in s.runes) {
    if (_tokenChar(cp)) {
      cur.add(cp);
    } else if (cur.isNotEmpty) {
      raw.add(String.fromCharCodes(cur));
      cur.clear();
    }
  }
  if (cur.isNotEmpty) raw.add(String.fromCharCodes(cur));
  var mentions = 0;
  final tokens = <String>[];
  for (var t in raw) {
    if (t.startsWith('@')) {
      while (t.startsWith('@')) {
        t = t.substring(1);
      }
      if (t.isEmpty) continue;
      mentions++;
    }
    final m = StringBuffer();
    if (t.runes.any(_isLatin)) {
      for (final c in t.runes) {
        m.write(_lex.homoglyphs[c] ?? _lex.leet[c] ?? String.fromCharCode(c));
      }
      tokens.add(m.toString());
    } else {
      for (final c in t.runes) {
        if (!_lex.symbols.contains(c)) m.write(String.fromCharCode(c));
      }
      if (m.isNotEmpty) tokens.add(m.toString());
    }
  }
  final joined = <String>[];
  var run = <String>[];
  void close() {
    if (run.length >= 3) joined.add(run.join());
    run = [];
  }

  for (final t in tokens) {
    final cps = t.runes;
    if (cps.length == 1 && _isLetter(cps.first)) {
      run.add(t);
    } else {
      close();
    }
  }
  close();
  return _Read(tokens, joined, links, mentions);
}

// --- matching ------------------------------------------------------------------------------------------------------

/// A word as runs of one letter: `niiiger` is n×1, i×3, g×1, e×1, r×1.
class _Runs {
  final chars = <int>[];
  final counts = <int>[];
  int get length => chars.length;
}

_Runs _runs(String s) {
  final r = _Runs();
  for (final c in s.runes) {
    if (r.chars.isNotEmpty && r.chars.last == c) {
      r.counts[r.counts.length - 1]++;
    } else {
      r.chars.add(c);
      r.counts.add(1);
    }
  }
  return r;
}

bool _fits(_Runs tr, int at, _Runs mr) {
  for (var k = 0; k < mr.length; k++) {
    if (tr.chars[at + k] != mr.chars[k] || tr.counts[at + k] < mr.counts[k]) return false;
  }
  return true;
}

/// [token] is [term], its letters repeated or not, with nothing after it but one of [suffixes].
bool _isWord(String token, String term, List<String> suffixes) {
  if (_lex.allow.contains(token)) return false;
  final tr = _runs(token), mr = _runs(term);
  if (tr.length < mr.length || !_fits(tr, 0, mr)) return false;
  final rest = <int>[];
  for (var k = mr.length; k < tr.length; k++) {
    for (var i = 0; i < tr.counts[k]; i++) {
      rest.add(tr.chars[k]);
    }
  }
  return rest.isEmpty || suffixes.contains(String.fromCharCodes(rest));
}

/// [term] is somewhere in [token], its letters repeated or not.
bool _holds(String token, String term) {
  if (_lex.allow.contains(token)) return false;
  final tr = _runs(token), mr = _runs(term);
  for (var i = 0; i + mr.length <= tr.length; i++) {
    if (_fits(tr, i, mr)) return true;
  }
  return false;
}

const _star = 0x2a;

/// [token] is [term] with some of its letters starred out ("n*gger"), two letters at least showing.
bool _starred(String token, String term) {
  if (!token.contains('*')) return false;
  final a = token.runes.toList(), b = term.runes.toList();
  if (a.length != b.length || a.where((c) => c != _star).length < 2) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != _star && a[i] != b[i]) return false;
  }
  return true;
}

bool _wordIs(String token, String p) {
  if (p == '*') return true;
  if (p.startsWith('{') && p.endsWith('}')) {
    return (_lex.sets[p.substring(1, p.length - 1)] ?? const []).any((w) => _isWord(token, w, _lex.suffixes));
  }
  return p.split('|').any((alt) => _isWord(token, alt, _lex.suffixes));
}

/// Where the words of [pattern] follow one another in [tokens]: the words found, or null.
String? _phraseAt(List<String> tokens, List<String> pattern) {
  for (var i = 0; i + pattern.length <= tokens.length; i++) {
    var all = true;
    for (var k = 0; k < pattern.length && all; k++) {
      all = _wordIs(tokens[i + k], pattern[k]);
    }
    if (all) return tokens.sublist(i, i + pattern.length).join(' ');
  }
  return null;
}

/// The middle letters of a word hidden: "n****r".
String _hidden(String word) {
  final c = word.runes.toList();
  return c.length <= 2 ? word : '${String.fromCharCode(c.first)}${'*' * (c.length - 2)}${String.fromCharCode(c.last)}';
}

/// A word or phrase of [t]'s found in [r], as it was found there, or null.
String? _found(_Read r, _Term t) {
  final pattern = t.pattern;
  if (pattern != null) return _phraseAt(r.tokens, pattern);
  for (final tok in r.all) {
    if (_isWord(tok, t.t, t.suffixes) || (t.x && _holds(tok, t.t)) || (t.s >= 3 && _starred(tok, t.t))) {
      return _hidden(t.t);
    }
  }
  return null;
}

/// One of a space's own words or phrases, read as a message's are.
String? _ownFound(_Read r, String word) {
  final w = _read(word).tokens;
  if (w.isEmpty) return null;
  if (w.length == 1) return r.all.any((tok) => _isWord(tok, w[0], _lex.suffixes)) ? _hidden(w[0]) : null;
  for (var i = 0; i + w.length <= r.tokens.length; i++) {
    var all = true;
    for (var k = 0; k < w.length && all; k++) {
      all = _isWord(r.tokens[i + k], w[k], const []);
    }
    if (all) return w.join(' ');
  }
  return null;
}

/// What becomes of [text] under [rules].
AutomodVerdict automodCheck(String text, [AutomodRules rules = AutomodRules.defaults]) {
  if (rules.level == AutomodLevel.off) return const AutomodVerdict(AutomodAction.allow, 0, []);
  final r = _read(text);
  final reasons = <AutomodReason>[];
  void add(String category, int severity, String match) {
    if (severity > 0) reasons.add(AutomodReason(category, severity, match));
  }

  for (final t in _lex.terms) {
    if (t.s <= 0) continue;
    final m = _found(r, t);
    if (m != null) add(t.c, t.s, m);
  }
  bool any(List<String> group) => r.tokens.any((tok) => group.any((w) => _isWord(tok, w, _lex.suffixes)));
  for (final combo in _lex.combos) {
    if (combo.all.every(any) && !combo.none.any(any)) add(combo.c, combo.s, 'scam');
  }
  if (r.links >= _lex.links) add('spam', 2, 'links');
  if (r.mentions >= _lex.mentions) add('spam', 3, 'mentions');
  final seen = <String, int>{};
  for (final tok in r.tokens) {
    if (tok.runes.length >= 2) seen[tok] = (seen[tok] ?? 0) + 1;
  }
  if (seen.values.any((n) => n >= _lex.repeat)) add('spam', 2, 'repeat');
  for (final (words, severity) in [(rules.hold, 3), (rules.block, 4)]) {
    for (final w in words) {
      final m = _ownFound(r, w);
      if (m != null) add('custom', severity, m);
    }
  }
  // Abuse aimed at someone ("you", "ur", an @mention) weighs one more, up to held.
  if (r.mentions > 0 || r.tokens.any(_lex.you.contains)) {
    for (var i = 0; i < reasons.length; i++) {
      final x = reasons[i];
      if (x.category == 'harassment' && x.severity < 3) reasons[i] = AutomodReason(x.category, x.severity + 1, x.match);
    }
  }
  // The worst first; of the same severity, in the order found (a stable sort: List.sort isn't one).
  for (var i = 1; i < reasons.length; i++) {
    final x = reasons[i];
    var j = i - 1;
    while (j >= 0 && reasons[j].severity < x.severity) {
      reasons[j + 1] = reasons[j];
      j--;
    }
    reasons[j + 1] = x;
  }
  final severity = reasons.isEmpty ? 0 : reasons.first.severity;
  final lv = _lex.levels[rules.level]!;
  final action = severity >= lv.block
      ? AutomodAction.block
      : severity >= lv.hold
          ? AutomodAction.hold
          : AutomodAction.allow;
  return AutomodVerdict(action, severity, List.unmodifiable(reasons));
}

/// Whether [name] is one to show under [rules].
AutomodNameVerdict automodCheckName(String name, [AutomodRules rules = AutomodRules.defaults]) {
  const fine = AutomodNameVerdict(true, null, null);
  if (rules.level == AutomodLevel.off || !rules.names) return fine;
  final r = _read(name);
  final whole = r.tokens.join();
  if (whole.isEmpty) return fine;
  bool hit(String t, String? how, List<String> sx) {
    final flat = t.split(' ').join();
    if (how == 'sub' && flat.runes.length >= 4) return _holds(whole, flat) || r.tokens.any((tok) => _holds(tok, flat));
    return r.tokens.any((tok) => _isWord(tok, flat, sx)) || _isWord(whole, flat, sx);
  }

  for (final t in _lex.terms) {
    if (t.n == null || t.t.contains('{')) continue;
    if (hit(t.t, t.n, t.suffixes)) return AutomodNameVerdict(false, t.c, _hidden(t.t.split(' ').join()));
  }
  for (final w in rules.block) {
    final flat = _read(w).tokens.join();
    if (flat.isNotEmpty && hit(flat, 'sub', _lex.suffixes)) return AutomodNameVerdict(false, 'custom', _hidden(flat));
  }
  return fine;
}

/// What a name not fit to show is shown as: "Member" and the first four characters of the id.
String automodStandIn(String id) => 'Member ${String.fromCharCodes(id.runes.take(4))}';
