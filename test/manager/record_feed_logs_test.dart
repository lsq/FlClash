import 'package:fl_clash/core/api/dto.dart';
import 'package:fl_clash/manager/record_feed.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const entries = [
    LogEntry(level: 'info', time: 1, text: 'hello'),
    LogEntry(
      level: 'info',
      time: 2,
      text: '[profile script] s.js: info: hidden',
    ),
    LogEntry(
      level: 'info',
      time: 3,
      text: '[APP] [profile script] s.js: info: also hidden',
    ),
  ];

  test('hides profile script logs by default', () {
    expect(visibleCoreLogs(entries, showScriptLogs: false), [
      const LogEntry(level: 'info', time: 1, text: 'hello'),
    ]);
  });

  test('shows profile script logs when enabled', () {
    expect(visibleCoreLogs(entries, showScriptLogs: true), entries);
  });
}
