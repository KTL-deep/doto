import 'dart:convert';

enum TickPriority { none, low, medium, high }

enum TickStatus { active, completed }

typedef TickWarning = ({int row, String message});

final class TickCandidate {
  final int row;
  final String? sourceId, listName, content, timezone;
  final String title;
  final TickPriority? priority;
  final TickStatus? status;
  final DateTime? due;
  final bool dateOnly;
  final List<String> tags;
  final Map<String, String> original;

  const TickCandidate({
    required this.row,
    required this.title,
    this.sourceId,
    this.listName,
    this.content,
    this.timezone,
    this.priority,
    this.status,
    this.due,
    required this.dateOnly,
    required this.tags,
    required this.original,
  });
}

final class TickPreview {
  final List<TickCandidate> candidates;
  final List<TickWarning> warnings;
  final int dataRows, headerRow;
  int get skippedRows => dataRows - candidates.length;
  int get warningCount => warnings.length;
  int get warnedRows =>
      warnings.where((w) => w.row > headerRow).map((w) => w.row).toSet().length;

  TickPreview._(
    List<TickCandidate> tasks,
    List<TickWarning> issues,
    this.dataRows,
    this.headerRow,
  ) : candidates = List.unmodifiable(tasks),
      warnings = List.unmodifiable(issues);
}

const _maxBytes = 8 * 1024 * 1024;
const _maxRows = 10000, _maxFields = 128, _maxField = 256 * 1024;
const _maxPreamble = 8;

const _aliases = {
  'title': 'title',
  'task title': 'title',
  'task name': 'title',
  'list name': 'list',
  'list': 'list',
  'content': 'content',
  'description': 'content',
  'due date': 'due',
  'due': 'due',
  'priority': 'priority',
  'status': 'status',
  'tags': 'tags',
  'timezone': 'zone',
  'time zone': 'zone',
  'task id': 'id',
  'id': 'id',
  'reminder': 'reminder',
  'reminders': 'reminder',
  'remind': 'reminder',
  'repeat': 'recurrence',
  'repeat rule': 'recurrence',
  'recurrence': 'recurrence',
  'recurrence rule': 'recurrence',
  'attachment': 'attachments',
  'attachments': 'attachments',
};

String _normalize(String s) =>
    s.trim().toLowerCase().replaceAll(RegExp(r'[\s_-]+'), ' ');

/// Pure preview. Row numbers count logical CSV records, including the preamble.
/// Date-only values are local calendar dates. Offset timestamps become device local.
TickPreview parseTickTickCsv(String text) {
  if (text.length > _maxBytes || utf8.encode(text).length > _maxBytes) {
    throw const FormatException('CSV exceeds 8 MiB');
  }
  final tasks = <TickCandidate>[];
  final issues = <TickWarning>[];
  final columns = <String, int>{};
  var header = <String>[];
  var row = 0, headerRow = 0, dataRows = 0;
  void warn(String message) => issues.add((row: row, message: message));

  for (final fields in _records(text)) {
    row++;
    if (headerRow == 0) {
      final names = fields.map((s) => _aliases[_normalize(s)]).toList();
      final known = names.whereType<String>().toSet();
      if (!known.contains('title') ||
          !known.any(
            const {
              'list',
              'content',
              'due',
              'priority',
              'status',
              'tags',
              'id',
            }.contains,
          )) {
        if (row > _maxPreamble ||
            fields.length > 2 ||
            fields.any((s) => s.length > 1024)) {
          throw const FormatException('Unrecognized TickTick header');
        }
        continue;
      }
      if (fields.any((s) => s.trim().isEmpty || s.length > 256) ||
          fields.map(_normalize).toSet().length != fields.length ||
          known.length != names.whereType<String>().length) {
        throw const FormatException('Empty, oversized or duplicate header');
      }
      header = fields;
      headerRow = row;
      for (var i = 0; i < names.length; i++) {
        final name = names[i];
        if (name == null) {
          warn('Unsupported column: ${fields[i]}');
        } else {
          columns[name] = i;
        }
      }
      continue;
    }
    if (++dataRows > _maxRows) {
      throw const FormatException('More than 10000 data rows');
    }
    if (fields.every((s) => s.trim().isEmpty)) {
      warn('Blank row skipped');
      continue;
    }
    if (fields.length > header.length) {
      throw FormatException('Extra fields at row $row');
    }
    if (fields.length < header.length) warn('Missing trailing fields');
    String? get(String key) {
      final i = columns[key];
      return i == null || i >= fields.length ? null : fields[i];
    }

    final title = get('title');
    if (title == null || title.trim().isEmpty) {
      warn('Missing title; row skipped');
      continue;
    }
    final p = get('priority')?.trim();
    final priority = const {
      '0': TickPriority.none,
      '1': TickPriority.low,
      '3': TickPriority.medium,
      '5': TickPriority.high,
    }[p];
    if (priority == null && (p?.isNotEmpty ?? false)) warn('Unknown priority');
    final s = get('status')?.trim().toLowerCase();
    final status = const {
      '0': TickStatus.active,
      '2': TickStatus.completed,
      'active': TickStatus.active,
      'completed': TickStatus.completed,
    }[s];
    if (status == null && columns.containsKey('status')) {
      warn('Blank or unsupported status');
    }
    for (final key in const ['reminder', 'recurrence', 'attachments']) {
      if (get(key)?.trim().isNotEmpty ?? false) {
        warn('Unsupported $key; not imported');
      }
    }
    final tags = <String, String>{};
    for (final part in (get('tags') ?? '').split(',')) {
      final tag = part.trim();
      if (tag.isNotEmpty) tags.putIfAbsent(tag.toLowerCase(), () => tag);
    }
    final rawDue = get('due')?.trim() ?? '';
    final zone = get('zone')?.trim() ?? '';
    final due = _parseDue(rawDue, zone, warn);
    tasks.add(
      TickCandidate(
        row: row,
        title: title,
        sourceId: get('id'),
        listName: get('list'),
        content: get('content'),
        timezone: get('zone'),
        priority: priority,
        status: status,
        due: due,
        dateOnly: due != null && rawDue.length == 10,
        tags: List.unmodifiable(tags.values),
        original: Map.unmodifiable({
          for (var i = 0; i < fields.length; i++) header[i]: fields[i],
        }),
      ),
    );
  }
  if (headerRow == 0) throw const FormatException('Missing TickTick header');
  return TickPreview._(tasks, issues, dataRows, headerRow);
}

