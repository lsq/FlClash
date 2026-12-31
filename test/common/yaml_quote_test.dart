import 'dart:convert';
import 'dart:typed_data';

import 'package:fl_clash/common/yaml_quote.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('quotes unquoted values of string-semantic fields', () {
    const source = '''
proxies:
  - name: test
    type: ss
    password: 0123
    plugin-opts:
      short-id: 08
  - name: other
    uuid: 001234
    alterId: 08 # keep the comment
''';

    final result = quoteKnownStringFields(source);

    expect(result, contains('password: "0123"'));
    expect(result, contains('short-id: "08"'));
    expect(result, contains('uuid: "001234"'));
    expect(result, contains('alterId: "08" # keep the comment'));
  });

  test('leaves quoted, flow and empty values alone', () {
    const source = '''
password: "0123"
uuid: '001234'
short-id: [01, 02]
alterId:
''';

    expect(quoteKnownStringFields(source), source);
  });

  test('works on bytes', () {
    final result = quoteKnownStringFieldsInBytes(
      Uint8List.fromList(utf8.encode('short-id: 08\n')),
    );

    expect(utf8.decode(result), 'short-id: "08"\n');
  });
}
