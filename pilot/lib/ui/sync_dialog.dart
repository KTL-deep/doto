import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../sync/session.dart';
import 'sync_conflicts.dart';

enum _Action { discover, create, join, sync }

class SyncDialog extends StatefulWidget {
  const SyncDialog({super.key, required this.session});

  final SyncSession session;

  @override
  State<SyncDialog> createState() => _SyncDialogState();
}

class _SyncDialogState extends State<SyncDialog> {
  final _server = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _passwordFocus = FocusNode();
  final _conflictsFocus = FocusNode();
  final _scroll = ScrollController();
  final _form = GlobalKey<FormState>();
  final _feedbackKey = GlobalKey();

  SyncConfig? _config;
  SyncSessionResult? _result;
  List<String> _datasets = const [];
  String? _selected;
  _Action? _confirmation;
  _Action? _running;
  bool _loading = true;
  bool _readFailed = false;
  bool _completed = false;
  bool _closing = false;

  bool get _busy => _loading || _running != null;
  bool get _bound => _config?.datasetId != null;
  bool get _locked => _busy || _confirmation != null;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _password.clear();
    _password.dispose();
    _passwordFocus.dispose();
    _conflictsFocus.dispose();
    _server.dispose();
    _username.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (!_loading) {
      setState(() {
        _loading = true;
        _readFailed = false;
      });
    }
    try {
      final config = await widget.session.readConfig();
      if (!mounted) return;
      if (config != null) {
        _server.text = config.baseUrl;
        _username.text = config.username;
      }
      setState(() {
        _config = config;
        _loading = false;
        _readFailed = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _readFailed = true;
      });
    }
  }

  void _close() {
    if (_busy || _closing) return;
    if (_confirmation != null) {
      _cancelConfirmation();
      return;
    }
    _closing = true;
    _password.clear();
    Navigator.of(context).pop<bool>(_completed);
  }

  Future<void> _openConflicts() async {
    if (!_bound || _locked || _closing) return;
    FocusScope.of(context).unfocus();
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => SyncConflictsPage(session: widget.session),
      ),
    );
    if (!mounted || _closing) return;
    if (changed == true) {
      setState(() {
        _completed = true;
        _result = null;
      });
    }
    _conflictsFocus.requestFocus();
  }

  Widget _conflictsButton() {
    return OutlinedButton.icon(
      key: const ValueKey('sync-conflicts'),
      focusNode: _conflictsFocus,
      onPressed: _locked ? null : _openConflicts,
      icon: const Icon(Icons.compare_arrows, size: 20),
      label: const Text('Сравнить версии', textAlign: TextAlign.center),
    );
  }

  void _cancelConfirmation() {
    if (_busy) return;
    setState(() => _confirmation = null);
  }

  void _accountChanged(String _) {
    if (_datasets.isEmpty && _selected == null && _result == null) return;
    setState(() {
      _datasets = const [];
      _selected = null;
      _result = null;
    });
  }

  void _revealFeedback() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _closing) return;
      final target = _feedbackKey.currentContext;
      if (target != null) {
        Scrollable.ensureVisible(
          target,
          alignment: 0.1,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
      }
    });
  }

  String? _validateServer(String? value) {
    final input = value ?? '';
    if (input.isEmpty) return 'Укажите адрес Nextcloud';
    if (SyncEndpoint.parse(input, 'user') == null) {
      return 'Укажите корректный HTTPS-адрес';
    }
    final path = Uri.parse(input).pathSegments.map((s) => s.toLowerCase());
    if (path.contains('remote.php') || path.contains('index.php')) {
      return 'Укажите корневой адрес без пути WebDAV';
    }
    return null;
  }

  String? _validateUsername(String? value) {
    if (value == null || value.isEmpty) return 'Укажите имя пользователя';
    if (SyncEndpoint.parse('https://cloud.example.org', value) == null) {
      return 'Проверьте имя пользователя и пробелы';
    }
    return null;
  }

  String? _validatePassword(String? value) {
    if (value == null || value.isEmpty) return 'Введите пароль приложения';
    if (RegExp(r'[\x00\r\n]').hasMatch(value)) {
      return 'Проверьте пароль приложения';
    }
    return null;
  }

  void _request(_Action action) {
    if (_locked || _readFailed || _closing) return;
    if (!(_form.currentState?.validate() ?? false)) {
      if (_password.text.isEmpty &&
          (_bound ||
              (_validateServer(_server.text) == null &&
                  _validateUsername(_username.text) == null))) {
        _passwordFocus.requestFocus();
      }
      return;
    }
    if (action == _Action.join && _selected == null) return;
    FocusScope.of(context).unfocus();
    if (action == _Action.create || action == _Action.join) {
      setState(() {
        _result = null;
        _confirmation = action;
      });
      _revealFeedback();
    } else {
      _execute(action);
    }
  }

  Future<void> _execute(_Action action) async {
    if (_busy || _closing || _readFailed) return;
    if ((action == _Action.create || action == _Action.join) &&
        _confirmation != action) {
      return;
    }
    if (action == _Action.join && _selected == null) return;
    final session = widget.session;
    final server = _server.text;
    final username = _username.text;
    final selected = _selected;
    FocusScope.of(context).unfocus();
    setState(() {
      _confirmation = null;
      _running = action;
      _result = null;
    });

    SyncSessionResult result;
    try {
      result = await switch (action) {
        _Action.discover => session.discover(
          baseUrl: server,
          username: username,
          appPassword: _password.text,
        ),
        _Action.create => session.create(
          baseUrl: server,
          username: username,
          appPassword: _password.text,
          createMissingCollection: true,
        ),
        _Action.join => session.join(
          baseUrl: server,
          username: username,
          appPassword: _password.text,
          datasetId: selected,
        ),
        _Action.sync => session.syncNow(appPassword: _password.text),
      };
    } catch (_) {
      result = const SyncSessionResult(SyncSessionStatus.localFailure);
    }
    if (!mounted) return;
    if (result.succeeded || result.status == SyncSessionStatus.discovered) {
      _password.clear();
    }

    // A coordinator can commit a binding even when verification fails.
    // Refresh local configuration without issuing another remote request.
    SyncConfig? refreshed;
    var refreshFailed = false;
    if (action != _Action.discover) {
      try {
        refreshed = await session.readConfig();
      } catch (_) {
        refreshFailed = true;
      }
    }
    if (!mounted) return;
    setState(() {
      _running = null;
      _result = result;
      _completed = _completed || result.succeeded;
      _readFailed = refreshFailed;
      if (refreshed?.datasetId != null) {
        _config = refreshed;
        _datasets = const [];
        _selected = null;
      } else if (result.succeeded) {
        // Do not offer a second initialization if a saved binding is unreadable.
        _readFailed = true;
      } else if (result.status == SyncSessionStatus.discovered ||
          result.status == SyncSessionStatus.existingDataset ||
          result.status == SyncSessionStatus.missingDataset) {
        _datasets = result.datasets;
        _selected = null;
      }
    });
    _revealFeedback();
  }

  @override
  Widget build(BuildContext context) {
    final inherited = Theme.of(context);
    final dark = inherited.brightness == Brightness.dark;
    final paper = dark ? const Color(0xFF202326) : const Color(0xFFFCFBF8);
    final ink = dark ? const Color(0xFFF2F1EC) : const Color(0xFF25292D);
    final muted = dark ? const Color(0xFFBBC1C5) : const Color(0xFF5D646A);
    final line = dark ? const Color(0xFF41464A) : const Color(0xFFDEDFDC);
    final panel = dark ? const Color(0xFF2B2F32) : const Color(0xFFF1F2EF);
    final colors =
        ColorScheme.fromSeed(
          seedColor: const Color(0xFF414D55),
          brightness: inherited.brightness,
        ).copyWith(
          primary: ink,
          onPrimary: paper,
          surface: paper,
          onSurface: ink,
          onSurfaceVariant: muted,
          outlineVariant: line,
          surfaceContainerLow: panel,
        );
    final outline = OutlineInputBorder(
      borderRadius: BorderRadius.circular(12),
      borderSide: BorderSide(color: line),
    );
    final theme = inherited.copyWith(
      colorScheme: colors,
      textTheme: inherited.textTheme.apply(bodyColor: ink, displayColor: ink),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: paper,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 14,
          vertical: 16,
        ),
        border: outline,
        enabledBorder: outline,
        focusedBorder: outline.copyWith(
          borderSide: BorderSide(color: ink, width: 1.6),
        ),
        errorMaxLines: 3,
        labelStyle: TextStyle(color: muted),
      ),
    );
    return Theme(
      data: theme,
      child: PopScope<bool>(
        canPop: false,
        onPopInvokedWithResult: (didPop, result) {
          if (!didPop) _close();
        },
        child: Dialog(
          backgroundColor: paper,
          surfaceTintColor: Colors.transparent,
          elevation: 8,
          insetPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 16,
          ),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(24),
          ),
          clipBehavior: Clip.antiAlias,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520, maxHeight: 760),
            child: Builder(builder: _content),
          ),
        ),
      ),
    );
  }

  Widget _content(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final text = theme.textTheme;
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): _close},
      child: FocusTraversalGroup(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final compact = constraints.maxWidth < 400;
            final padding = compact ? 16.0 : 24.0;
            final short = constraints.maxHeight < 360;
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    padding,
                    short ? 4 : 12,
                    8,
                    short ? 4 : 10,
                  ),
                  child: Row(
                    children: [
                      if (!compact) ...[
                        Container(
                          width: 40,
                          height: 40,
                          decoration: BoxDecoration(
                            color: colors.surfaceContainerLow,
                            borderRadius: BorderRadius.circular(13),
                          ),
                          child: const Icon(
                            Icons.cloud_sync_outlined,
                            size: 23,
                          ),
                        ),
                        const SizedBox(width: 12),
                      ],
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              'Синхронизация',
                              style: text.titleLarge?.copyWith(
                                fontSize: compact ? 19 : 21,
                                fontWeight: FontWeight.w700,
                                letterSpacing: -0.4,
                              ),
                            ),
                            if (!short)
                              Text(
                                'DoTo  ·  Nextcloud',
                                style: text.bodySmall?.copyWith(
                                  color: colors.onSurfaceVariant,
                                ),
                              ),
                          ],
                        ),
                      ),
                      IconButton(
                        key: const ValueKey('sync-close'),
                        tooltip: _confirmation == null ? 'Закрыть' : 'Назад',
                        onPressed: _busy ? null : _close,
                        icon: Icon(
                          _confirmation == null
                              ? Icons.close
                              : Icons.arrow_back,
                        ),
                      ),
                    ],
                  ),
                ),
                if (_busy)
                  const LinearProgressIndicator(minHeight: 2)
                else
                  Divider(height: 1, color: colors.outlineVariant),
                Flexible(
                  child: Scrollbar(
                    controller: _scroll,
                    child: SingleChildScrollView(
                      controller: _scroll,
                      padding: EdgeInsets.fromLTRB(padding, 16, padding, 18),
                      keyboardDismissBehavior:
                          ScrollViewKeyboardDismissBehavior.onDrag,
                      child: _loading
                          ? const _Notice(
                              icon: Icons.folder_open_outlined,
                              message: 'Читаем настройки на устройстве…',
                            )
                          : _readFailed
                          ? Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                if (_result != null) _status(),
                                const SizedBox(height: 8),
                                const _Notice(
                                  icon: Icons.error_outline,
                                  error: true,
                                  message:
                                      'Не удалось прочитать настройки на устройстве. Проверьте доступ к локальным данным.',
                                ),
                              ],
                            )
                          : _formBody(context),
                    ),
                  ),
                ),
                Divider(height: 1, color: colors.outlineVariant),
                Padding(
                  padding: EdgeInsets.symmetric(
                    horizontal: padding,
                    vertical: short ? 4 : 12,
                  ),
                  child: _footer(context),
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _formBody(BuildContext context) {
    final theme = Theme.of(context);
    final secondary = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      height: 1.45,
    );
    return Form(
      key: _form,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_bound) ...[
            _Account(config: _config!),
            const SizedBox(height: 12),
            _conflictsButton(),
            const SizedBox(height: 4),
            Text(
              'Конфликты можно проверить на устройстве без пароля и подключения к сети.',
              style: secondary,
            ),
          ] else ...[
            TextFormField(
              key: const ValueKey('sync-server'),
              controller: _server,
              enabled: !_locked,
              validator: _validateServer,
              onChanged: _accountChanged,
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.next,
              autocorrect: false,
              enableSuggestions: false,
              autofillHints: null,
              decoration: const InputDecoration(
                labelText: 'Адрес Nextcloud',
                hintText: 'https://cloud.example.org',
                prefixIcon: Icon(Icons.https_outlined, size: 20),
              ),
            ),
            const SizedBox(height: 5),
            Text('Корневой HTTPS-адрес, без пути WebDAV.', style: secondary),
            const SizedBox(height: 14),
            TextFormField(
              key: const ValueKey('sync-username'),
              controller: _username,
              enabled: !_locked,
              validator: _validateUsername,
              onChanged: _accountChanged,
              textInputAction: TextInputAction.next,
              autocorrect: false,
              enableSuggestions: false,
              autofillHints: null,
              decoration: const InputDecoration(
                labelText: 'Имя пользователя',
                prefixIcon: Icon(Icons.person_outline, size: 21),
              ),
            ),
          ],
          const SizedBox(height: 14),
          Shortcuts(
            shortcuts: const <ShortcutActivator, Intent>{
              SingleActivator(LogicalKeyboardKey.keyC, control: true):
                  DoNothingAndStopPropagationIntent(),
              SingleActivator(LogicalKeyboardKey.keyX, control: true):
                  DoNothingAndStopPropagationIntent(),
              SingleActivator(LogicalKeyboardKey.keyC, meta: true):
                  DoNothingAndStopPropagationIntent(),
              SingleActivator(LogicalKeyboardKey.keyX, meta: true):
                  DoNothingAndStopPropagationIntent(),
              SingleActivator(LogicalKeyboardKey.insert, control: true):
                  DoNothingAndStopPropagationIntent(),
              SingleActivator(LogicalKeyboardKey.delete, shift: true):
                  DoNothingAndStopPropagationIntent(),
            },
            child: TextFormField(
              key: const ValueKey('sync-password'),
              controller: _password,
              focusNode: _passwordFocus,
              enabled: !_locked,
              obscureText: true,
              enableInteractiveSelection: false,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              autofillHints: null,
              keyboardType: TextInputType.visiblePassword,
              textInputAction: TextInputAction.done,
              validator: _validatePassword,
              onFieldSubmitted: (_) {
                if (_bound) {
                  _request(_Action.sync);
                } else if (_selected != null) {
                  _request(_Action.join);
                } else {
                  _request(_Action.discover);
                }
              },
              decoration: const InputDecoration(
                labelText: 'Пароль приложения',
                prefixIcon: Icon(Icons.key_outlined, size: 21),
              ),
            ),
          ),
          const SizedBox(height: 7),
          Text(
            'В Nextcloud откройте «Личные настройки» → «Безопасность» → «Устройства и сеансы» → «Создать пароль приложения».',
            style: secondary,
          ),
          const SizedBox(height: 4),
          Text(
            'DoTo не сохраняет пароль. Вводите его для каждого запроса.',
            style: secondary,
          ),
          if (_confirmation != null) ...[
            const SizedBox(height: 16),
            _confirmationPanel(context),
          ] else ...[
            if (_result != null) ...[const SizedBox(height: 14), _status()],
            if (!_bound && _datasets.isNotEmpty) ...[
              const SizedBox(height: 16),
              Text(
                'Выберите набор данных',
                style: theme.textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'Сверьте UUID с идентификатором на другом устройстве.',
                style: secondary,
              ),
              const SizedBox(height: 8),
              for (final id in _datasets) ...[
                _DatasetChoice(
                  id: id,
                  selected: _selected == id,
                  onTap: _busy ? null : () => setState(() => _selected = id),
                ),
                const SizedBox(height: 6),
              ],
            ],
            if (!_bound) ...[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                key: const ValueKey('sync-discover'),
                onPressed: _busy ? null : () => _request(_Action.discover),
                icon: const Icon(Icons.search, size: 19),
                label: Text(
                  _datasets.isEmpty ? 'Найти наборы данных' : 'Повторить поиск',
                ),
              ),
            ],
            const SizedBox(height: 16),
            const _Notice(
              icon: Icons.info_outline,
              message:
                  'Синхронизируются только задачи, списки, метки и подзадачи. Таймеры, привычки и напоминания остаются на устройстве.\n\nКопия для восстановления хранится только на этом устройстве.',
            ),
          ],
        ],
      ),
    );
  }

  Widget _confirmationPanel(BuildContext context) {
    final create = _confirmation == _Action.create;
    final theme = Theme.of(context);
    return Container(
      key: _feedbackKey,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: theme.colorScheme.outlineVariant),
      ),
      child: Semantics(
        liveRegion: true,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              create ? 'Создать набор данных?' : 'Объединить данные?',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              create
                  ? 'Задачи, списки, метки и подзадачи покинут устройство и будут отправлены в Nextcloud.'
                  : 'DoTo объединит местные задачи, списки, метки и подзадачи с выбранным набором. Изменения будут переданы в обе стороны.',
            ),
            const SizedBox(height: 10),
            Text(
              _server.text,
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            Text(_username.text),
            const SizedBox(height: 10),
            if (create)
              const Text(
                'Новый набор получит уникальный UUID. Если папки DoTo ещё нет, будет создана только эта папка. Существующий набор не будет заменён.',
              )
            else ...[
              const Text('UUID выбранного набора'),
              const SizedBox(height: 4),
              Text(
                _selected!,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
              ),
            ],
            const SizedBox(height: 10),
            const Text('Копия для восстановления останется на устройстве.'),
          ],
        ),
      ),
    );
  }

  Widget _status() {
    final result = _result!;
    final success = result.succeeded;
    final neutral =
        result.status == SyncSessionStatus.discovered ||
        result.status == SyncSessionStatus.cancelled ||
        result.status == SyncSessionStatus.existingDataset;
    return _Notice(
      key: _feedbackKey,
      icon: success
          ? Icons.check_circle_outline
          : neutral
          ? Icons.info_outline
          : Icons.error_outline,
      error: !success && !neutral,
      message: _message(result),
    );
  }

  Widget _footer(BuildContext context) {
    if (_busy) {
      return Semantics(
        liveRegion: true,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Text(switch (_running) {
            _Action.discover => 'Ищем наборы данных…',
            _Action.create => 'Создаём набор данных…',
            _Action.join => 'Объединяем данные…',
            _Action.sync => 'Синхронизируем данные…',
            null => 'Читаем настройки…',
          }, textAlign: TextAlign.center),
        ),
      );
    }
    final confirming = _confirmation != null;
    final joining = _selected != null;
    final String label;
    final VoidCallback callback;
    if (_readFailed) {
      label = 'Прочитать снова';
      callback = _load;
    } else if (confirming) {
      final action = _confirmation!;
      label = action == _Action.create ? 'Создать и отправить' : 'Объединить';
      callback = () => _execute(action);
    } else if (_bound) {
      label = 'Синхронизировать';
      callback = () => _request(_Action.sync);
    } else if (joining) {
      label = 'Подключить набор';
      callback = () => _request(_Action.join);
    } else {
      label = 'Создать набор';
      callback = () => _request(_Action.create);
    }
    return OverflowBar(
      alignment: MainAxisAlignment.end,
      overflowAlignment: OverflowBarAlignment.end,
      overflowDirection: VerticalDirection.up,
      spacing: 8,
      overflowSpacing: 4,
      children: [
        TextButton(
          key: const ValueKey('sync-secondary'),
          onPressed: confirming ? _cancelConfirmation : _close,
          child: Text(
            confirming
                ? 'Отмена'
                : _completed
                ? 'Готово'
                : 'Закрыть',
          ),
        ),
        FilledButton(
          key: ValueKey(confirming ? 'sync-confirm' : 'sync-primary'),
          onPressed: callback,
          style: FilledButton.styleFrom(
            minimumSize: const Size(0, 44),
            padding: const EdgeInsets.symmetric(horizontal: 17, vertical: 12),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
          ),
          child: Text(label, textAlign: TextAlign.center),
        ),
      ],
    );
  }
}

