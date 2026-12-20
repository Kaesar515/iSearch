import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'retrieval_modes.dart';

typedef SharedMatch = ({
  String path,
  int size,
  int modified,
  String? locator,
  String? excerpt,
  String? kind,
});
typedef SharedSearch = ({
  List<SharedMatch> matches,
  String status,
  Map<String, Object> retrieval,
});
typedef ShareSearch =
    Future<SharedSearch> Function(String, RetrievalOverrides, bool Function());

final class McpShare {
  McpShare._(
    this.roots,
    this.includeExcerpts,
    this.allowComparisons,
    this.descriptor,
    this._server,
    this._token,
    this._search,
    this._current,
    this._cancel,
    this._log,
  );

  final List<String> roots;
  final bool includeExcerpts;
  final bool allowComparisons;
  final File descriptor;
  final HttpServer _server;
  final String _token;
  final ShareSearch _search;
  final Future<bool> Function(SharedMatch) _current;
  final void Function() _cancel;
  final void Function(String tool, String outcome, int elapsedMs, int count)
  _log;
  final _issued = <String, SharedMatch>{};
  Timer? _expiry;
  String? _cancellationId;
  bool _cancelled = false;
  bool _closed = false;
  bool get active => !_closed;

  static Future<McpShare> start({
    required String profile,
    required List<String> roots,
    required bool includeExcerpts,
    bool allowComparisons = false,
    required ShareSearch search,
    required Future<bool> Function(SharedMatch) current,
    required void Function() cancel,
    required void Function(String, String, int, int) log,
    required void Function() expired,
  }) async {
    if (roots.isEmpty) throw ArgumentError('Select search locations to share.');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final random = Random.secure();
    String secret(int length) => base64Url
        .encode(List.generate(length, (_) => random.nextInt(256)))
        .replaceAll('=', '');
    final token = secret(32);
    final descriptor = File(p.join(profile, 'iSearch-MCP-${secret(12)}.json'));
    try {
      await descriptor.create(exclusive: true);
      await descriptor.writeAsString(
        jsonEncode({
          'port': server.port,
          'token': token,
          'comparisons': allowComparisons,
        }),
        flush: true,
      );
    } catch (_) {
      await server.close(force: true);
      rethrow;
    }
    final share = McpShare._(
      List.unmodifiable(roots),
      includeExcerpts,
      allowComparisons,
      descriptor,
      server,
      token,
      search,
      current,
      cancel,
      log,
    );
    server.listen(share._receive);
    share._expiry = Timer(const Duration(hours: 1), () {
      unawaited(share.close());
      expired();
    });
    return share;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _expiry?.cancel();
    _issued.clear();
    _cancel();
    await _server.close(force: true);
    try {
      await descriptor.delete();
    } on FileSystemException {
      // The stopped listener and discarded token invalidate this descriptor.
    }
  }

  bool _authorized(HttpRequest request) {
    final received = request.headers[HttpHeaders.authorizationHeader];
    if (received == null || received.length != 1) return false;
    final supplied = received.single;
    final expected = 'Bearer $_token';
    if (supplied.length != expected.length) return false;
    var difference = 0;
    for (var index = 0; index < expected.length; index++) {
      difference |= supplied.codeUnitAt(index) ^ expected.codeUnitAt(index);
    }
    return difference == 0;
  }

