import 'package:doto/platform/global_capture.dart';
import 'package:doto/main.dart';
import 'package:doto/data/task_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  testWidgets(
    'adapter activation opens one focused capture dialog, saves once, and supports Escape',
    (tester) async {
      const channel = MethodChannel(GlobalCapture.channelName);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final input = find.byKey(const ValueKey('global-capture-input'));
      final store = await TaskStore.open(
        databaseFactoryFfiNoIsolate,
        inMemoryDatabasePath,
      );

      // Exercise the Flutter adapter, independently of native Windows key events.
      Future<void> activate() async {
        await messenger.handlePlatformMessage(
          channel.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('activated'),
          ),
          (_) {},
        );
        await tester.pumpAndSettle();
      }

      try {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(1280, 800);
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'setShortcut') {
            return null;
          }
          throw MissingPluginException('Unexpected method ${call.method}');
        });

        await tester.pumpWidget(
          DoToApp(
            store: store,
            capture: GlobalCapture(channel: channel),
          ),
        );
        await tester.pumpAndSettle();
        expect(input, findsNothing);

        await activate();
        await activate();
        expect(input, findsOneWidget);
        final editable = find.descendant(
          of: input,
          matching: find.byType(EditableText),
          matchRoot: true,
        );
        expect(editable, findsOneWidget);
        expect(
          tester.widget<EditableText>(editable).focusNode.hasFocus,
          isTrue,
        );

        await tester.enterText(input, 'Hotkey QA @14:30 #work *monthly');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();

        final tasks = await store.tasks();
        expect(tasks, hasLength(1));
        expect(tasks.single.title, 'Hotkey QA');
        expect(tasks.single.listId, isNull);
        expect(tasks.single.dueMinutes, 870);
        expect(tasks.single.recurrence, 'monthly');
        await tester.pumpAndSettle();
        expect(input, findsNothing);

        await activate();
        expect(input, findsOneWidget);
        await tester.enterText(input, 'Canceled capture');
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(input, findsNothing);

        final remaining = await store.tasks();
        expect(remaining, hasLength(1));
        expect(remaining.single.title, 'Hotkey QA');
      } finally {
        try {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
        } finally {
          messenger.setMockMethodCallHandler(channel, null);
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          await store.close();
        }
      }
    },
  );
}
