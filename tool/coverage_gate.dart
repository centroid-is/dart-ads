/// Coverage gate: enforces 100% line AND branch coverage on `lib/`.
///
/// Reads the raw VM coverage JSON produced by
/// `dart run coverage:test_with_coverage --branch-coverage -- -x slow`
/// (default path `coverage/coverage.json`), merges the per-isolate entries,
/// and fails (exit 1) if any coverable line or branch in `package:dart_ads`
/// is unexecuted.
///
/// The raw JSON is used instead of the LCOV output because the LCOV
/// formatter drops the VM's `branchHits` data — this tool is the only place
/// branch coverage is computed.
///
/// Ignore markers (checked in the source file, same line as the miss):
///   * `// coverage:ignore-line`  — this line only
///   * `// coverage:ignore-start` / `// coverage:ignore-end` — a region
///   * `// coverage:ignore-file`  — anywhere in the file
/// Use them ONLY for code that is genuinely untestable in-process (e.g. a
/// process-signal handler body) and say why in an adjacent comment.
///
/// Files with no coverage entry at all have no coverable lines (pure
/// `export`/const/abstract files) — they are listed for transparency and must
/// be on the explicit allowlist below, so a file that silently stops being
/// loaded by the test suite fails the gate instead of vanishing from it.
library;

import 'dart:convert';
import 'dart:io';

/// Files allowed to have no coverage entry (no coverable lines by design).
const Set<String> allowedAbsent = {
  'lib/dart_ads.dart', // pure export barrel
  'lib/src/cli/exit_codes.dart', // const-only exit-code table
  'lib/src/cli/snapshot_limits.dart', // const-only snapshot caps
  'lib/src/transport/transport.dart', // abstract interface only
};

void main(List<String> args) {
  final jsonPath = args.isNotEmpty ? args[0] : 'coverage/coverage.json';
  final raw = jsonDecode(File(jsonPath).readAsStringSync());
  final entries = (raw as Map<String, dynamic>)['coverage'] as List<dynamic>;

  // source uri -> line -> max hit count (merged across isolates/suites).
  final lineHits = <String, Map<int, int>>{};
  final branchHits = <String, Map<int, int>>{};
  for (final e in entries.cast<Map<String, dynamic>>()) {
    final source = e['source'] as String;
    if (!source.startsWith('package:dart_ads/')) continue;
    _merge(lineHits.putIfAbsent(source, () => {}), e['hits'] as List<dynamic>);
    final bh = e['branchHits'] as List<dynamic>?;
    if (bh != null) _merge(branchHits.putIfAbsent(source, () => {}), bh);
  }

  var failed = false;
  final report = StringBuffer();
  var totalLines = 0, hitLines = 0, totalBranches = 0, hitBranches = 0;

  final sources = lineHits.keys.toList()..sort();
  for (final source in sources) {
    final path = source.replaceFirst('package:dart_ads/', 'lib/');
    final ignored = _ignoredLines(path);
    final missLines = _misses(lineHits[source]!, ignored);
    final missBranches = _misses(branchHits[source] ?? {}, ignored);

    int countable(Map<int, int> m) =>
        m.keys.where((l) => !ignored.contains(l)).length;
    totalLines += countable(lineHits[source]!);
    hitLines += countable(lineHits[source]!) - missLines.length;
    totalBranches += countable(branchHits[source] ?? {});
    hitBranches += countable(branchHits[source] ?? {}) - missBranches.length;

    if (missLines.isNotEmpty || missBranches.isNotEmpty) {
      failed = true;
      report.writeln('FAIL $path');
      if (missLines.isNotEmpty) {
        report.writeln('  uncovered lines:    ${missLines.join(', ')}');
      }
      if (missBranches.isNotEmpty) {
        report.writeln('  uncovered branches: ${missBranches.join(', ')}');
      }
    }
  }

  // Every lib file must either have coverage data or be explicitly allowed
  // to have none — a file the suite stopped loading must not pass silently.
  final present =
      sources.map((s) => s.replaceFirst('package:dart_ads/', 'lib/')).toSet();
  final libFiles = Directory('lib')
      .listSync(recursive: true)
      .whereType<File>()
      .map((f) => f.path.replaceAll('\\', '/'))
      .where((p) => p.endsWith('.dart'))
      .toList()
    ..sort();
  for (final path in libFiles) {
    if (present.contains(path) || allowedAbsent.contains(path)) continue;
    failed = true;
    report.writeln('FAIL $path: no coverage data (file never loaded by the '
        'test suite and not on the no-coverable-lines allowlist)');
  }
  for (final path in allowedAbsent) {
    if (present.contains(path)) {
      failed = true;
      report.writeln('FAIL $path: has coverage data but is on the '
          'no-coverable-lines allowlist — remove it from allowedAbsent');
    }
  }

  String pct(int hit, int total) =>
      total == 0 ? '100.0' : (100 * hit / total).toStringAsFixed(1);
  print('coverage gate: lines $hitLines/$totalLines '
      '(${pct(hitLines, totalLines)}%), branches $hitBranches/$totalBranches '
      '(${pct(hitBranches, totalBranches)}%)');
  if (failed) {
    stdout.write(report);
    print('coverage gate: FAILED — 100% line + branch coverage required');
    exitCode = 1;
  } else {
    print('coverage gate: PASSED (100% line + branch)');
  }
}

/// Merges a flat `[line, count, line, count, ...]` list into [into], keeping
/// the max count per line so a hit in any isolate/suite counts.
void _merge(Map<int, int> into, List<dynamic> flat) {
  for (var i = 0; i < flat.length; i += 2) {
    final line = flat[i] as int;
    final count = flat[i + 1] as int;
    final prev = into[line];
    if (prev == null || count > prev) into[line] = count;
  }
}

/// Sorted list of lines in [hits] with a zero count, minus [ignored] lines.
List<int> _misses(Map<int, int> hits, Set<int> ignored) {
  final out = hits.entries
      .where((e) => e.value == 0 && !ignored.contains(e.key))
      .map((e) => e.key)
      .toList()
    ..sort();
  return out;
}

/// The 1-based line numbers of [path] covered by coverage-ignore markers.
Set<int> _ignoredLines(String path) {
  final file = File(path);
  if (!file.existsSync()) return const {};
  final lines = file.readAsLinesSync();
  final ignored = <int>{};
  var inRegion = false;
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (line.contains('// coverage:ignore-file')) {
      return {for (var l = 1; l <= lines.length; l++) l};
    }
    if (line.contains('// coverage:ignore-start')) inRegion = true;
    if (inRegion || line.contains('// coverage:ignore-line')) {
      ignored.add(i + 1);
    }
    if (line.contains('// coverage:ignore-end')) inRegion = false;
  }
  return ignored;
}
