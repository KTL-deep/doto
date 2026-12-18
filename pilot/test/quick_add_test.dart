import 'package:doto/domain/quick_add.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime(2026, 12, 17, 18, 45, 37, 123, 456);

  QuickAdd parse(String input) => parseQuickAdd(input, now: now);

  test('recurrence works alongside dates, times, tags and priorities', () {
    for (final entry in const {
      '*daily': 'daily',
      '*Ежедневно': 'daily',
      '*WEEKLY': 'weekly',
      '*еженедельно': 'weekly',
      '*monthly': 'monthly',
      '*ежемесячно': 'monthly',
    }.entries) {
      final result = parse('Тест ${entry.key} ^завтра @09:30 #дом !2');
      expect(result.title, 'Тест');
      expect(result.recurrence, entry.value);
      expect(result.date, DateTime(2026, 12, 18));
      expect(result.hour, 9);
      expect(result.minute, 30);
      expect(result.priority, 2);
      expect(result.tags, ['дом']);
    }
  });

  test('only the first valid standalone recurrence marker is consumed', () {
    const text = 'Тест *unknown x*daily *weekly,';
    expect(parse(text).recurrence, 'none');
    final result = parse('$text *monthly *daily');
    expect(result.title, '$text *daily');
    expect(result.recurrence, 'monthly');
    expect(parse('*daily').title, isEmpty);
  });

  test('tag extraction keeps links and internal hashes intact', () {
    const text = 'План  https://example.test/q#дом слово#тег #тег!';
    final parsed = parse('#Дом $text #дом #ДОМ #Сад_1');
    expect(parsed.title, text);
    expect(parsed.tags, ['Дом', 'Сад_1']);
  });
  group('Russian quick capture', () {
    test('parses the supplied example', () {
      final result = parse('Позвонить заказчику ^сегодня @14:30 #работа');

      expect(result.title, 'Позвонить заказчику');
      expect(result.date, DateTime(2026, 12, 17));
      expect(result.date!.isUtc, isFalse);
      expect(result.hour, 14);
      expect(result.minute, 30);
      expect(result.priority, isNull);
      expect(result.tags, ['работа']);
    });

    test('accepts mixed markers anywhere in the input', () {
      final result = parse('#Дом !2 Купить @09:05 молоко ^завтра #Покупки');

      expect(result.title, 'Купить молоко');
      expect(result.date, DateTime(2026, 12, 18));
      expect(result.hour, 9);
      expect(result.minute, 5);
      expect(result.priority, 2);
      expect(result.tags, ['Дом', 'Покупки']);
    });

    test('keeps unrelated whitespace when removing markers', () {
      final result = parse('  Купить\t#дом\n  хлеб   и\r\nмолоко  ');

      expect(result.title, 'Купить хлеб   и\r\nмолоко');
      expect(result.tags, ['дом']);
    });

    test('keeps ordinary text and punctuation intact', () {
      final result = parse('Позвонить Ивану, затем — Анне! (срочно)');

      expect(result.title, 'Позвонить Ивану, затем — Анне! (срочно)');
      expect(result.date, isNull);
      expect(result.hour, isNull);
      expect(result.minute, isNull);
      expect(result.priority, isNull);
      expect(result.tags, isEmpty);
    });
  });

  group('Empty title', () {
    test('empty and whitespace-only input produce an empty result', () {
      for (final input in ['', '   ', '\t\n\r', ' \u00a0 ']) {
        final result = parse(input);

        expect(result.title, isEmpty);
        expect(result.date, isNull);
        expect(result.hour, isNull);
        expect(result.minute, isNull);
        expect(result.priority, isNull);
        expect(result.tags, isEmpty);
      }
    });

    test('marker-only input leaves the title empty for the UI', () {
      final result = parse('^завтра @00:00 !1 #Очередь #очередь');

      expect(result.title, isEmpty);
      expect(result.date, DateTime(2026, 12, 18));
      expect(result.hour, 0);
      expect(result.minute, 0);
      expect(result.priority, 1);
      expect(result.tags, ['Очередь']);
    });
  });

  group('Calendar dates', () {
    test('relative dates are local midnight without time components', () {
      final dates = {
        '^сегодня': DateTime(2026, 12, 17),
        '^завтра': DateTime(2026, 12, 18),
        '^послезавтра': DateTime(2026, 12, 19),
        '^СЕГОДНЯ': DateTime(2026, 12, 17),
      };

      for (final entry in dates.entries) {
        final result = parse('Задача ${entry.key}');
        expect(result.title, 'Задача');
        expect(result.date, entry.value, reason: entry.key);
        expect(result.date!.isUtc, isFalse);
        expect(result.hour, isNull);
        expect(result.minute, isNull);
      }
    });

    test('rolls over month and year boundaries', () {
      final endOfYear = DateTime(2026, 12, 31, 23, 59, 59);

      expect(
        parseQuickAdd('^завтра', now: endOfYear).date,
        DateTime(2027, 1, 1),
      );
      expect(
        parseQuickAdd('^послезавтра', now: endOfYear).date,
        DateTime(2027, 1, 2),
      );
      expect(
        parseQuickAdd('^завтра', now: DateTime(2026, 4, 30)).date,
        DateTime(2026, 5, 1),
      );
    });

    test('handles leap and non-leap February boundaries', () {
      expect(
        parseQuickAdd('^завтра', now: DateTime(2024, 2, 28)).date,
        DateTime(2024, 2, 29),
      );
      expect(
        parseQuickAdd('^послезавтра', now: DateTime(2024, 2, 28)).date,
        DateTime(2024, 3, 1),
      );
      expect(
        parseQuickAdd('^завтра', now: DateTime(2025, 2, 28)).date,
        DateTime(2025, 3, 1),
      );
    });

    test('uses calendar days around common DST transition dates', () {
      for (final day in [
        DateTime(2026, 3, 8, 23, 30),
        DateTime(2026, 3, 29, 23, 30),
        DateTime(2026, 10, 25, 23, 30),
        DateTime(2026, 11, 1, 23, 30),
      ]) {
        expect(
          parseQuickAdd('^завтра', now: day).date,
          DateTime(day.year, day.month, day.day + 1),
        );
        expect(
          parseQuickAdd('^послезавтра', now: day).date,
          DateTime(day.year, day.month, day.day + 2),
        );
      }
    });

    test('accepts strict ISO dates with or without a caret', () {
      for (final token in ['2024-02-29', '^2024-02-29']) {
        final result = parse('Отчёт $token');

        expect(result.title, 'Отчёт');
        expect(result.date, DateTime(2024, 2, 29));
        expect(result.date!.isUtc, isFalse);
      }
    });

    test('observes Gregorian century leap-year rules', () {
      expect(parse('2000-02-29').date, DateTime(2000, 2, 29));
      expect(parse('1900-02-29').date, isNull);
      expect(parse('2100-02-29').date, isNull);
    });

    test('rejects invalid dates without normalizing or removing them', () {
      for (final token in [
        '2025-02-29',
        '^2026-02-29',
        '2024-02-30',
        '2026-04-31',
        '2026-00-15',
        '2026-13-01',
        '2026-01-00',
        '2026-01-32',
        '2026-1-02',
        '2026-01-2',
        '26-01-02',
        '2026/01/02',
        '2026-01-02T10:00',
        '^^2026-01-02',
        '^вчера',
        '^',
      ]) {
        final result = parse('Задача $token');
        expect(result.title, 'Задача $token', reason: token);
        expect(result.date, isNull, reason: token);
      }
    });
  });

  group('Time and priority', () {
    test('accepts both ends of the clock and leading zeroes', () {
      final times = {
        '@00:00': (0, 0),
        '@00:59': (0, 59),
        '@07:03': (7, 3),
        '@23:59': (23, 59),
      };

      for (final entry in times.entries) {
        final result = parse('Тест ${entry.key}');
        expect(result.title, 'Тест');
        expect(result.hour, entry.value.$1);
        expect(result.minute, entry.value.$2);
        expect(result.date, isNull);
      }
    });

    test('keeps invalid and incomplete times in the title', () {
      for (final token in [
        '@24:00',
        '@25:10',
        '@12:60',
        '@99:99',
        '@9:05',
        '@09:5',
        '@09',
        '@09:30:00',
        '@-1:00',
        '09:30',
        '@',
      ]) {
        final result = parse(token);
        expect(result.title, token);
        expect(result.hour, isNull);
        expect(result.minute, isNull);
      }
    });

    test('accepts exactly the three priority levels', () {
      for (final value in [1, 2, 3]) {
        final result = parse('Задача !$value');
        expect(result.priority, value);
        expect(result.title, 'Задача');
      }
    });

    test('preserves invalid priorities', () {
      const input = 'Важно !0 !4 !01 !12 !!1 !-1 !';
      final result = parse(input);

      expect(result.title, input);
      expect(result.priority, isNull);
    });
  });

  group('First valid marker wins', () {
    test('retains later dates, times and priorities in original order', () {
      final result = parse(
        'Задача ^завтра @08:10 !3 ^сегодня @09:20 !1 2027-01-01',
      );

      expect(result.title, 'Задача ^сегодня @09:20 !1 2027-01-01');
      expect(result.date, DateTime(2026, 12, 18));
      expect(result.hour, 8);
      expect(result.minute, 10);
      expect(result.priority, 3);
    });

    test('retains identical repeated markers, including midnight', () {
      final result = parse('^сегодня ^сегодня @00:00 @00:00 !1 !1');

      expect(result.title, '^сегодня @00:00 !1');
      expect(result.date, DateTime(2026, 12, 17));
      expect(result.hour, 0);
      expect(result.minute, 0);
      expect(result.priority, 1);
    });

    test('invalid markers do not occupy their slots', () {
      final result = parse('План 2025-02-29 @24:00 !4 ^завтра @16:45 !2');

      expect(result.title, 'План 2025-02-29 @24:00 !4');
      expect(result.date, DateTime(2026, 12, 18));
      expect(result.hour, 16);
      expect(result.minute, 45);
      expect(result.priority, 2);
    });

    test('ISO and relative dates share a single slot', () {
      final result = parse('План 2028-02-29 ^завтра ^2029-01-01');

      expect(result.date, DateTime(2028, 2, 29));
      expect(result.title, 'План ^завтра ^2029-01-01');
    });
  });

  group('Tags', () {
    test('supports Cyrillic, Ё, Latin, digits, underscore and hyphen', () {
      final result = parse(
        'План #Ёлка #работа #Home #Проект_42 #todo-list #123 #IT-отдел',
      );

      expect(result.title, 'План');
      expect(result.tags, [
        'Ёлка',
        'работа',
        'Home',
        'Проект_42',
        'todo-list',
        '123',
        'IT-отдел',
      ]);
    });

    test('deduplicates case-insensitively with first spelling and order', () {
      final result = parse(
        '#Работа #HOME #работа #Ёж #home #РАБОТА #ёж #Еж #HOME',
      );

      expect(result.title, isEmpty);
      expect(result.tags, ['Работа', 'HOME', 'Ёж', 'Еж']);
    });

    test('preserves malformed tags in the title', () {
      const input = 'Тест # ##tag #a#b #дом. #foo/bar #a+b #🙂';
      final result = parse(input);

      expect(result.title, input);
      expect(result.tags, isEmpty);
    });

    test('exposes an immutable tag list', () {
      final result = parse('#дом');
      expect(() => result.tags.add('ещё'), throwsUnsupportedError);
    });
  });

  group('Whole-token boundaries', () {
    test('does not strip punctuation attached to markers', () {
      const input = 'План: ^сегодня, (@14:30) !2. #работа! 2026-12-20? «#дом»';
      final result = parse(input);

      expect(result.title, input);
      expect(result.date, isNull);
      expect(result.hour, isNull);
      expect(result.minute, isNull);
      expect(result.priority, isNull);
      expect(result.tags, isEmpty);
    });

    test('preserves standalone punctuation between valid markers', () {
      final result = parse('Позвонить, #работа — @14:30 срочно! !1');

      expect(result.title, 'Позвонить, — срочно!');
      expect(result.tags, ['работа']);
      expect(result.hour, 14);
      expect(result.minute, 30);
      expect(result.priority, 1);
    });

    test('does not parse embedded or concatenated markers', () {
      const input =
          'foo#tag слово^завтра текст!1 a@14:30 ^сегодня@10:00 #дом!2';
      final result = parse(input);

      expect(result.title, input);
      expect(result.date, isNull);
      expect(result.hour, isNull);
      expect(result.minute, isNull);
      expect(result.priority, isNull);
      expect(result.tags, isEmpty);
    });

    test('preserves URLs, fragments and email addresses', () {
      const content =
          'Открыть https://example.com/page#работа '
          'https://example.org/a?q=1#Home www.example.com/#tag '
          '/docs#раздел user@example.com';
      final result = parse('$content #Ссылки @12:15');

      expect(result.title, content);
      expect(result.tags, ['Ссылки']);
      expect(result.hour, 12);
      expect(result.minute, 15);
    });
  });
}
