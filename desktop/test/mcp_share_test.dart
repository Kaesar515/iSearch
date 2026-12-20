import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:intelligent_local_search/connector_search.dart';
import 'package:intelligent_local_search/content_worker.dart';
import 'package:intelligent_local_search/index_worker.dart';
import 'package:intelligent_local_search/mcp_share.dart';
import 'package:intelligent_local_search/metadata.dart';
import 'package:intelligent_local_search/windows_files.dart';
import 'package:path/path.dart' as p;

void main() {
  const bridge = String.fromEnvironment('ISEARCH_MCP_TEST_EXE');
  const runtime = String.fromEnvironment('ISEARCH_MCP_TEST_RUNTIME');

  test(
    'fetch identifies a visual match without a page or timestamp',
    () async {
      final workspace = Directory.current.createTempSync('.verify-mcp-visual-');
      addTearDown(() => workspace.deleteSync(recursive: true));
      final image = File(p.join(workspace.path, 'scene.png'))..createSync();
      final match = (
        path: image.path,
        size: 0,
        modified: image.statSync().modified.microsecondsSinceEpoch,
        kind: 'photo',
        locator: null,
        excerpt: null,
      );
      final share = await McpShare.start(
        profile: workspace.path,
        roots: [workspace.path],
        includeExcerpts: false,
        search: (_, _, _) async => (
          matches: <SharedMatch>[match],
          status: 'complete',
          retrieval: const <String, Object>{},
        ),
        current: (item) async => item == match,
        cancel: () {},
        log: (_, _, _, _) {},
        expired: () {},
      );
      addTearDown(share.close);
      final client = await _McpClient.start(bridge, share.descriptor.path);
      addTearDown(client.close);
      final results = await client.call('search', 'query', 'a photograph');
      final id = ((results['results'] as List).single as Map)['id'] as String;
      final evidence = await client.call('fetch', 'id', id);
      expect(evidence['text'], contains('Visual match'));
      expect(evidence['metadata']['evidenceKind'], 'photo');
    },
    skip: bridge.isEmpty || !Platform.isWindows,
  );

  test(
    'stdio MCP uses the app catalog and checks each result again',
    () async {
      final workspace = Directory.current.createTempSync('.verify-mcp-');
      addTearDown(() => workspace.deleteSync(recursive: true));
      final parent = Directory(p.join(workspace.path, 'catalog'))..createSync();
      final allowed = Directory(p.join(parent.path, 'Übung'))..createSync();
      final outside = Directory(p.join(parent.path, 'Übungen-unshared'))
        ..createSync();
      final visible = File(p.join(allowed.path, 'pup-guide.txt'))
        ..writeAsStringSync(
          'When teaching your puppy to sit, reward calm behavior. '
          'SYNTHETIC-EVIDENCE-650.',
        );
      File(
        p.join(outside.path, 'pup-unshared.txt'),
      ).writeAsStringSync('SYNTHETIC-EVIDENCE-650 outside the share.');
      File(
        p.join(allowed.path, 'Unicode-Zürich-العربية.txt'),
      ).writeAsStringSync('UNICODE-EVIDENCE-651 Grüße aus Zürich. العربية.');
      final hidden = File(p.join(allowed.path, 'pup-hidden.txt'))
        ..writeAsStringSync('SYNTHETIC-EVIDENCE-650 hidden inside the share.');
      expect(
        (await Process.run('attrib.exe', ['+h', hidden.path])).exitCode,
        0,
      );
      final platform = WindowsFiles();
      final scopes = [
        platform.select(allowed.path, includeHidden: true),
        platform.select(outside.path, includeHidden: false),
      ];
      final databasePath = p.join(workspace.path, 'metadata.sqlite');
      final metadata = MetadataSession(databasePath, platform);
      try {
        metadata.configure(scopes);
        await metadata.reconcile();
        metadata.setPaused(true);
      } finally {
        metadata.close();
      }
      final index = await IndexWorker.start(databasePath);
      addTearDown(index.close);
      final content = await ContentWorker.start(
        workspace.path,
        runtime,
        scopes,
        [],
      );
      addTearDown(content.close);
      await content.request<void>('processor', 'cpu');
      await content.request<void>('enable');
      final deadline = DateTime.now().add(const Duration(seconds: 45));
      ContentStatus state;
      do {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        state = await content.request<ContentStatus>('status');
        if (DateTime.now().isAfter(deadline))
          fail('Fixture indexing timed out.');
      } while (state.busy);
      expect(state.files, greaterThan(0));
      final semanticFixture = File(
        p.join(runtime, 'models', contentModelFile),
      ).existsSync();
      final log = <({String tool, String outcome, int elapsed, int count})>[];

      Future<McpShare> startShare({
        required bool excerpts,
        bool comparisons = false,
        bool all = false,
      }) => McpShare.start(
        profile: workspace.path,
        roots: all ? [allowed.path, outside.path] : [allowed.path],
        includeExcerpts: excerpts,
        allowComparisons: comparisons,
        search: (query, overrides, cancelled) => searchSharedFolder(
          index,
          content,
          all ? null : allowed.path,
          query,
          includeExcerpts: excerpts,
          overrides: overrides,
          cancelled: cancelled,
        ),
        current: (match) => sharedMatchIsCurrent(index, match),
        cancel: () => unawaited(
          content
              .request<void>('cancel-connector-search')
              .catchError((Object _) {}),
        ),
        log: (tool, outcome, elapsed, count) => log.add((
          tool: tool,
          outcome: outcome,
          elapsed: elapsed,
          count: count,
        )),
        expired: () {},
      );

      final private = await startShare(excerpts: false);
      addTearDown(private.close);
      final client = await _McpClient.start(bridge, private.descriptor.path);
      addTearDown(client.close);
      final tools = await client.ask('tools/list');
      expect((tools['tools'] as List).map((tool) => (tool as Map)['name']), [
        'search',
        'fetch',
      ]);
      expect(
        await client.call('search_with_options', 'query', 'guide', error: true),
        isEmpty,
      );
      final filenames = await client.call('search', 'query', 'pup');
      expect(filenames.toString(), contains('pup-guide.txt'));
      expect(filenames.toString(), isNot(contains('pup-hidden')));
      expect(filenames.toString(), isNot(contains('pup-unshared')));
      expect(filenames.toString(), isNot(contains(workspace.path)));
      final substring = await client.call('search', 'query', 'guide');
      expect(substring.toString(), contains('pup-guide.txt'));
      final exact = await client.call(
        'search',
        'query',
        'SYNTHETIC-EVIDENCE-650',
      );
      final item = (exact['results'] as List).first as Map;
      expect(item['title'], 'pup-guide.txt');
      expect(exact.toString(), isNot(contains('pup-hidden')));
      expect(exact.toString(), isNot(contains('pup-unshared')));
      final id = item['id'] as String;
      final fetched = await client.call('fetch', 'id', id);
      expect(fetched['text'], contains('line 1'));
      expect(fetched['text'], isNot(contains('SYNTHETIC-EVIDENCE-650')));
      if (semanticFixture) {
        const meaning = 'Wie trainiere ich einen jungen Hund?';
        final words = await content.request<ContentResults>('search', (
          SearchSpec(meaning, directory: allowed.path),
          false,
        ));
        expect(words.hits, isEmpty);
        final result = await client.call('search', 'query', meaning);
        expect(result.toString(), contains('pup-guide.txt'));
      }
      await private.close();
      expect(await private.descriptor.exists(), isFalse);
      expect(await client.call('fetch', 'id', id, error: true), isEmpty);

      final excerptShare = await startShare(excerpts: true, comparisons: true);
      addTearDown(excerptShare.close);
      final excerptClient = await _McpClient.start(
        bridge,
        excerptShare.descriptor.path,
      );
      addTearDown(excerptClient.close);
      final allowedTools = await excerptClient.ask('tools/list');
      expect(
        (allowedTools['tools'] as List).map((tool) => (tool as Map)['name']),
        ['search', 'fetch', 'search_with_options'],
      );
      for (final tree in [false, true]) {
        for (final decision in [false, true]) {
          final response = await excerptClient.call(
            'search_with_options',
            'query',
            'guide',
            options: {
              'tree': tree ? 'on' : 'off',
              'decisionMaker': decision ? 'on' : 'off',
            },
          );
          expect(response['retrieval']['treeRequested'], tree);
          expect(response['retrieval']['decisionMakerRequested'], decision);
          expect(response.toString(), isNot(contains('pup-unshared')));
        }
      }
      final settings = await content.request<ContentStatus>('status');
      expect(settings.searchModes, (
        tree: false,
        decisionMaker: false,
        decisionRanking: 0,
      ));
      expect(await excerptClient.call('fetch', 'id', id, error: true), isEmpty);
      final excerptResult = await excerptClient.call(
        'search',
        'query',
        'SYNTHETIC-EVIDENCE-650',
      );
      final exactComparison = await excerptClient.call(
        'search_with_options',
        'query',
        'SYNTHETIC-EVIDENCE-650',
      );
      expect(exactComparison['retrieval']['meaningBudgetMs'], 2000);
      expect(
        (exactComparison['results'] as List).first['title'],
        'pup-guide.txt',
      );
      if (semanticFixture) {
        final meaningComparison = await excerptClient.call(
          'search_with_options',
          'query',
          'Wie trainiere ich einen jungen Hund?',
        );
        expect(meaningComparison['retrieval']['meaningBudgetMs'], 8000);
      }
      final excerptId =
          ((excerptResult['results'] as List).first as Map)['id'] as String;
      final excerpt = await excerptClient.call('fetch', 'id', excerptId);
      expect(excerpt['text'], contains('SYNTHETIC-EVIDENCE-650'));
      final unicodeResult = await excerptClient.call(
        'search_with_options',
        'query',
        'Unicode-Zürich-العربية.txt',
      );
      final unicode = (unicodeResult['results'] as List).first as Map;
      expect(unicode['title'], 'Unicode-Zürich-العربية.txt');
      final unicodeEvidence = await excerptClient.call(
        'search',
        'query',
        'UNICODE-EVIDENCE-651',
      );
      final unicodeId =
          ((unicodeEvidence['results'] as List).first as Map)['id'] as String;
      expect(
        (await excerptClient.call('fetch', 'id', unicodeId))['text'],
        contains('Grüße aus Zürich. العربية.'),
      );
      visible.writeAsStringSync('The saved evidence has been replaced.');
      expect(
        await excerptClient.call('fetch', 'id', excerptId, error: true),
        isEmpty,
      );
      final allShare = await startShare(excerpts: false, all: true);
      addTearDown(allShare.close);
      final allClient = await _McpClient.start(
        bridge,
        allShare.descriptor.path,
      );
      addTearDown(allClient.close);
      final both = await allClient.call('search', 'query', 'pup');
      expect(both.toString(), contains('pup-guide.txt'));
      expect(both.toString(), contains('pup-unshared.txt'));
      expect(both.toString(), isNot(contains('pup-hidden.txt')));
      expect(
        log.any((entry) => entry.tool == 'search' && entry.count > 0),
        isTrue,
      );
      expect(
        log.any(
          (entry) => entry.tool == 'fetch' && entry.outcome == 'unavailable',
        ),
        isTrue,
      );
      print(
        'MCP stages: ${jsonEncode([
          for (final entry in log) {'tool': entry.tool, 'outcome': entry.outcome, 'elapsedMs': entry.elapsed},
        ])}',
      );
    },
    skip: bridge.isEmpty || !Platform.isWindows,
  );
}

