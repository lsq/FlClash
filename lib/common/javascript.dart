import 'dart:convert';

import 'package:fl_clash/common/constant.dart';
import 'package:fl_clash/common/exception.dart';
import 'package:fl_clash/common/print.dart';
import 'package:fl_clash/common/provider_reader.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/clash_config.dart';
import 'package:fl_clash/models/config.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/state.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:rust_api/rust_api.dart';

const _scriptLogsKey = '__flclash_script_logs';

typedef ScriptEvaluator =
    Future<String> Function({
      required String script,
      required String config,
      String? proxy,
    });

@visibleForTesting
ScriptEvaluator scriptEvaluator = evaluateScript;

Future<Map<String, dynamic>> handleEvaluate(
  String scriptContent,
  Map<String, dynamic> config, {
  required ProviderReader read,
}) async {
  if (config['proxy-providers'] == null) {
    config['proxy-providers'] = {};
  }
  final String result;
  try {
    result = await scriptEvaluator(
      script: scriptContent,
      config: json.encode(config),
      proxy: _resolveScriptProxy(read),
    );
  } catch (e) {
    throw MessageException(e.toString());
  }
  final scriptResult = _decodeScriptResult(result);
  if (scriptResult.logs.isNotEmpty) {
    _reportScriptLogs(
      scriptResult.logs,
      enabled: read(appSettingProvider).scriptConsoleLogs,
    );
  }
  return scriptResult.config;
}

/// What a target can name once [scriptContent] has run over [config].
Future<ClashConfig> evaluateOutbounds(
  String scriptContent,
  Map<String, dynamic> config, {
  required ProviderReader read,
  required bool logScriptConsole,
}) async {
  final input = await compute(_encodeConfig, config);
  final String result;
  try {
    result = await scriptEvaluator(
      script: scriptContent,
      config: input,
      proxy: _resolveScriptProxy(read),
    );
  } catch (e) {
    throw MessageException(e.toString());
  }
  final output = await compute(_outboundsOf, result);
  _reportScriptLogs(output.logs, enabled: logScriptConsole);
  return output.config;
}

String _encodeConfig(Map<String, dynamic> config) => json.encode({
  ...config,
  'proxy-providers': config['proxy-providers'] ?? {},
});

({ClashConfig config, List<String> logs}) _outboundsOf(String result) {
  final (:config, :logs) = _decodeScriptResult(result);
  List<Map<String, Object?>> outbounds(Object? items) => [
    if (items is List)
      for (final item in items)
        if (item is Map) {'name': item['name'], 'type': item['type']},
  ];
  final rules = config['rules'];
  return (
    config: ClashConfig.fromJson({
      'proxies': outbounds(config['proxies']),
      'proxy-groups': outbounds(config['proxy-groups']),
      'rules': [
        if (rules is List)
          for (final rule in rules)
            if (rule is String &&
                rule.split(',').first.trim().toUpperCase() ==
                    RuleAction.MATCH.value)
              rule,
      ],
    }),
    logs: logs,
  );
}

({Map<String, dynamic> config, List<String> logs}) _decodeScriptResult(
  String result,
) {
  final decoded = json.decode(result);
  if (decoded is! Map<String, dynamic>) {
    throw const MessageException(
      'script did not return a configuration object',
    );
  }
  final rawLogs = decoded.remove(_scriptLogsKey);
  return (
    config: decoded,
    logs: [
      if (rawLogs is List)
        for (final line in rawLogs)
          if (line is String) line,
    ],
  );
}

void _reportScriptLogs(List<String> logs, {required bool enabled}) {
  if (!enabled) return;
  for (final line in logs) {
    final separator = line.indexOf('\t');
    final level = separator < 0 ? 'log' : line.substring(0, separator);
    final message = separator < 0 ? line : line.substring(separator + 1);
    commonPrint.log(
      '[script:$level] $message',
      logLevel: switch (level) {
        'warn' => LogLevel.warning,
        'error' => LogLevel.error,
        'debug' || 'trace' => LogLevel.debug,
        _ => LogLevel.info,
      },
    );
  }
}

/// Mirrors `FlClashHttpOverrides.findProxyForReader`: fetch() inside a
/// profile script must go through mihomo's own mixed port whenever the core
/// (and possibly TUN) is active, otherwise a raw socket opened by the script
/// engine gets captured and aborted by the device's own tunnel routes.
String? _resolveScriptProxy(ProviderReader read) {
  final isStart = read(isStartProvider);
  final suspend = read(suspendProvider);
  if (!isStart || suspend) return null;
  final mixedPort = read(
    patchClashConfigProvider.select((state) => state.mixedPort),
  );
  final credentials = read(
    networkSettingProvider.select((state) => state.authentication),
  ).credentials;
  return Uri(
    scheme: 'http',
    userInfo: credentials.isNotEmpty ? credentials.first : null,
    host: localhost,
    port: mixedPort,
  ).toString();
}
