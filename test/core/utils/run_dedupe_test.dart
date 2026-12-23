import 'package:flutter_test/flutter_test.dart';
import 'package:majurun/core/utils/run_dedupe.dart';

Map<String, dynamic> run(String id, DateTime at, double km, {bool ext = false}) =>
    {'id': id, 'date': at, 'distance': km, 'isExternal': ext};

List<String> ids(List<Map<String, dynamic>> runs) => RunDedupe.withoutDuplicateImports(
      runs,
      isImport: (r) => r['isExternal'] == true,
      date: (r) => RunDedupe.toDate(r['date']),
      km: (r) => (r['distance'] as num).toDouble(),
    ).map((r) => r['id'] as String).toList();

void main() {
  final dec23 = DateTime(2026, 12, 23, 8, 48);
  test('hides the Dec 23 watch copy (3.00 vs 3.04 km, same day)', () {
    expect(ids([run('nat', dec23, 3.04), run('ext', DateTime(2026, 12, 23, 8, 22), 3.00, ext: true)]),
        ['nat']);
  });
  test('keeps an import on a different day', () {
    expect(ids([run('nat', dec23, 3.04), run('ext', DateTime(2026, 12, 22, 8, 22), 3.0, ext: true)]),
        ['nat', 'ext']);
  });
  test('keeps an import whose distance differs by more than 15%', () {
    expect(ids([run('nat', dec23, 3.04), run('walk', DateTime(2026, 12, 23, 18), 1.2, ext: true)]),
        ['nat', 'walk']);
  });
  test('keeps a watch-only day', () {
    expect(ids([run('ext', dec23, 5.0, ext: true)]), ['ext']);
  });
  test('never hides MajuRun runs, even two on one day', () {
    expect(ids([run('a', dec23, 3.0), run('b', dec23, 3.0)]), ['a', 'b']);
  });
  test('0 km import is never treated as a copy', () {
    expect(ids([run('nat', dec23, 0.0), run('ext', dec23, 0.0, ext: true)]), ['nat', 'ext']);
  });
  test('Dec 22 pair (8.16 vs 8.06 km) is hidden', () {
    expect(ids([run('nat', DateTime(2026, 12, 22, 9), 8.16), run('ext', DateTime(2026, 12, 22, 7, 50), 8.06, ext: true)]),
        ['nat']);
  });
}
