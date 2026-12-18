part of '../main.dart';

class _TimeWheels extends StatefulWidget {
  const _TimeWheels(this.initial, {required this.duration});
  final int initial;
  final bool duration;
  @override
  State<_TimeWheels> createState() => _TimeWheelsState();
}

class _TimeWheelsState extends State<_TimeWheels> {
  late final hours = FixedExtentScrollController(
    initialItem: widget.initial ~/ 60,
  );
  late final minutes = FixedExtentScrollController(
    initialItem: widget.initial % 60,
  );
  late int value = widget.initial;
  @override
  void dispose() {
    hours.dispose();
    minutes.dispose();
    super.dispose();
  }

  void confirm() {
    final result = hours.selectedItem * 60 + minutes.selectedItem;
    if (!widget.duration || result != 0) Navigator.pop(context, result);
  }

  Widget wheel(bool hour) {
    final controller = hour ? hours : minutes;
    final count = hour ? 24 : 60;
    final name = hour ? 'Часы' : 'Минуты';
    void step(int delta) => controller.jumpToItem(
      (controller.selectedItem + delta).clamp(0, count - 1),
    );
    return Expanded(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(name),
          CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.arrowUp): () => step(-1),
              const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
                  step(1),
              const SingleActivator(LogicalKeyboardKey.enter): confirm,
            },
            child: Focus(
              autofocus: hour,
              child: Builder(
                builder: (ctx) {
                  final focused = Focus.of(ctx).hasFocus;
                  final scheme = Theme.of(ctx).colorScheme;
                  return SizedBox(
                    height: 144,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        Container(
                          height: 48,
                          decoration: BoxDecoration(
                            color: scheme.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(10),
                            border: focused
                                ? Border.all(color: scheme.primary)
                                : null,
                          ),
                        ),
                        ScrollConfiguration(
                          behavior: ScrollConfiguration.of(ctx).copyWith(
                            dragDevices: {...PointerDeviceKind.values},
                          ),
                          child: ListWheelScrollView.useDelegate(
                            key: ValueKey(
                              hour ? 'wheel-hours' : 'wheel-minutes',
                            ),
                            controller: controller,
                            itemExtent: 48,
                            physics: const FixedExtentScrollPhysics(),
                            diameterRatio: 2.5,
                            onSelectedItemChanged: (i) => setState(
                              () => value = hour
                                  ? i * 60 + value % 60
                                  : value ~/ 60 * 60 + i,
                            ),
                            childDelegate: ListWheelChildBuilderDelegate(
                              childCount: count,
                              builder: (context, i) => GestureDetector(
                                behavior: HitTestBehavior.opaque,
                                onTap: () {
                                  Focus.of(ctx).requestFocus();
                                  controller.jumpToItem(i);
                                },
                                child: Center(
                                  child: Text(
                                    _two(i),
                                    style: Theme.of(ctx).textTheme.titleLarge,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.duration ? 'Длительность' : 'Выберите время'),
    content: SizedBox(
      width: 260,
      child: SingleChildScrollView(
        child: Row(children: [wheel(true), const Text(':'), wheel(false)]),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('Отмена'),
      ),
      FilledButton(
        key: const ValueKey('wheel-confirm'),
        onPressed: widget.duration && value == 0 ? null : confirm,
        child: const Text('Готово'),
      ),
    ],
  );
}
