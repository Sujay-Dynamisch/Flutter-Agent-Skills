import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'bundle.g.dart';
import 'profile.dart';

/// An AI coding agent that `fas init` can configure.
enum AgentTarget {
  /// Claude Code: installs `.claude/skills/` and a rules block in `CLAUDE.md`.
  claude,

  /// Codex (and other `AGENTS.md`-aware agents): a rules block in `AGENTS.md`.
  codex,
}

/// Marker that opens the managed block in `CLAUDE.md` / `AGENTS.md`.
const blockStart = '<!-- flutter_agent_skills:start -->';

/// CLI arguments the Claude Code hook runs; also identifies our hook entry.
const hookCommand = 'check --hook';

/// Marker that closes the managed block in `CLAUDE.md` / `AGENTS.md`.
const blockEnd = '<!-- flutter_agent_skills:end -->';

/// Records which skill files `init` wrote, so later runs can tell files the
/// user edited from files that are safe to update or remove.
const manifestPath = '.claude/.flutter_agent_skills.json';

/// Names of the bundled skills, e.g. `flutter-verify`.
List<String> get skillNames => {
      for (final k in bundledFiles.keys)
        if (k.startsWith('skills/')) k.split('/')[1],
    }.toList()
      ..sort();

/// Inserts [body] between managed markers, replacing a previous block if present.
String upsertBlock(String existing, String body) {
  final block = '$blockStart\n${body.trim()}\n$blockEnd';
  final start = existing.indexOf(blockStart);
  final end = existing.indexOf(blockEnd);
  if (start != -1 && end > start) {
    return existing.replaceRange(start, end + blockEnd.length, block);
  }
  if (existing.trim().isEmpty) return '$block\n';
  return '${existing.trimRight()}\n\n$block\n';
}

/// Removes the managed block from [existing], keeping everything else.
String removeBlock(String existing) {
  final start = existing.indexOf(blockStart);
  final end = existing.indexOf(blockEnd);
  if (start == -1 || end < start) return existing;
  final before = existing.substring(0, start).trimRight();
  final after = existing.substring(end + blockEnd.length).trimLeft();
  if (before.isEmpty) return after;
  if (after.isEmpty) return '$before\n';
  return '$before\n\n$after';
}

/// A short, stable fingerprint of [text] (64-bit FNV-1a).
String fingerprint(String text) {
  var hash = 0xcbf29ce484222325;
  for (final byte in utf8.encode(text)) {
    hash = (hash ^ byte) * 0x100000001b3;
  }
  return hash.toUnsigned(64).toRadixString(16).padLeft(16, '0');
}

/// Installs bundled skills and project rules into a Dart/Flutter project.
///
/// ```dart
/// final actions = Installer(Directory('my_app')).install({AgentTarget.claude});
/// actions.forEach(print); // e.g. "created    CLAUDE.md"
/// ```
class Installer {
  /// Creates an installer for the project at [root].
  ///
  /// When [dryRun] is true, [install] and [uninstall] report what they would
  /// do without writing any files. When [force] is true, skill files the user
  /// edited are replaced (their version is saved next to them as `.bak`).
  Installer(
    this.root, {
    this.dryRun = false,
    this.installHooks = true,
    this.force = false,
  });

  /// The project directory; must contain a `pubspec.yaml`.
  final Directory root;

  /// Whether to only report changes instead of writing them.
  final bool dryRun;

  /// Whether to add the Claude Code dependency-check hook to
  /// `.claude/settings.json`.
  final bool installHooks;

  /// Whether to replace skill files the user edited.
  final bool force;

  late Map<String, String> _manifest;

