import 'dart:convert';
import 'dart:typed_data';

const _kStringSemanticFields = <String>{
  'short-id',
  'uuid',
  'password',
  'alterId',
};

// Quotes unquoted scalar values of fields whose leading zeros and digits must survive YAML
// parsing; quoted, flow and empty values stay untouched.
final RegExp _kFieldValuePattern = RegExp(
  '^([ \\t]*(?:-[ \\t]+)?(?:${_kStringSemanticFields.map(RegExp.escape).join('|')})[ \\t]*:)[ \\t]*'
  '([^\\s"\'#\\[\\{][^#\\r\\n]*?)[ \\t]*(#.*)?\$',
  multiLine: true,
);

String quoteKnownStringFields(String rawYaml) {
  return rawYaml.replaceAllMapped(_kFieldValuePattern, (match) {
    final prefix = match.group(1)!;
    final rawValue = match.group(2)!.trim();
    final comment = match.group(3);
    final escaped = rawValue.replaceAll('\\', '\\\\').replaceAll('"', '\\"');
    final quotedValue = '"$escaped"';
    return comment == null
        ? '$prefix $quotedValue'
        : '$prefix $quotedValue $comment';
  });
}

Uint8List quoteKnownStringFieldsInBytes(Uint8List bytes) {
  final decoded = utf8.decode(bytes, allowMalformed: true);
  final patched = quoteKnownStringFields(decoded);
  return Uint8List.fromList(utf8.encode(patched));
}
