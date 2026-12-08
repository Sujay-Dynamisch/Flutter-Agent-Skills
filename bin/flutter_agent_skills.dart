import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:flutter_agent_skills/flutter_agent_skills.dart';

const _usage = '''
Flutter-aware skills and rules for AI coding agents.

Usage: fas <command> [options]

Commands:
  init       Install skills, project rules and the dependency-check hook
  check      Check packages on pub.dev before adding them (fas check <name>...)
  list       List bundled skills
  uninstall  Remove everything init added (keeps files you edited)

Run "fas <command> --help" for options.''';

Future<void> main(List<String> args) async {
  final init = ArgParser()
    ..addMultiOption('target',
        abbr: 't',
        allowed: AgentTarget.values.map((t) => t.name),
        defaultsTo: AgentTarget.values.map((t) => t.name),
        help: 'Agents to configure.')
    ..addOption('dir', abbr: 'd', defaultsTo: '.', help: 'Project directory.')
    ..addFlag('dry-run',
        negatable: false, help: 'Show changes without writing.')
    ..addFlag('hooks',
        defaultsTo: true,
        help:
            'Add the Claude Code hook that checks new dependencies on pub.dev.')
    ..addFlag('force',
        negatable: false,
        help: 'Replace skill files you edited (your version is saved as .bak).')
    ..addFlag('help', abbr: 'h', negatable: false);
  final uninstall = ArgParser()
    ..addOption('dir', abbr: 'd', defaultsTo: '.', help: 'Project directory.')
    ..addFlag('dry-run',
        negatable: false, help: 'Show changes without writing.')
    ..addFlag('force',
        negatable: false, help: 'Also remove skill files you edited.')
    ..addFlag('help', abbr: 'h', negatable: false);
  final check = ArgParser()
    ..addFlag('pubspec',
        negatable: false, help: 'Check every dependency in ./pubspec.yaml.')
    ..addFlag('hook',
        negatable: false,
        help: 'Run as a Claude Code PreToolUse hook (reads stdin).')
    ..addFlag('help', abbr: 'h', negatable: false);
  final parser = ArgParser()
    ..addCommand('init', init)
    ..addCommand('check', check)
    ..addCommand('list')
    ..addCommand('uninstall', uninstall)
    ..addFlag('version', negatable: false)
    ..addFlag('help', abbr: 'h', negatable: false);

  final ArgResults res;
  try {
    res = parser.parse(args);
  } on FormatException catch (e) {
    stderr.writeln('${e.message}\n\n$_usage');
    exit(64);
  }

  if (res['version'] as bool) return stdout.writeln(packageVersion);
  final cmd = res.command;
  switch (cmd?.name) {
    case 'list':
      skillNames.forEach(stdout.writeln);
    case 'init':
      if (cmd!['help'] as bool) return stdout.writeln(init.usage);
      final targets = (cmd['target'] as List<String>)
          .map((n) => AgentTarget.values.byName(n))
          .toSet();
      final dryRun = cmd['dry-run'] as bool;
      _run(
          dryRun,
          () => Installer(Directory(cmd['dir'] as String),
                  dryRun: dryRun,
                  installHooks: cmd['hooks'] as bool,
                  force: cmd['force'] as bool)
              .install(targets));
    case 'uninstall':
      if (cmd!['help'] as bool) return stdout.writeln(uninstall.usage);
      final dryRun = cmd['dry-run'] as bool;
      _run(
          dryRun,
          () => Installer(Directory(cmd['dir'] as String),
                  dryRun: dryRun, force: cmd['force'] as bool)
              .uninstall());
    case 'check':
      if (cmd!['help'] as bool) return stdout.writeln(check.usage);
      final checker = PubChecker();
      if (cmd['hook'] as bool) {
        final out = await handlePreToolUse(
            await stdin.transform(utf8.decoder).join(), checker);
        if (out != null) stdout.writeln(out);
        exit(0);
      }
      final names = [
        ...cmd.rest,
        if (cmd['pubspec'] as bool) ...packagesFromPubspecText(_readPubspec()),
      ];
      if (names.isEmpty) return stdout.writeln(check.usage);
      final List<PackageReport> reports;
      try {
        reports = await checker.checkAll(names);
      } on Exception catch (e) {
        stderr.writeln('Could not reach pub.dev: $e');
        exit(2);
      }
      reports.forEach(stdout.writeln);
      exit(reports.any((r) => r.verdict == Verdict.block) ? 1 : 0);
    default:
      stdout.writeln(_usage);
  }
}

/// Runs an install/uninstall, printing colored actions and a summary.
void _run(bool dryRun, List<String> Function() action) {
  final List<String> actions;
  try {
    actions = action();
  } on StateError catch (e) {
    stderr.writeln(_paint(e.message, _red));
    exit(1);
  }
  final counts = <String, int>{};
  for (final line in actions) {
    final verb = line.split(' ').first;
    counts[verb] = (counts[verb] ?? 0) + 1;
    stdout.writeln(_paint(line, _colors[verb]));
  }
  final summary = counts.entries.map((e) => '${e.value} ${e.key}').join(' · ');
  stdout.writeln('\n${summary.isEmpty ? 'Nothing to do' : summary}.');
  if (dryRun) stdout.writeln(_paint('Dry run: nothing written.', _yellow));
  if (counts.containsKey('kept')) {
    stdout.writeln(_paint(
        'Files you edited were kept. Use --force to replace them.', _yellow));
  }
}

const _green = '32', _yellow = '33', _red = '31', _dim = '2';
const _colors = {
  'created': _green,
  'updated': _green,
  'removed': _green,
  'unchanged': _dim,
  'kept': _yellow,
  'skipped': _yellow,
};

/// Colors [text] only on a terminal that supports it, honoring NO_COLOR.
String _paint(String text, String? code) {
  if (code == null ||
      !stdout.supportsAnsiEscapes ||
      Platform.environment.containsKey('NO_COLOR')) {
    return text;
  }
  return '\x1B[${code}m$text\x1B[0m';
}

String _readPubspec() {
  final f = File('pubspec.yaml');
  if (!f.existsSync()) {
    stderr.writeln('No pubspec.yaml in the current directory.');
    exit(64);
  }
  return f.readAsStringSync();
}
