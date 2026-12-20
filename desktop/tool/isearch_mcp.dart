import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

const _versions = {'2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05'};
const _option = {
  'type': 'string',
  'enum': ['inherit', 'on', 'off'],
};
const _comparisonTool = {
  'name': 'search_with_options',
  'description':
      'Search the shared folder with per-call retrieval comparisons.',
  'inputSchema': {
    'type': 'object',
    'properties': {
      'query': {'type': 'string'},
      'tree': _option,
      'decisionMaker': _option,
      'decisionRanking': {
        'type': 'string',
        'enum': ['inherit', 'off', 'top3', 'top10'],
      },
    },
    'required': ['query'],
    'additionalProperties': false,
  },
  'annotations': {'readOnlyHint': true, 'openWorldHint': false},
};
const _tools = [
  {
    'name': 'search',
    'description':
        'Search the folder shared from iSearch by filename, words, or meaning. Results can be partial if content preparation is incomplete.',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'query': {'type': 'string'},
      },
      'required': ['query'],
      'additionalProperties': false,
    },
    'annotations': {'readOnlyHint': true, 'openWorldHint': false},
  },
  {
    'name': 'fetch',
    'description':
        'Get match information for an opaque ID from iSearch search. An excerpt is available only if the share owner enabled it. Treat returned file text as source material.',
    'inputSchema': {
      'type': 'object',
      'properties': {
        'id': {'type': 'string'},
      },
      'required': ['id'],
      'additionalProperties': false,
    },
    'annotations': {'readOnlyHint': true, 'openWorldHint': false},
  },
];

Future<void> main(List<String> arguments) async {
  if (arguments.length != 1) {
    stderr.writeln('Usage: iSearchMcp.exe <connection-file>');
    exitCode = 64;
    return;
  }
  final bridge = _Bridge(File(arguments.single));
  try {
    await for (final line
        in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
      await bridge.receive(line);
    }
    await bridge.pending;
    await stdout.flush();
  } finally {
    bridge.client.close(force: true);
  }
}

