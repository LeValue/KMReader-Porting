import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kmreader/features/reader/epub_dictionary.dart';

void main() {
  test('dictionary accepts one word and normalizes EPUB language tags', () {
    expect(dictionaryWord(' ÉLÈVE '), 'élève');
    expect(dictionaryWord('L’AMICA'), 'l’amica');
    expect(dictionaryWord('Una frase privata'), isNull);
    expect(dictionaryWord('42'), isNull);
    expect(dictionaryLanguage('it-IT'), 'it');
    expect(dictionaryLanguage('pt_BR'), 'pt');
    expect(dictionaryLanguage('unknown'), 'en');
  });

  test('definitions retain plain text without examples or references', () {
    expect(
      dictionaryDefinitions(
        '<ol><li>Prima <em>definizione</em><sup>1</sup>'
        '<ul><li>Esempio</li></ul></li><li>Seconda definizione</li></ol>',
      ),
      ['Prima definizione', 'Seconda definizione'],
    );
  });

  test('Wikipedia requests one bounded topic in the book language', () async {
    var requests = 0;
    await http.runWithClient(
      () async {
        expect(
          await lookupWikipedia(List.filled(9, 'text').join(' '), 'it'),
          isNull,
        );
        expect(await lookupWikipedia('https://example.com', 'it'), isNull);
        expect(requests, 0);
        final result = await lookupWikipedia(
          '  Leonardo\n da Vinci  ',
          'it-IT',
        );
        expect(result?.title, 'Leonardo da Vinci');
        expect(result?.extract, 'Introduzione.');
        expect(result?.url.toString(), 'https://it.wikipedia.org/?curid=42');
        expect(requests, 1);
      },
      () => MockClient((request) async {
        requests++;
        expect(request.url.host, 'it.wikipedia.org');
        expect(request.url.path, '/w/api.php');
        expect(request.url.queryParameters['titles'], 'Leonardo da Vinci');
        expect(request.url.queryParameters['exintro'], '1');
        expect(request.url.queryParameters['explaintext'], '1');
        expect(request.headers['authorization'], isNull);
        return http.Response(
          jsonEncode({
            'query': {
              'pages': [
                {
                  'pageid': 42,
                  'title': 'Leonardo da Vinci',
                  'extract': 'Introduzione.',
                },
              ],
            },
          }),
          200,
        );
      }),
    );
  });

  test(
    'Wikipedia skips ambiguous articles and builds a localized search link',
    () async {
      final result = await http.runWithClient(
        () => lookupWikipedia('Mercure', 'fr-FR'),
        () => MockClient(
          (_) async => http.Response(
            jsonEncode({
              'query': {
                'pages': [
                  {
                    'pageid': 13,
                    'title': 'Mercure',
                    'extract': 'Plusieurs sujets.',
                    'pageprops': {'disambiguation': ''},
                  },
                ],
              },
            }),
            200,
          ),
        ),
      );
      expect(result, isNull);
      final link = wikipediaSearchUrl('Saint-Étienne', 'fr-FR');
      expect(link.host, 'fr.wikipedia.org');
      expect(link.queryParameters['search'], 'Saint-Étienne');
    },
  );
}
