/// Parsed quick-task input. A blank [title] lets the UI decline saving.
///
/// [date] is a local calendar date at midnight. [hour] and [minute] are
/// either both present or both absent. Tags omit the leading hash.
final class QuickAdd {
  QuickAdd({
    required this.title,
    this.date,
    this.hour,
    this.minute,
    this.priority,
    this.recurrence = 'none',
    List<String> tags = const <String>[],
  }) : tags = List<String>.unmodifiable(tags);

  final String title;
  final DateTime? date;
  final int? hour;
  final int? minute;
  final int? priority;
  final String recurrence;
  final List<String> tags;
}

final _tokenPattern = RegExp(r'\S+');

final _tagPattern = RegExp(
  r'^#([\p{Script=Cyrillic}\p{Script=Latin}0-9_-]+)$',
  unicode: true,
);

final _isoDatePattern = RegExp(r'^\^?([0-9]{4})-([0-9]{2})-([0-9]{2})$');
final _timePattern = RegExp(r'^@([01][0-9]|2[0-3]):([0-5][0-9])$');
final _priorityPattern = RegExp(r'^!([1-3])$');

/// Parses whitespace-delimited markers in any order.
///
/// Recognizes ^сегодня, ^завтра, ^послезавтра (case-insensitive),
/// yyyy-mm-dd or ^yyyy-mm-dd, @HH:mm, !1 through !3, and #tags.
/// Recurrence markers are *daily, *weekly, *monthly or Russian equivalents.
/// Relative dates use the calendar components of [now].
///
/// The first valid date, time, priority and recurrence win. Later occurrences and
/// malformed markers remain in the title, including their punctuation.
/// All valid tags are consumed and deduplicated case-insensitively,
/// preserving their first spelling and order. Keep spacing between adjacent title tokens.
QuickAdd parseQuickAdd(String input, {required DateTime now}) {
  final title = StringBuffer();
  int? lastEnd;
  final tags = <String>[];
  final seenTags = <String>{};

  DateTime? date;
  int? hour;
  int? minute;
  int? priority;
  String? recurrence;

  for (final match in _tokenPattern.allMatches(input)) {
    final token = match.group(0)!;

    if (token.startsWith('#')) {
      final tagMatch = _tagPattern.firstMatch(token);
      if (tagMatch != null) {
        final tag = tagMatch.group(1)!;
        if (seenTags.add(tag.toLowerCase())) {
          tags.add(tag);
        }
        continue;
      }
    }

    if (date == null) {
      final parsedDate = _parseDate(token, now);
      if (parsedDate != null) {
        date = parsedDate;
        continue;
      }
    }

    if (hour == null && token.startsWith('@')) {
      final timeMatch = _timePattern.firstMatch(token);
      if (timeMatch != null) {
        hour = int.parse(timeMatch.group(1)!);
        minute = int.parse(timeMatch.group(2)!);
        continue;
      }
    }

    if (priority == null && token.startsWith('!')) {
      final priorityMatch = _priorityPattern.firstMatch(token);
      if (priorityMatch != null) {
        priority = int.parse(priorityMatch.group(1)!);
        continue;
      }
    }

    if (recurrence == null && token.startsWith('*')) {
      recurrence = switch (token.toLowerCase()) {
        '*daily' || '*ежедневно' => 'daily',
        '*weekly' || '*еженедельно' => 'weekly',
        '*monthly' || '*ежемесячно' => 'monthly',
        _ => null,
      };
      if (recurrence != null) continue;
    }

    if (lastEnd != null) {
      final gap = input.substring(lastEnd, match.start);
      title.write(gap.trim().isEmpty ? gap : ' ');
    }
    title.write(token);
    lastEnd = match.end;
  }

  return QuickAdd(
    title: title.toString(),
    date: date,
    hour: hour,
    minute: minute,
    priority: priority,
    recurrence: recurrence ?? 'none',
    tags: tags,
  );
}

DateTime? _parseDate(String token, DateTime now) {
  if (token.startsWith('^')) {
    final offset = switch (token.toLowerCase()) {
      '^сегодня' => 0,
      '^завтра' => 1,
      '^послезавтра' => 2,
      _ => null,
    };

    if (offset != null) {
      // Calendar arithmetic keeps the intended day across DST transitions.
      return DateTime(now.year, now.month, now.day + offset);
    }
  }

  final match = _isoDatePattern.firstMatch(token);
  if (match == null) return null;

  final year = int.parse(match.group(1)!);
  final month = int.parse(match.group(2)!);
  final day = int.parse(match.group(3)!);

  // DateTime normalizes impossible dates. Reject any such rollover.
  final date = DateTime(year, month, day);
  if (date.year != year || date.month != month || date.day != day) {
    return null;
  }

  return date;
}