  Future<void> _receive(HttpRequest request) async {
    final response = request.response;
    response.headers.contentType = ContentType.json;
    void writeJson(Object value) =>
        response.add(utf8.encode(jsonEncode(value)));
    response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
    response.persistentConnection = false;
    var tool = '';
    var outcome = 'failed';
    var count = 0;
    final timer = Stopwatch()..start();
    try {
      if (_closed || !_authorized(request)) {
        response.statusCode = HttpStatus.unauthorized;
        return;
      }
      if (request.method != 'POST' ||
          request.uri.path != '/tool' ||
          request.contentLength < 1 ||
          request.contentLength > 4096) {
        response.statusCode = HttpStatus.badRequest;
        return;
      }
      final body = jsonDecode(
        await utf8.decoder
            .bind(request)
            .join()
            .timeout(const Duration(seconds: 2)),
      );
      if (body is! Map<String, dynamic> ||
          body['invocation'] is! String ||
          (body['invocation'] as String).length > 64) {
        response.statusCode = HttpStatus.badRequest;
        return;
      }
      if (_closed) return;
      if (body['name'] == 'cancel') {
        if (body['invocation'] == _cancellationId) {
          _cancelled = true;
          _cancel();
        }
        writeJson(const <String, Object>{});
        return;
      }
      if (_cancellationId != null) {
        response.statusCode = HttpStatus.tooManyRequests;
        return;
      }
      switch (body['name']) {
        case 'search':
        case 'search_with_options':
          final comparison = body['name'] == 'search_with_options';
          tool = comparison ? 'search_with_options' : 'search';
          if (comparison && !allowComparisons) {
            response.statusCode = HttpStatus.forbidden;
            return;
          }
          var overrides = const RetrievalOverrides();
          if (comparison) {
            final options = body['options'];
            if (options is! Map ||
                options.keys.any(
                  (key) =>
                      key != 'tree' &&
                      key != 'decisionMaker' &&
                      key != 'decisionRanking',
                )) {
              response.statusCode = HttpStatus.badRequest;
              return;
            }
            try {
              overrides = RetrievalOverrides.parse(options);
            } on FormatException {
              response.statusCode = HttpStatus.badRequest;
              return;
            }
          }
          final query = body['value'];
          if (query is! String ||
              query.trim().isEmpty ||
              utf8.encode(query.trim()).length > 700) {
            response.statusCode = HttpStatus.badRequest;
            return;
          }
          _cancellationId = body['invocation'] as String;
          _cancelled = false;
          final found = await _search(
            query.trim(),
            overrides,
            () => _closed || _cancelled,
          );
          final results = <Map<String, String>>[];
          for (final item in found.matches.take(12)) {
            if (_closed || _cancelled) break;
            if (!await _insideAndCurrent(item)) continue;
            if (_closed || _cancelled) break;
            final id = Hmac(sha256, utf8.encode(_token))
                .convert(
                  utf8.encode(
                    jsonEncode([
                      item.path,
                      item.size,
                      item.modified,
                      item.locator,
                      item.kind,
                    ]),
                  ),
                )
                .toString();
            if (_issued.length >= 192 && !_issued.containsKey(id)) {
              _issued.remove(_issued.keys.first);
            }
            _issued[id] = item;
            results.add({
              'id': id,
              'title': p.windows.basename(item.path),
              'url': 'https://isearch.invalid/results/$id',
            });
          }
          if (_closed || _cancelled) {
            outcome = 'cancelled';
            response.statusCode = HttpStatus.conflict;
            return;
          }
          count = results.length;
          outcome = found.status;
          writeJson({
            'results': results,
            'status': outcome,
            if (comparison) 'retrieval': found.retrieval,
            if (comparison) 'elapsedMs': timer.elapsedMilliseconds,
          });
        case 'fetch':
          tool = 'fetch';
          final id = body['value'];
          final item = id is String ? _issued[id] : null;
          _cancellationId = body['invocation'] as String;
          _cancelled = false;
          if (item == null ||
              !await _insideAndCurrent(item) ||
              _closed ||
              _cancelled) {
            outcome = 'unavailable';
            response.statusCode = HttpStatus.notFound;
            return;
          }
          final title = p.windows.basename(item.path);
          final excerpt = includeExcerpts ? item.excerpt : null;
          outcome = 'complete';
          count = 1;
          writeJson({
            'id': id,
            'title': title,
            'url': 'https://isearch.invalid/results/$id',
            'text':
                excerpt ??
                (item.locator == null
                    ? item.kind == 'photo'
                          ? 'Visual match. Open iSearch to see the photo.'
                          : 'Filename match. Open iSearch to see the file.'
                    : 'Match at ${item.locator}. Open iSearch to see the source.'),
            'metadata': {
              'source': 'iSearch',
              if (item.kind != null) 'evidenceKind': item.kind,
              if (item.locator != null) 'locator': item.locator,
            },
          });
        default:
          response.statusCode = HttpStatus.badRequest;
      }
    } on FormatException {
      response.statusCode = HttpStatus.badRequest;
    } catch (_) {
      response.statusCode = HttpStatus.internalServerError;
    } finally {
      if (tool.isNotEmpty) {
        _cancellationId = null;
        _log(tool, outcome, timer.elapsedMilliseconds, count);
      }
      try {
        await response.close();
      } catch (_) {
        // A client can disconnect or the share can close while a call is pending.
      }
    }
  }

  Future<bool> _insideAndCurrent(SharedMatch match) {
    final path = match.path.toLowerCase();
    if (p.windows.normalize(match.path) != match.path ||
        !roots.any((root) => p.windows.isWithin(root.toLowerCase(), path))) {
      return Future.value(false);
    }
    return _current(match);
  }
}
