import 'dart:convert';

import 'package:html/parser.dart' as html;
import 'package:http/http.dart' as http;

String? dictionaryWord(String selection) {
  final word = selection.trim().toLowerCase();
  return word.length <= 80 &&
          RegExp(
            r"^[\p{L}\p{M}]+(?:[-'’][\p{L}\p{M}]+)*$",
            unicode: true,
          ).hasMatch(word)
      ? word
      : null;
}

String dictionaryLanguage(String language) {
  final base = language.toLowerCase().split(RegExp('[-_]')).first;
  return const {'it', 'en', 'de', 'es', 'fr', 'pt'}.contains(base)
      ? base
      : 'en';
}

Future<List<String>> lookupDictionary(String word, String language) async {
  final data = await _wikimediaJson(
    '${dictionaryLanguage(language)}.wiktionary.org',
    {'action': 'parse', 'page': word, 'prop': 'text', 'redirects': '1'},
    maxBytes: 512 * 1024,
  );
  final parse = data?['parse'];
  final body = parse is Map ? parse['text'] : null;
  return body is String ? dictionaryDefinitions(body) : [];
}

String? wikipediaTopic(String selection) {
  if (selection.length > 256) return null;
  final topic = selection.trim().replaceAll(RegExp(r'\s+'), ' ');
  return topic.runes.length <= 100 &&
          topic.split(' ').length <= 8 &&
          RegExp(
            r"^[\p{L}\p{M}\p{N}][\p{L}\p{M}\p{N} .'’\-–·]*$",
            unicode: true,
          ).hasMatch(topic) &&
          RegExp(r'\p{L}', unicode: true).hasMatch(topic)
      ? topic
      : null;
}

String _wikipediaHost(String language) {
  const supported = {
    'it',
    'en',
    'de',
    'es',
    'fr',
    'pt',
    'ja',
    'ko',
    'ru',
    'zh',
  };
  final base = language.toLowerCase().split(RegExp('[-_]')).first;
  return '${supported.contains(base) ? base : 'en'}.wikipedia.org';
}

Uri wikipediaSearchUrl(String topic, String language) =>
    Uri.https(_wikipediaHost(language), '/w/index.php', {'search': topic});

Future<({String title, String extract, Uri url})?> lookupWikipedia(
  String selection,
  String language,
) async {
  final topic = wikipediaTopic(selection);
  if (topic == null) return null;
  final host = _wikipediaHost(language);
  final data = await _wikimediaJson(host, {
    'action': 'query',
    'prop': 'extracts|pageprops',
    'ppprop': 'disambiguation',
    'titles': topic,
    'exintro': '1',
    'explaintext': '1',
    'exchars': '900',
    'redirects': '1',
  }, maxBytes: 32 * 1024);
  final query = data?['query'];
  final pages = query is Map ? query['pages'] : null;
  final page = pages is List ? pages.singleOrNull : null;
  if (page is! Map || page['missing'] == true) return null;
  final properties = page['pageprops'];
  if (properties is Map && properties.containsKey('disambiguation')) {
    return null;
  }
  final id = page['pageid'], title = page['title'], extract = page['extract'];
  if (id is! int ||
      id <= 0 ||
      title is! String ||
      title.trim().isEmpty ||
      extract is! String ||
      extract.trim().isEmpty) {
    return null;
  }
  return (
    title: title.trim(),
    extract: String.fromCharCodes(extract.trim().runes.take(1200)),
    url: Uri.https(host, '/', {'curid': '$id'}),
  );
}

Future<Map<String, dynamic>?> _wikimediaJson(
  String host,
  Map<String, String> parameters, {
  required int maxBytes,
}) async {
  final client = http.Client();
  try {
    final uri = Uri.https(host, '/w/api.php', {
      ...parameters,
      'format': 'json',
      'formatversion': '2',
    });
    final request = http.Request('GET', uri)
      ..followRedirects = false
      ..headers['User-Agent'] =
          'KMReader/1.0 (https://github.com/LeValue/KMReader-Porting)';
    final response = await client
        .send(request)
        .timeout(const Duration(seconds: 8));
    if (response.statusCode != 200) return null;
    final bytes = <int>[];
    await for (final chunk in response.stream.timeout(
      const Duration(seconds: 8),
    )) {
      if (bytes.length + chunk.length > maxBytes) return null;
      bytes.addAll(chunk);
    }
    final data = jsonDecode(utf8.decode(bytes));
    return data is Map<String, dynamic> ? data : null;
  } finally {
    client.close();
  }
}

List<String> dictionaryDefinitions(String htmlText) {
  final document = html.parse(htmlText);
  final results = <String>{};
  for (final item in document.querySelectorAll('ol > li')) {
    for (final nested in item.querySelectorAll('ul, ol, dl, sup, .reference')) {
      nested.remove();
    }
    final definition = item.text.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (definition.isEmpty) continue;
    results.add(String.fromCharCodes(definition.runes.take(500)));
    if (results.length == 6) break;
  }
  return results.toList();
}