final _iso = RegExp(
  r'^(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2})(?::(\d{2})(?:\.(\d{1,6}))?)?(Z|[+-]\d{2}:\d{2})?)?$',
);
final _offset = RegExp(r'^[+-](\d{2}):(\d{2})$');

DateTime? _parseDue(String value, String zone, void Function(String) warn) {
  final z = zone.toUpperCase();
  final named =
      z.isNotEmpty &&
      !const {'UTC', 'GMT', 'Z'}.contains(z) &&
      !_offset.hasMatch(z);
  if (named) warn('Unsupported named timezone');
  if (value.isEmpty) return null;
  DateTime? invalid() {
    warn('Invalid or unsupported due date');
    return null;
  }

  final m = _iso.firstMatch(value);
  if (m == null) return invalid();
  int n(int i) => int.parse(m[i] ?? '0');
  final y = n(1), mo = n(2), d = n(3), h = n(4), min = n(5), sec = n(6);
  final us = int.parse((m[7] ?? '').padRight(6, '0'));
  final utc = DateTime.utc(y, mo, d, h, min, sec, us ~/ 1000, us % 1000);
  if (y == 0 ||
      utc.year != y ||
      utc.month != mo ||
      utc.day != d ||
      h > 23 ||
      min > 59 ||
      sec > 59) {
    return invalid();
  }
  if (m[4] == null) {
    final local = DateTime(y, mo, d);
    return local.year == y && local.month == mo && local.day == d
        ? local
        : invalid();
  }
  if (m[8] == null && named) return null;
  final offset = m[8] ?? z;
  if (offset.isEmpty) {
    warn('No timezone; interpreted as device local time');
    final local = DateTime(y, mo, d, h, min, sec, us ~/ 1000, us % 1000);
    if (local.year != y ||
        local.month != mo ||
        local.day != d ||
        local.hour != h ||
        local.minute != min) {
      return invalid();
    }
    return local;
  }
  if (const {'UTC', 'GMT', 'Z'}.contains(offset)) return utc.toLocal();
  final match = _offset.firstMatch(offset);
  if (match == null) return invalid();
  final hours = int.parse(match[1]!), minutes = int.parse(match[2]!);
  if (hours > 14 || minutes > 59 || (hours == 14 && minutes != 0)) {
    return invalid();
  }
  final delta = (hours * 60 + minutes) * (offset.startsWith('-') ? -1 : 1);
  return utc.subtract(Duration(minutes: delta)).toLocal();
}

Iterable<List<String>> _records(String text) sync* {
  var i = text.startsWith('\uFEFF') ? 1 : 0;
  final end = text.length;
  while (i < end) {
    final fields = <String>[];
    while (true) {
      if (fields.length >= _maxFields) {
        throw const FormatException('Too many fields');
      }
      final quoted = i < end && text.codeUnitAt(i) == 34;
      if (quoted) i++;
      final start = i;
      var escaped = 0;
      while (i < end) {
        if (i - start - escaped > _maxField) {
          throw const FormatException('Field too large');
        }
        final c = text.codeUnitAt(i);
        if (c == 34) {
          if (!quoted) {
            throw FormatException('Quote in unquoted field', null, i);
          }
          if (i + 1 == end || text.codeUnitAt(i + 1) != 34) break;
          escaped++;
          i += 2;
        } else if (c == 13) {
          if (i + 1 == end || text.codeUnitAt(i + 1) != 10) {
            throw FormatException('Bare CR', null, i);
          }
          if (!quoted) break;
          i += 2;
        } else if (!quoted && (c == 44 || c == 10)) {
          break;
        } else {
          i++;
        }
      }
      if (i - start - escaped > _maxField) {
        throw const FormatException('Field too large');
      }
      if (quoted && i == end) throw const FormatException('Unclosed quote');
      final raw = text.substring(start, i);
      fields.add(escaped == 0 ? raw : raw.replaceAll('""', '"'));
      if (quoted) i++;
      if (i == end) break;
      final separator = text.codeUnitAt(i++);
      if (separator == 44) continue;
      if (separator == 13) {
        if (i == end || text.codeUnitAt(i++) != 10) {
          throw const FormatException('Bare CR');
        }
      } else if (separator != 10) {
        throw FormatException('Unexpected text after quote', null, i - 1);
      }
      break;
    }
    yield fields;
  }
}