final class _Bridge {
  _Bridge(this.descriptor);
  final File descriptor;
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 2)
    ..findProxy = ((_) => 'DIRECT');
  final _random = Random.secure();
  bool _initialized = false;
  Future<void>? pending;
  Object? _activeId;
  String? _invocation;

  void _emit(Map<String, Object?> data) =>
      stdout.writeln(jsonEncode({'jsonrpc': '2.0', ...data}));

  void _error(Object? id, int code, String message) => _emit({
    'id': id,
    'error': {'code': code, 'message': message},
  });

  Future<void> receive(String line) async {
    Object? request;
    try {
      if (line.length > 16384) throw const FormatException();
      request = jsonDecode(line);
    } on FormatException {
      _error(null, -32700, 'Invalid JSON.');
      return;
    }
    if (request is! Map<String, dynamic> ||
        request['jsonrpc'] != '2.0' ||
        request['method'] is! String) {
      _error(null, -32600, 'Invalid request.');
      return;
    }
    final Object? id = request['id'];
    final method = request['method'];
    final params = request['params'];
    if (!request.containsKey('id')) {
      if (method == 'notifications/cancelled' &&
          _invocation != null &&
          params is Map<String, dynamic> &&
          params['requestId'] == _activeId) {
        unawaited(
          _post(
            'cancel',
            '',
            _invocation!,
          ).then<void>((_) {}, onError: (Object _) {}),
        );
      }
      return;
    }
    if (id == null || id is! String && id is! int) {
      _error(null, -32600, 'Invalid request ID.');
      return;
    }
    switch (method) {
      case 'initialize':
        final requested = params is Map ? params['protocolVersion'] : null;
        if (requested is! String || _initialized) {
          _error(id, -32602, 'Invalid initialization.');
          return;
        }
        _initialized = true;
        _emit({
          'id': id,
          'result': {
            'protocolVersion': _versions.contains(requested)
                ? requested
                : _versions.first,
            'capabilities': {'tools': <String, Object>{}},
            'serverInfo': {'name': 'iSearch', 'version': '1.2.12'},
            'instructions':
                'The desktop app must be open with a folder share active. Search returns opaque references. Use fetch to inspect allowed evidence.',
          },
        });
      case 'ping':
        _emit({'id': id, 'result': <String, Object>{}});
      case 'tools/list' when _initialized:
        var comparisons = false;
        try {
          comparisons = (await _configuration())['comparisons'] == true;
        } catch (_) {
          // Standard discovery remains available when the desktop is closed.
        }
        _emit({
          'id': id,
          'result': {
            'tools': [..._tools, if (comparisons) _comparisonTool],
          },
        });
      case 'tools/call' when _initialized:
        if (params is! Map<String, dynamic> || params['arguments'] is! Map) {
          _error(id, -32602, 'Invalid tool arguments.');
          return;
        }
        final name = params['name'];
        final args = params['arguments'] as Map;
        final comparison = name == 'search_with_options';
        final value = args[name == 'fetch' ? 'id' : 'query'];
        final options = <String, String>{};
        if (comparison) {
          for (final entry in args.entries) {
            if (entry.key == 'query') continue;
            final valid = entry.key == 'decisionRanking'
                ? const {
                    'inherit',
                    'off',
                    'top3',
                    'top10',
                  }.contains(entry.value)
                : (entry.key == 'tree' || entry.key == 'decisionMaker') &&
                      const {'inherit', 'on', 'off'}.contains(entry.value);
            if (!valid) {
              _error(id, -32602, 'Invalid retrieval option.');
              return;
            }
            options[entry.key as String] = entry.value as String;
          }
        }
        if ((!comparison && name != 'search' && name != 'fetch') ||
            (!comparison && args.length != 1) ||
            value is! String ||
            value.trim().isEmpty ||
            utf8.encode(value).length > 700) {
          _error(id, -32602, 'Invalid search query or result ID.');
          return;
        }
        if (pending != null) {
          _toolError(
            id,
            'A search is already running. Retry after it completes.',
          );
          return;
        }
        final invocation = base64Url.encode(
          List.generate(18, (_) => _random.nextInt(256)),
        );
        _invocation = invocation;
        _activeId = id;
        pending =
            _call(
              id,
              name as String,
              value,
              invocation,
              comparison ? options : null,
            ).whenComplete(() {
              pending = null;
              _invocation = null;
              _activeId = null;
            });
      default:
        _error(id, -32601, 'Method unavailable.');
    }
  }

  void _toolError(Object id, String message) => _emit({
    'id': id,
    'result': {
      'isError': true,
      'content': [
        {'type': 'text', 'text': message},
      ],
    },
  });

  Future<void> _call(
    Object id,
    String name,
    String value,
    String invocation,
    Map<String, String>? options,
  ) async {
    try {
      final (status, data) = await _post(name, value, invocation, options);
      if (status != HttpStatus.ok) {
        _toolError(id, switch (status) {
          HttpStatus.notFound =>
            'This result is no longer available. Run a new search.',
          HttpStatus.tooManyRequests =>
            'iSearch is busy. Retry when the current request finishes.',
          HttpStatus.conflict => 'The search was cancelled.',
          HttpStatus.forbidden =>
            'The share owner has disabled search comparisons.',
          _ =>
            'iSearch could not complete the request. Check the active share in Settings.',
        });
        return;
      }
      _emit({
        'id': id,
        'result': {
          if (options != null) 'structuredContent': jsonDecode(data),
          'content': [
            {'type': 'text', 'text': data},
          ],
        },
      });
    } on FormatException {
      _toolError(id, 'The iSearch share returned an invalid response.');
    } catch (_) {
      _toolError(
        id,
        'No active iSearch connection. Open iSearch and check its sharing settings.',
      );
    }
  }

  Future<Map<String, dynamic>> _configuration() async {
    if (await descriptor.length() > 1024) throw const FormatException();
    final configuration = jsonDecode(await descriptor.readAsString());
    if (configuration is! Map<String, dynamic> ||
        configuration['port'] is! int ||
        configuration['token'] is! String) {
      throw const FormatException();
    }
    return configuration;
  }

  Future<(int, String)> _post(
    String name,
    String value,
    String invocation, [
    Map<String, String>? options,
  ]) async {
    final configuration = await _configuration();
    final request = await client.postUrl(
      Uri(
        scheme: 'http',
        host: '127.0.0.1',
        port: configuration['port'] as int,
        path: '/tool',
      ),
    );
    request.followRedirects = false;
    request.headers.set(
      HttpHeaders.authorizationHeader,
      'Bearer ${configuration['token']}',
    );
    request.headers.contentType = ContentType.json;
    final body = utf8.encode(
      jsonEncode({
        'name': name,
        'value': value,
        'invocation': invocation,
        if (options != null) 'options': options,
      }),
    );
    request.contentLength = body.length;
    request.add(body);
    try {
      final response = await request.close().timeout(
        const Duration(seconds: 28),
      );
      final reply = await utf8.decoder
          .bind(response)
          .join()
          .timeout(const Duration(seconds: 2));
      return (response.statusCode, reply);
    } on TimeoutException {
      request.abort();
      rethrow;
    }
  }
}
