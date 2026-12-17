import 'package:flutter_test/flutter_test.dart';
import 'package:doto/io/ticktick_import.dart';

void main() {
  test('BOM, short metadata, reversed columns and logical records', () {
    final result = parseTickTickCsv(
      '\uFEFFSynthetic backup\r\nVersion,1\r\n'
      'Tags,Status,Priority,Due Date,Content,List Name,Task ID,Title\r\n'
      '"Blue, blue, Red Team",2,5,2024-02-29,"a\r\nb ""c""",Demo,x1," A, B "\r\n'
      ',active,0,,,Demo,x2,Second\r\n',
    );
    expect(result.headerRow, 3);
    expect(result.dataRows, 2);
    expect(result.warnings, isEmpty);
    final t = result.candidates.first;
    expect(t.row, 4);
    expect(result.candidates.last.row, 5);
    expect(t.sourceId, 'x1');
    expect(t.title, ' A, B ');
    expect(t.content, 'a\r\nb "c"');
    expect(t.listName, 'Demo');
    expect(t.tags, ['Blue', 'Red Team']);
    expect(t.priority, TickPriority.high);
    expect(t.status, TickStatus.completed);
    expect(t.dateOnly, isTrue);
    expect(t.due, DateTime(2024, 2, 29));
    expect(t.original['Tags'], 'Blue, blue, Red Team');
  });

  test('keeps candidates and reports skipped rows and losses', () {
    final r = parseTickTickCsv(
      'Title,Status,Priority,Reminder,Repeat,Attachments\n'
      '\n,2,5,,,\nA,deleted,2,x,y,z\nB,archived,4,,,\nC,,1,,,\nD,0,3,,,\n',
    );
    expect(r.dataRows, 6);
    expect(r.skippedRows, 2);
    expect(r.warnedRows, 5);
    expect(r.candidates.map((t) => t.status), [
      null,
      null,
      null,
      TickStatus.active,
    ]);
    expect(r.candidates.map((t) => t.priority), [
      null,
      null,
      TickPriority.low,
      TickPriority.medium,
    ]);
    expect(r.warnings.where((w) => w.row == 4), hasLength(5));
    expect(r.candidates.first.original['Repeat'], 'y');
  });

  test('only documented status and priority values', () {
    final r = parseTickTickCsv(
      ' TASK_TITLE ,STATUS,Priority\nA,completed,0\nB,1,high\nC,done,5\n',
    );
    expect(r.candidates.first.status, TickStatus.completed);
    expect(r.candidates.first.priority, TickPriority.none);
    expect(r.candidates[1].status, isNull);
    expect(r.candidates[1].priority, isNull);
    expect(r.candidates.last.status, isNull);
  });

  test('validates calendar dates and clock before conversion', () {
    for (final date in [
      '2023-02-29',
      '2024-04-31',
      '2024-13-01',
      '2024-00-01',
      '2024-01-00',
      '2024-01-01T24:00Z',
      '2024-01-01T12:60Z',
      '2024-01-01T12:30+14:01',
      '01/02/2024',
    ]) {
      final r = parseTickTickCsv('Title,Due Date\nA,$date');
      expect(r.candidates.single.due, isNull, reason: date);
      expect(r.warningCount, 1);
    }
  });

  test('explicit offsets, UTC, named zones and local wall time', () {
    final r = parseTickTickCsv(
      'Title,Due Date,Time Zone\n'
      'A,2024-01-01T01:30:00+03:00,\nB,2023-12-31 22:30,UTC\n'
      'C,2024-01-01T01:30,Europe/Paris\nD,2024-01-01T12:00,\n'
      'E,2024-01-01T01:30,+03:00\nF,2023-12-31T22:30Z,Europe/Paris',
    );
    final expected = DateTime.utc(2023, 12, 31, 22, 30).toLocal();
    for (final i in [0, 1, 4, 5]) {
      expect(r.candidates[i].due, expected);
      expect(r.candidates[i].due!.isUtc, isFalse);
    }
    expect(r.candidates[2].due, isNull);
    expect(r.candidates[3].due, DateTime(2024, 1, 1, 12));
    expect(r.warningCount, 3);
  });

  test('does not infer dates from display columns or split tag words', () {
    final r = parseTickTickCsv(
      'Title,Tags,Due Date Display\nA,One Two;Three,2024-01-01',
    );
    expect(r.candidates.single.due, isNull);
    expect(r.candidates.single.tags, ['One Two;Three']);
    expect(r.warningCount, 1);
  });

  test('rejects malformed CSV and insufficient or ambiguous headers', () {
    for (final csv in [
      '',
      'Title\nA',
      'Title,Unknown\nA,B',
      'Name,Status\nA,2',
      'Title,Title,Status\nA,B,2',
      'Title,Status\n"A,2',
      'Title,Status\nA"B,2',
      'Title,Status\n"A"x,2',
      'Title,Status\rA,2',
      'Title,Status\nA,2,x',
      '${'meta\n' * 9}Title,Status\nA,2',
    ]) {
      expect(() => parseTickTickCsv(csv), throwsFormatException, reason: csv);
    }
  });

  test('bounds bytes, fields, columns and data records', () {
    for (final csv in [
      'é' * (4 * 1024 * 1024 + 1),
      'Title,Content\nA,${'x' * (256 * 1024 + 1)}',
      'Title,Status,${List.generate(127, (i) => 'x$i').join(',')}',
      'Title,Status\n${'A,0\n' * 10001}',
    ]) {
      expect(() => parseTickTickCsv(csv), throwsFormatException);
    }
    expect(
      parseTickTickCsv('Title,Status\n${'A,0\n' * 10000}').dataRows,
      10000,
    );
  });
}