  /// Writes files for [targets] and returns one line per file, prefixed with
  /// `created`, `updated`, `unchanged`, `kept` or `skipped`.
  ///
  /// Throws a [StateError] if [root] has no `pubspec.yaml`.
  List<String> install(Set<AgentTarget> targets) {
    final pubspec = _pubspec();
    final profile = ProjectProfile.fromPubspec(pubspec);
    final rules = bundledFiles['templates/project_rules.md']!
        .replaceAll('{{profile}}', profile.toMarkdown());

    _manifest = _readManifest();
    final actions = <String>[];
    if (targets.contains(AgentTarget.claude)) {
      for (final entry in bundledFiles.entries) {
        if (!entry.key.startsWith('skills/')) continue;
        _writeSkill('.claude/${entry.key}', entry.value, actions);
      }
      final skills = skillNames.map((s) => '`$s`').join(', ');
      _upsert('CLAUDE.md',
          '$rules\nSkills installed in `.claude/skills/`: $skills.', actions);
      if (installHooks) _installHook(pubspec, actions);
      _write(manifestPath, _encodeManifest(), actions);
    }
    if (targets.contains(AgentTarget.codex)) {
      _upsert('AGENTS.md', rules, actions);
    }
    return actions;
  }

  /// Removes everything [install] added: unedited skill files, the managed
  /// blocks in `CLAUDE.md` / `AGENTS.md`, and the hook. Skill files the user
  /// edited are kept unless [force] is true. Returns one line per file.
  List<String> uninstall() {
    _pubspec();
    _manifest = _readManifest();
    final actions = <String>[];

    for (final entry in bundledFiles.entries) {
      if (!entry.key.startsWith('skills/')) continue;
      final rel = '.claude/${entry.key}';
      final file = _file(rel);
      if (!file.existsSync()) continue;
      final current = file.readAsStringSync();
      final ours =
          current == entry.value || _manifest[rel] == fingerprint(current);
      if (!ours && !force) {
        actions.add('kept       $rel (edited by you)');
        continue;
      }
      actions.add('removed    $rel');
      if (!dryRun) file.deleteSync();
    }
    if (!dryRun) {
      _deleteEmptyDirs(Directory(p.join(root.path, '.claude', 'skills')));
    }

    for (final rel in ['CLAUDE.md', 'AGENTS.md']) {
      final file = _file(rel);
      if (!file.existsSync()) continue;
      final existing = file.readAsStringSync();
      final remaining = removeBlock(existing);
      if (remaining == existing) continue;
      if (remaining.trim().isEmpty) {
        actions.add('removed    $rel');
        if (!dryRun) file.deleteSync();
      } else {
        _write(rel, remaining, actions);
      }
    }

    _removeHook(actions);
    final manifest = _file(manifestPath);
    if (manifest.existsSync()) {
      actions.add('removed    $manifestPath');
      if (!dryRun) manifest.deleteSync();
    }
    return actions;
  }

  String _pubspec() {
    final pubspec = File(p.join(root.path, 'pubspec.yaml'));
    if (!pubspec.existsSync()) {
      throw StateError(
          'No pubspec.yaml in ${root.path}. Run inside a Dart/Flutter project.');
    }
    return pubspec.readAsStringSync();
  }

  File _file(String rel) => File(p.join(root.path, p.joinAll(rel.split('/'))));

  /// Writes a bundled skill file, protecting edits the user made to it.
  void _writeSkill(String rel, String content, List<String> actions) {
    final file = _file(rel);
    if (file.existsSync() && file.readAsStringSync() != content) {
      final current = file.readAsStringSync();
      final recorded = _manifest[rel];
      final edited = recorded != null && recorded != fingerprint(current);
      if (edited && !force) {
        actions.add('kept       $rel (edited by you; --force replaces it)');
        return;
      }
      // Installed by an older version (no record) or forced: keep a backup.
      if (recorded == null || edited) {
        if (!dryRun) File('${file.path}.bak').writeAsStringSync(current);
        if (!_write(rel, content, actions, note: 'old version saved as .bak')) {
          return;
        }
        _manifest[rel] = fingerprint(content);
        return;
      }
    }
    if (_write(rel, content, actions)) _manifest[rel] = fingerprint(content);
  }

  /// Writes [content] to [rel] and records the action. Returns false when the
  /// path was skipped.
  bool _write(String rel, String content, List<String> actions,
      {String? note}) {
    final file = _file(rel);
    if (FileSystemEntity.isLinkSync(file.path)) {
      actions.add('skipped    $rel (symlink; not followed)');
      return false;
    }
    final existed = file.existsSync();
    if (existed && file.readAsStringSync() == content) {
      actions.add('unchanged  $rel');
      return true;
    }
    final suffix = note == null ? '' : ' ($note)';
    actions.add('${existed ? 'updated' : 'created'}    $rel$suffix');
    if (dryRun) return true;
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(content);
    return true;
  }

