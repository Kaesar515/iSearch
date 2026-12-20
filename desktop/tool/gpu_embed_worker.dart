import 'dart:convert';
import 'dart:io';

import 'package:intelligent_local_search/embedding_engine.dart';

Future<void> main(List<String> arguments) async {
  if (arguments.length != 3) exit(2);
  final engine = EmbeddingEngine.open(
    arguments[0],
    arguments[1],
    arguments[2],
    gpu: true,
  );
  try {
    stdout.writeln('ready');
    await stdout.flush();
    await for (final line
        in stdin.transform(utf8.decoder).transform(const LineSplitter())) {
      final text = jsonDecode(line) as String;
      if (utf8.encode(text).length > 4096) exit(2);
      stdout.writeln(jsonEncode(engine.embed(text)));
      await stdout.flush();
    }
  } finally {
    engine.close();
  }
}
