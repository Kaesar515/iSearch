import 'package:path/path.dart' as p;

import 'content_source.dart';
import 'media_formats.dart';

/// Small, auditable equivalents used to retrieve candidate evidence. The
/// original query still goes to the embedding model and exact word search.
final class QueryRelevance {
  QueryRelevance(String query) : _query = query, _terms = _tokens(query) {
    final normalized = _terms.join(' ');
    if (_terms.any(_citizenship.contains)) {
      _concept = _citizenship;
    } else if (normalized.contains('residence permit') ||
        _terms.any(_residence.contains)) {
      _concept = _residence;
    }
    photo = _terms.any(_photo.contains);
  }

  static const _citizenship = {
    'citizenship',
    'naturalization',
    'naturalisation',
    'einbürgerung',
    'einbuergerung',
    'staatsangehörigkeit',
    'staatsangehoerigkeit',
  };
  static const _residence = {
    'aufenthaltstitel',
    'aufenthaltserlaubnis',
    'niederlassungserlaubnis',
    'residence permit',
  };
  static const _photo = {
    'photo',
    'photos',
    'portrait',
    'headshot',
    'image',
    'picture',
    'drawing',
    'screenshot',
    'foto',
    'passfoto',
    'passbild',
    'porträt',
    'bild',
    'zeichnung',
  };
  static const _general = {
    'a',
    'an',
    'the',
    'of',
    'for',
    'in',
    'on',
    'show',
    'find',
    'and',
    'with',
    'without',
    'about',
    'document',
    'file',
    'form',
    'application',
    'ein',
    'eine',
    'der',
    'die',
    'das',
    'mit',
    'ohne',
    'für',
    'auf',
    'zum',
    'zu',
    'und',
    'antrag',
    'datei',
    'formular',
    'dokument',
  };
  static final _word = RegExp(r'[\p{L}\p{N}]+', unicode: true);
  static final _camel = RegExp(r'([a-z0-9])([A-Z])');
  static final _acronym = RegExp(r'^[A-Z]{2,6}$');
  static List<String> _tokens(String value) => _word
      .allMatches(
        value.replaceAllMapped(_camel, (m) => '${m[1]} ${m[2]}').toLowerCase(),
      )
      .map((match) => match[0]!)
      .toList();

  final String _query;
  final List<String> _terms;
  Set<String> _concept = const {};
  late final bool photo;
  late final Set<String> _strongTerms = _terms
      .where(
        (term) =>
            term.length >= 3 &&
            !_general.contains(term) &&
            !_photo.contains(term),
      )
      .map(_stem)
      .toSet();
  late final Set<String> _acronyms = _word
      .allMatches(_query)
      .map((match) => match[0]!)
      .where(_acronym.hasMatch)
      .map((term) => term.toLowerCase())
      .where((term) => !_general.contains(term))
      .toSet();

  static String _stem(String term) => term.length > 4 && term.endsWith('s')
      ? term.substring(0, term.length - 1)
      : term;

  Iterable<String> get recallTerms sync* {
    yield* _concept;
    if (_terms.length >= 2 && _terms.length <= 18) yield* _acronyms.take(2);
  }

  String? get titleAnchor => _acronyms.firstOrNull;

  String get visualPrompt {
    // Keep details for open-ended requests. These short German portrait
    // phrases have a validated equivalent in the existing visual model.
    const portraitWords = {
      'passfoto',
      'passbild',
      'mit',
      'einem',
      'gesicht',
      'vor',
      'neutralem',
      'einfarbigem',
      'hintergrund',
      'ein',
      'suche',
    };
    if ((_terms.contains('passfoto') || _terms.contains('passbild')) &&
        _terms.every(portraitWords.contains)) {
      return _terms.contains('hintergrund')
          ? 'passport-style headshot of a person against a plain background'
          : 'passport-style headshot photograph';
    }
    return _query;
  }

  double titleBoost(String path) {
    final title = p.windows.basenameWithoutExtension(path);
    final names = _tokens(title);
    final tokens = names.map(_stem).toSet();
    final overlap = tokens.intersection(_strongTerms).length;
    var score = overlap == 0 ? 0.0 : .018 * overlap / _strongTerms.length;
    if (tokens.any(_acronyms.contains) && _strongTerms.isNotEmpty)
      score += .024;
    if (names.any(_concept.contains) ||
        _concept.contains('residence permit') &&
            names.join(' ').contains('residence permit')) {
      score += .030;
    }
    if (photo && MediaFormats.kindOf(path) == MediaKind.photo) {
      score += .010;
      if (names.any(_photo.contains)) score += .010;
    }
    if (!photo &&
        overlap > 0 &&
        (_terms.join(' ').contains('class diagram') ||
            _terms.contains('klassendiagramm')) &&
        ContentSource.extensions.contains(
          p.windows.extension(path).toLowerCase(),
        )) {
      score += overlap >= 3 && tokens.any(_acronyms.contains) ? .035 : .010;
    }
    if (_terms.contains('with') &&
        !_terms.contains('without') &&
        tokens.contains('without') &&
        overlap > 0)
      score -= .018;
    return score;
  }
}