  Map<String, String> _readManifest() {
    final file = _file(manifestPath);
    if (!file.existsSync()) return {};
    try {
      final json = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
      return (json['files'] as Map).cast<String, String>();
    } on Object {
      return {}; // A damaged record only means fewer files count as ours.
    }
  }

  String _encodeManifest() {
    final files = Map.fromEntries(
        _manifest.entries.toList()..sort((a, b) => a.key.compareTo(b.key)));
    return '${const JsonEncoder.withIndent('  ').convert({
          'note': 'Written by flutter_agent_skills. Lets it update or remove '
              'only the skill files you have not edited.',
          'files': files,
        })}\n';
  }

  void _deleteEmptyDirs(Directory dir) {
    if (!dir.existsSync()) return;
    for (final child in dir.listSync().whereType<Directory>()) {
      _deleteEmptyDirs(child);
    }
    if (dir.listSync().isEmpty) dir.deleteSync();
  }

  Map<String, dynamic>? _readSettings(List<String> actions) {
    const rel = '.claude/settings.json';
    final file = _file(rel);
    if (!file.existsSync() || file.readAsStringSync().trim().isEmpty) return {};
    try {
      return jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    } on FormatException {
      actions.add('skipped    $rel (invalid JSON; edit the hook manually)');
      return null;
    }
  }

  void _writeSettings(Map<String, dynamic> settings, List<String> actions) =>
      _write('.claude/settings.json',
          '${const JsonEncoder.withIndent('  ').convert(settings)}\n', actions);

  /// Adds (or refreshes) the PreToolUse hook that checks new dependencies,
  /// keeping every other setting and hook intact.
  void _installHook(String pubspec, List<String> actions) {
    final settings = _readSettings(actions);
    if (settings == null) return;
    final asDevDep =
        RegExp(r'^\s+flutter_agent_skills:', multiLine: true).hasMatch(pubspec);
    final run = asDevDep
        ? 'dart run flutter_agent_skills $hookCommand'
        : 'dart pub global run flutter_agent_skills $hookCommand';
    // Starting Dart takes seconds, so a shell pre-filter skips every tool call
    // that can't add a dependency.
    final command = "sh -c 'i=\$(cat); case \"\$i\" in "
        "*\"pub add\"*|*pubspec.yaml*) printf \"%s\" \"\$i\" | $run;; esac'";

    final hooks = (settings['hooks'] as Map?)?.cast<String, dynamic>() ?? {};
    final pre = [...(hooks['PreToolUse'] as List? ?? const [])]
      ..removeWhere((e) => jsonEncode(e).contains(hookCommand));
    pre.add({
      'matcher': 'Bash|Edit|MultiEdit|Write',
      'hooks': [
        {'type': 'command', 'command': command, 'timeout': 20},
      ],
    });
    settings['hooks'] = {...hooks, 'PreToolUse': pre};
    _writeSettings(settings, actions);
  }

  void _removeHook(List<String> actions) {
    if (!_file('.claude/settings.json').existsSync()) return;
    final settings = _readSettings(actions);
    final hooks = (settings?['hooks'] as Map?)?.cast<String, dynamic>();
    final pre = hooks?['PreToolUse'] as List?;
    if (settings == null || hooks == null || pre == null) return;
    final kept = [...pre]
      ..removeWhere((e) => jsonEncode(e).contains(hookCommand));
    if (kept.length == pre.length) return;
    if (kept.isEmpty) {
      hooks.remove('PreToolUse');
    } else {
      hooks['PreToolUse'] = kept;
    }
    if (hooks.isEmpty) {
      settings.remove('hooks');
    } else {
      settings['hooks'] = hooks;
    }
    _writeSettings(settings, actions);
  }

  void _upsert(String rel, String body, List<String> actions) {
    final file = _file(rel);
    final existing = file.existsSync() ? file.readAsStringSync() : '';
    _write(rel, upsertBlock(existing, body), actions);
  }
}