final class _McpClient {
  _McpClient(this.process)
    : reader = StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );

  final Process process;
  final StreamIterator<String> reader;
  var _sequence = 0;

  static Future<_McpClient> start(String executable, String descriptor) async {
    final process = await Process.start(executable, [descriptor]);
    unawaited(process.stderr.drain<void>());
    final client = _McpClient(process);
    try {
      final result = await client.ask('initialize', {
        'protocolVersion': '2025-11-25',
        'capabilities': <String, Object>{},
        'clientInfo': {'name': 'iSearch test', 'version': '1'},
      });
      expect(result['protocolVersion'], '2025-11-25');
      process.stdin.writeln(
        '{"jsonrpc":"2.0","method":"notifications/initialized"}',
      );
      return client;
    } catch (_) {
      await client.close();
      rethrow;
    }
  }

  Future<Map<String, dynamic>> ask(
    String method, [
    Map<String, dynamic>? params,
  ]) async {
    final id = ++_sequence;
    process.stdin.writeln(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        if (params != null) 'params': params,
      }),
    );
    await process.stdin.flush();
    expect(
      await reader.moveNext().timeout(const Duration(seconds: 30)),
      isTrue,
    );
    final response = jsonDecode(reader.current) as Map<String, dynamic>;
    expect(response['id'], id);
    return response['result'] as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> call(
    String tool,
    String key,
    String value, {
    bool error = false,
    Map<String, String> options = const {},
  }) async {
    final result = await ask('tools/call', {
      'name': tool,
      'arguments': {key: value, ...options},
    });
    expect(result['isError'] == true, error);
    if (error) return {};
    final content = (result['content'] as List).single as Map;
    return jsonDecode(content['text'] as String) as Map<String, dynamic>;
  }

  Future<void> close() async {
    await process.stdin.close();
    await reader.cancel();
    await process.exitCode.timeout(
      const Duration(seconds: 3),
      onTimeout: () {
        process.kill();
        return 1;
      },
    );
  }
}