class _Account extends StatelessWidget {
  const _Account({required this.config});
  final SyncConfig config;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final caption = theme.textTheme.bodySmall?.copyWith(
      color: theme.colorScheme.onSurfaceVariant,
    );
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.link, size: 18),
              const SizedBox(width: 7),
              Expanded(
                child: Text(
                  'Набор подключён',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text('Сервер', style: caption),
          Text(config.baseUrl),
          const SizedBox(height: 7),
          Text('Пользователь', style: caption),
          Text(config.username),
          const SizedBox(height: 7),
          Text('UUID набора данных', style: caption),
          SelectableText(
            config.datasetId!,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
          ),
        ],
      ),
    );
  }
}

class _DatasetChoice extends StatelessWidget {
  const _DatasetChoice({
    required this.id,
    required this.selected,
    required this.onTap,
  });
  final String id;
  final bool selected;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      selected: selected,
      inMutuallyExclusiveGroup: true,
      button: true,
      child: Material(
        color: selected ? colors.surfaceContainerLow : colors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(
            color: selected ? colors.primary : colors.outlineVariant,
          ),
        ),
        child: InkWell(
          key: ValueKey('sync-dataset-$id'),
          borderRadius: BorderRadius.circular(12),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 13),
            child: Row(
              children: [
                Icon(
                  selected
                      ? Icons.radio_button_checked
                      : Icons.radio_button_unchecked,
                  size: 20,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    id,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 13,
                      height: 1.4,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({
    super.key,
    required this.icon,
    required this.message,
    this.error = false,
  });
  final IconData icon;
  final String message;
  final bool error;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final foreground = error
        ? colors.onErrorContainer
        : colors.onSurfaceVariant;
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: error ? colors.errorContainer : colors.surfaceContainerLow,
          borderRadius: BorderRadius.circular(13),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 18, color: foreground),
            const SizedBox(width: 9),
            Expanded(
              child: Text(
                message,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: foreground,
                  height: 1.45,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _message(SyncSessionResult result) => switch (result.status) {
  SyncSessionStatus.synced => 'Синхронизация завершена. Данные обновлены.',
  SyncSessionStatus.discovered =>
    result.datasets.isEmpty
        ? 'В папке DoTo нет наборов данных. Можно создать новый набор.'
        : 'Найдено наборов: ${result.datasets.length}. Выберите UUID и снова введите пароль приложения.',
  SyncSessionStatus.cancelled => 'Операция отменена.',
  SyncSessionStatus.invalidConfiguration =>
    'Проверьте адрес Nextcloud, имя пользователя и пароль приложения.',
  SyncSessionStatus.notConfigured =>
    'Синхронизация ещё не настроена. Откройте настройки заново.',
  SyncSessionStatus.selectionRequired => 'Сначала выберите UUID набора данных.',
  SyncSessionStatus.alreadyBound =>
    'На устройстве уже есть привязка к другому набору. Проверьте UUID.',
  SyncSessionStatus.existingDataset =>
    'В папке DoTo уже есть набор данных. Найдите его и выберите нужный UUID.',
  SyncSessionStatus.missingCollection =>
    'Папка DoTo не найдена. Проверьте аккаунт и адрес сервера.',
  SyncSessionStatus.missingDataset =>
    'Выбранный набор не найден на сервере. Проверьте аккаунт и UUID.',
  SyncSessionStatus.unauthorized =>
    'Не удалось войти. Проверьте имя пользователя и пароль приложения.',
  SyncSessionStatus.forbidden =>
    'Nextcloud отказал в доступе. Проверьте права на папку DoTo.',
  SyncSessionStatus.redirect =>
    'Сервер перенаправляет запрос. Укажите прямой HTTPS-адрес Nextcloud.',
  SyncSessionStatus.invalidRemote =>
    'Сервер вернул данные в неподдерживаемом формате. Проверьте папку DoTo.',
  SyncSessionStatus.limitExceeded =>
    'Превышен допустимый объём данных или число файлов.',
  SyncSessionStatus.rollback =>
    'Обнаружена более ранняя версия данных на сервере. Синхронизация остановлена.',
  SyncSessionStatus.invalidHistory =>
    'История изменений повреждена или несовместима. Синхронизация остановлена.',
  SyncSessionStatus.unconfirmed =>
    'Сервер не подтвердил запись. Проверьте подключение перед следующей попыткой.',
  SyncSessionStatus.contention =>
    'Данные меняются или уже идёт синхронизация. Дождитесь её завершения.',
  SyncSessionStatus.retryable =>
    'Сервер временно недоступен. Повторите операцию позже.',
  SyncSessionStatus.transportFailure =>
    'Не удалось связаться с Nextcloud. Проверьте адрес и подключение к сети.',
  SyncSessionStatus.localFailure =>
    'Не удалось обработать локальные данные. Проверьте доступ к хранилищу и свободное место.',
};
