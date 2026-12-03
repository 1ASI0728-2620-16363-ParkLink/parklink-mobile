import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_driver/data/repositories/parking_repository.dart';
import 'package:mobile_driver/data/services/voice_input_service.dart';
import 'package:mobile_driver/ui/core/app_bottom_sheet.dart';
import 'package:mobile_driver/ui/core/app_theme.dart';
import 'package:mobile_driver/ui/features/parking/view_models/copilot_view_model.dart';
import 'package:mobile_driver/ui/features/parking/view_models/voice_reply.dart';
import 'package:mobile_driver/ui/features/parking/views/copilot_avatar.dart';
import 'package:mobile_driver/ui/features/parking/views/copilot_sheet.dart';
import 'package:mobile_driver/ui/features/parking/views/parklink_app.dart';
import 'package:speech_to_text/speech_to_text.dart';

class FakeVoice implements VoiceInput {
  int starts = 0, stops = 0;
  void Function(String, bool)? onText;
  @override
  bool listening = false;
  @override
  Future<bool> start({
    required void Function(String text, bool isFinal) onText,
    void Function(double level)? onLevel,
    void Function()? onStopped,
  }) async {
    starts++;
    listening = true;
    this.onText = onText;
    return true;
  }

  @override
  Future<void> stop() async {
    stops++;
    listening = false;
  }

  @override
  Future<void> cancel() async => listening = false;
}

class FakeSpeaker implements VoiceOutput {
  final spoken = <String>[];

  Completer<void>? playback;

  @override
  Future<void> speak(String text) async {
    spoken.add(text);
    await playback?.future;
  }

  @override
  Future<void> stop() async {}
}

const garage = {
  'id': 's1',
  'revision': 1,
  'distance_m': 120,
  'body': {
    'title': 'Garage',
    'address': 'Lima',
    'hourlyRate': 850,
    'description': '',
    'latitude': -12.0464,
    'longitude': -77.0428,
    'features': <String>[],
  },
};

const proposalEntry = CopilotEntry(
  user: false,
  text: 'Preparé [DEMO] Garage.',
  data: {
    'proposal': {
      'confirmationId': 'k1',
      'summary': {
        'title': 'Garage',
        'action': 'hold_and_pay',
        'amount': 850,
        'policy': 'Reembolso total con 60 minutos.',
      },
    },
  },
);

Map<String, dynamic> reservation(String status) => {
  'id': 'r1',
  'code': 'PL-1',
  'status': status,
  'amount': 1500,
  'start_time': '2030-01-01T12:00:00Z',
  'end_time': '2030-01-01T13:00:00Z',
  'expires_at': '2030-01-01T12:10:00Z',
};

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  testWidgets('text inside app sheets defaults to black, not inherited white', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: buildAppTheme(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => showAppBottomSheet<void>(
                context: context,
                builder: (_) => const Text('Plain sheet text'),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    final style = DefaultTextStyle.of(
      tester.element(find.text('Plain sheet text')),
    ).style;
    expect(style.color, appBlack);
  });

  testWidgets(
    'Copilot starts dictation on open and sends the final transcript',
    (tester) async {
      final sent = <String>[];
      final repo = ParkingRepository(
        client: MockClient((request) async {
          if (request.url.path == '/copilot/chat') {
            sent.add((jsonDecode(request.body) as Map)['message'] as String);
            return http.Response(
              jsonEncode({'conversationId': 'c1', 'message': 'Listo'}),
              200,
            );
          }
          return http.Response(
            jsonEncode({'runtimeReady': true, 'inferenceEnabled': true}),
            200,
          );
        }),
      );
      final vm = CopilotViewModel(repo);
      final voice = FakeVoice();
      final speaker = FakeSpeaker()..playback = Completer<void>();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CopilotSheet(viewModel: vm, voice: voice, speaker: speaker),
          ),
        ),
      );
      await tester.pump();
      expect(voice.starts, 1);
      expect(find.byType(CopilotAvatar), findsWidgets);
      expect(find.byTooltip('Detener dictado'), findsOneWidget);

      voice.onText!('Busca el más', false);
      await tester.pump();
      expect(find.text('Busca el más'), findsOneWidget);
      expect(sent, isEmpty);

      voice.onText!('Busca el más barato', true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(sent, ['Busca el más barato']);
      expect(speaker.spoken, hasLength(1));
      expect(voice.starts, 1, reason: 'never listens over the spoken reply');
      final oldResult = voice.onText!;
      speaker.playback!.complete();
      await tester.pump();
      expect(voice.starts, 2);
      oldResult('sí', true);
      await tester.pump();
      expect(sent, ['Busca el más barato'], reason: 'ignores late callbacks');
      vm.dispose();
    },
  );

  testWidgets('recognition waits for the final words and microphone release', (
    tester,
  ) async {
    const channel = MethodChannel('plugin.csdcorp.com/speech_to_text');
    const codec = StandardMethodCodec();
    final messenger = tester.binding.defaultBinaryMessenger;
    Future<void> emit(String method, String payload) async {
      await messenger.handlePlatformMessage(
        channel.name,
        codec.encodeMethodCall(MethodCall(method, payload)),
        null,
      );
    }

    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'locales':
          return ['es_PE:Español'];
        case 'listen':
          await emit('notifyStatus', 'listening');
          return true;
        default:
          return true;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final voice = SpeechVoiceInput(SpeechToText.withMethodChannel());
    final events = <String>[];
    final started = voice.start(
      onText: (text, finalResult) => events.add('$text:$finalResult'),
      onStopped: () => events.add('stopped'),
    );
    await tester.pump();
    expect(await started, isTrue);
    await emit('notifyStatus', 'notListening');
    expect(events, isEmpty);
    await emit(
      'textRecognition',
      jsonEncode({
        'alternates': [
          {'recognizedWords': 'Sí, confirmo', 'confidence': 0.95},
        ],
        'resultType': 2,
      }),
    );
    expect(events, isEmpty);
    await emit('notifyStatus', 'done');
    expect(events, ['Sí, confirmo:true', 'stopped']);
    await voice.cancel();
  });

  test('confirm returns the server-verified reservation', () async {
    final repo = ParkingRepository(
      client: MockClient((request) async {
        final path = request.url.path;
        if (path == '/copilot/confirm/k1') return http.Response('{}', 200);
        if (path == '/copilot/commands/k1') {
          return http.Response(
            jsonEncode({
              'status': 'SUCCEEDED',
              'result': {'reservationId': 'r1'},
            }),
            200,
          );
        }
        return http.Response(jsonEncode(reservation('CONFIRMED')), 200);
      }),
    );
    final vm = CopilotViewModel(repo);
    final result = await vm.confirm('k1', waitForPayment: true);
    expect(result?['status'], 'CONFIRMED');
    expect(await vm.confirm('k1'), isNull, reason: 'never confirms twice');
    vm.dispose();
  });

  testWidgets(
    'Copilot payment closes the sheet with the reservation for the shared confirmation screen',
    (tester) async {
      final repo = ParkingRepository(
        client: MockClient((request) async {
          final path = request.url.path;
          if (path == '/copilot/status') {
            return http.Response(jsonEncode({'runtimeReady': true}), 200);
          }
          if (path == '/copilot/confirm/k1') return http.Response('{}', 200);
          if (path == '/copilot/commands/k1') {
            return http.Response(
              jsonEncode({
                'status': 'SUCCEEDED',
                'result': {'reservationId': 'r1'},
              }),
              200,
            );
          }
          return http.Response(jsonEncode(reservation('CONFIRMED')), 200);
        }),
      );
      final vm = CopilotViewModel(repo)
        ..debugAddEntry(
          const CopilotEntry(
            user: false,
            text: 'Revisa el resumen.',
            data: {
              'proposal': {
                'confirmationId': 'k1',
                'summary': {
                  'title': 'Garage',
                  'action': 'hold_and_pay',
                  'amount': 1500,
                  'policy': 'Reembolso total con 60 minutos.',
                },
              },
            },
          ),
        );
      Object? popped;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async =>
                    popped = await Navigator.of(context).push<Object>(
                      MaterialPageRoute(
                        builder: (_) => Scaffold(
                          body: CopilotSheet(
                            viewModel: vm,
                            autoListen: false,
                            speaker: FakeSpeaker(),
                          ),
                        ),
                      ),
                    ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      await tester.ensureVisible(find.text('Pagar y reservar'));
      await tester.tap(find.text('Pagar y reservar'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(popped, isA<CopilotReservation>());
      expect(
        (popped! as CopilotReservation).reservation['status'],
        'CONFIRMED',
      );
      vm.dispose();
    },
  );

  testWidgets('payment screen re-checks status when the app resumes', (
    tester,
  ) async {
    var calls = 0;
    final repo = ParkingRepository(
      client: MockClient((request) async {
        calls++;
        return http.Response(jsonEncode(reservation('CONFIRMED')), 200);
      }),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PaymentSheet(
            repository: repo,
            reservation: reservation('PENDING_PAYMENT'),
          ),
        ),
      ),
    );
    expect(find.text('Reserva confirmada'), findsNothing);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(calls, 1);
    expect(find.text('Reserva confirmada'), findsOneWidget);
  });

  test(
    'default schedule is today, one hour ahead, rounded, lasting one hour',
    () {
      final now = DateTime.utc(2030, 1, 1, 15, 2); // 10:02 Lima
      final (start, end) = defaultCopilotInterval(now);
      expect(start, DateTime.utc(2030, 1, 1, 16, 5));
      expect(end.difference(start), const Duration(hours: 1));
      expect(copilotIntervalLabel(start, end, now), 'Hoy · 11:05 – 12:05');
    },
  );

  testWidgets('sheet always has a schedule and has a single close button', (
    tester,
  ) async {
    final repo = ParkingRepository(
      client: MockClient(
        (_) async => http.Response(jsonEncode({'runtimeReady': true}), 200),
      ),
    );
    final vm = CopilotViewModel(repo);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: CopilotSheet(viewModel: vm, autoListen: false)),
      ),
    );
    await tester.pump();
    expect(vm.start, isNotNull);
    expect(vm.start!.isAfter(DateTime.now()), isTrue);
    expect(find.byIcon(Icons.close), findsOneWidget);
    expect(find.byIcon(Icons.clear), findsNothing);
    expect(find.text('Cambiar'), findsOneWidget);
    vm.dispose();
  });

  testWidgets('schedule picker returns the chosen duration', (tester) async {
    final start = DateTime.now().toUtc().add(const Duration(hours: 2));
    Object? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async => result = await Navigator.of(context).push(
                MaterialPageRoute<Object>(
                  builder: (_) => Scaffold(
                    body: CopilotSchedulePicker(
                      start: start,
                      end: start.add(const Duration(hours: 1)),
                    ),
                  ),
                ),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.byType(CalendarDatePicker), findsOneWidget);
    await tester.tap(find.text('3 h'));
    await tester.pump();
    await tester.ensureVisible(find.text('Usar este horario'));
    await tester.tap(find.text('Usar este horario'));
    await tester.pumpAndSettle();
    final (s, e) = result! as (DateTime, DateTime);
    expect(e.difference(s), const Duration(hours: 3));
  });

  test('replies are made speakable', () {
    expect(
      speakableReply(
        'Encontré [DEMO LA MOLINA] Av. Larco a S/ 8.50 por hora o S/ 4.00.',
      ),
      'Encontré Av. Larco a 8 soles con 50 por hora o 4 soles.',
    );
  });

  test('an empty nearby search is retried once with a wider radius', () async {
    final radii = <num>[];
    final repo = ParkingRepository(
      client: MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        radii.add(body['radius'] as num);
        final wide = body['radius'] == CopilotViewModel.widenedRadius;
        return http.Response(
          jsonEncode({
            'conversationId': 'c1',
            'action': 'search',
            'message': wide ? 'Encontré Garage.' : 'No encontré espacios.',
            'items': wide
                ? [
                    {'id': 's1'},
                  ]
                : [],
          }),
          200,
        );
      }),
    );
    final vm = CopilotViewModel(repo);
    await vm.send('Busca el más cercano');
    expect(radii, [5000, CopilotViewModel.widenedRadius]);
    expect(vm.entries.last.text, contains('amplié la búsqueda a 20 km'));
    expect(vm.entries.last.text, contains('Encontré Garage.'));
    vm.dispose();
  });

  testWidgets('new replies are read aloud with the confirmation phrase', (
    tester,
  ) async {
    final repo = ParkingRepository(
      client: MockClient(
        (_) async => http.Response(jsonEncode({'runtimeReady': true}), 200),
      ),
    );
    final vm = CopilotViewModel(repo);
    final speaker = FakeSpeaker();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CopilotSheet(
            viewModel: vm,
            speaker: speaker,
            autoListen: false,
          ),
        ),
      ),
    );
    vm.debugAddEntry(proposalEntry);
    await tester.pump();
    expect(speaker.spoken.single, contains('Preparé Garage.'));
    expect(speaker.spoken.single, contains('8 soles con 50'));
    expect(
      speaker.spoken.single,
      contains('¿Confirmo el pago? Responde sí o no.'),
    );
    expect(find.textContaining('Responde «sí» o «no»'), findsOneWidget);
    vm.dispose();
  });

  test('spoken answers are classified with many variants', () {
    for (final yes in [
      'Sí',
      'sí, dale',
      'Dale',
      'ok',
      'Confirmo pago',
      'págalo',
      'claro que sí',
      'perfecto, adelante',
      'de acuerdo',
      'sí por favor',
    ]) {
      expect(classifyVoiceReply(yes), VoiceReply.yes, reason: yes);
    }
    for (final no in [
      'No',
      'no, no pagues',
      'mejor no',
      'cancela',
      'espera',
      'todavía no',
      'sí... no, espera',
    ]) {
      expect(classifyVoiceReply(no), VoiceReply.no, reason: no);
    }
    for (final other in [
      'busca otro más barato',
      'sí pero en otro lugar',
      '¿Confirmo el pago?',
      'cuánto cuesta por dos horas en total con el estacionamiento de la esquina',
      '',
    ]) {
      expect(classifyVoiceReply(other), VoiceReply.other, reason: other);
    }
    expect(
      classifyVoiceReply('confirmo la cancelación', action: 'hold_and_pay'),
      VoiceReply.other,
    );
    expect(
      classifyVoiceReply('confirmo el pago', action: 'cancel'),
      VoiceReply.other,
    );
  });

  Future<(CopilotViewModel, FakeVoice, List<String>)> pendingSheet(
    WidgetTester tester,
  ) async {
    final paths = <String>[];
    final repo = ParkingRepository(
      client: MockClient((request) async {
        paths.add(request.url.path);
        if (request.url.path == '/copilot/commands/k1') {
          return http.Response(
            jsonEncode({
              'status': 'SUCCEEDED',
              'result': {'reservationId': 'r1'},
            }),
            200,
          );
        }
        if (request.url.path == '/copilot/chat') {
          return http.Response(
            jsonEncode({'conversationId': 'c', 'message': 'ok'}),
            200,
          );
        }
        if (request.url.path.startsWith('/reservations/')) {
          return http.Response(jsonEncode(reservation('CONFIRMED')), 200);
        }
        return http.Response('{}', 200);
      }),
    );
    final vm = CopilotViewModel(repo)..debugAddEntry(proposalEntry);
    final voice = FakeVoice();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CopilotSheet(
            viewModel: vm,
            voice: voice,
            speaker: FakeSpeaker(),
          ),
        ),
      ),
    );
    await tester.pump();
    return (vm, voice, paths);
  }

  testWidgets('a spoken "sí, dale" pays the pending proposal', (tester) async {
    final (vm, voice, paths) = await pendingSheet(tester);
    voice.onText!('Sí, dale', true);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
    expect(paths, contains('/copilot/confirm/k1'));
    expect(vm.completedConfirmations, contains('k1'));
    vm.dispose();
  });

  testWidgets('typed confirmation pays instead of starting another chat turn', (
    tester,
  ) async {
    final (vm, _, paths) = await pendingSheet(tester);
    await tester.enterText(find.byType(TextField), 'Sí, confirmo');
    await tester.tap(find.byTooltip('Enviar mensaje'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 600));
    expect(paths.where((path) => path == '/copilot/confirm/k1'), hasLength(1));
    expect(paths, isNot(contains('/copilot/chat')));
    expect(vm.completedConfirmations, contains('k1'));
    vm.dispose();
  });

  testWidgets(
    'accepting a search result prepares one offer then confirms it once',
    (tester) async {
      final calls = <String>[];
      Map<String, dynamic>? chatRequest;
      final repo = ParkingRepository(
        client: MockClient((request) async {
          final path = request.url.path;
          calls.add(path);
          final response = switch (path) {
            '/copilot/chat' => {
              'conversationId': 'c1',
              'message': 'Preparé Garage.',
              'selected': garage,
              'items': [garage],
              ...proposalEntry.data!,
            },
            '/copilot/commands/k1' => {
              'status': 'SUCCEEDED',
              'result': {'reservationId': 'r1'},
            },
            '/reservations/r1' => reservation('CONFIRMED'),
            _ => <String, dynamic>{},
          };
          if (path == '/copilot/chat') {
            chatRequest = jsonDecode(request.body) as Map<String, dynamic>;
          }
          return http.Response(jsonEncode(response), 200);
        }),
      );
      final vm = CopilotViewModel(repo)
        ..debugAddEntry(
          const CopilotEntry(
            user: false,
            text: 'Encontré Garage. ¿Deseas reservar este lugar?',
            data: {
              'action': 'search',
              'selected': garage,
              'items': [garage],
            },
          ),
        );
      final voice = FakeVoice();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CopilotSheet(
              viewModel: vm,
              voice: voice,
              speaker: FakeSpeaker(),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(CopilotAvatar), findsOneWidget);
      expect(find.text('Garage'), findsOneWidget);
      voice.onText!('Sí', true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(calls, ['/copilot/status', '/copilot/chat']);
      expect(vm.error, isNull);
      expect(chatRequest, containsPair('selectedSpaceId', 's1'));
      expect(
        chatRequest,
        containsPair('message', 'Reserva este estacionamiento'),
      );
      expect(vm.pendingProposal?.id, 'k1');
      await tester.scrollUntilVisible(
        find.text('Pagar y reservar'),
        150,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Pagar y reservar'), findsOneWidget);
      expect(find.text('Revisar reserva'), findsNothing);
      expect(voice.starts, 2);
      voice.onText!('Confirmo el pago', true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      expect(
        calls.where((path) => path == '/copilot/confirm/k1'),
        hasLength(1),
      );
      expect(calls.where((path) => path == '/copilot/chat'), hasLength(1));
      expect(vm.completedConfirmations, contains('k1'));
      vm.dispose();
    },
  );

  test(
    'confirmation recovery checks the operation instead of replaying chat',
    () async {
      final paths = <String>[];
      var checks = 0;
      final repo = ParkingRepository(
        client: MockClient((request) async {
          paths.add('${request.method} ${request.url.path}');
          return switch (request.url.path) {
            '/copilot/chat' => http.Response(
              jsonEncode({
                'conversationId': 'c',
                'message': 'Revisa el importe.',
              }),
              200,
            ),
            '/copilot/confirm/k1' => http.Response('{}', 202),
            '/copilot/commands/k1' =>
              ++checks == 1
                  ? http.Response('{"message":"Sin conexión"}', 503)
                  : http.Response(
                      '{"status":"SUCCEEDED","result":{"id":"r1"}}',
                      200,
                    ),
            _ => http.Response(jsonEncode(reservation('CONFIRMED')), 200),
          };
        }),
      );
      final vm = CopilotViewModel(repo);
      await vm.send('Reserva el más cercano');
      expect(await vm.confirm('k1'), isNull);
      await vm.retry();
      expect(paths, [
        'POST /copilot/chat',
        'POST /copilot/confirm/k1',
        'GET /copilot/commands/k1',
        'GET /copilot/commands/k1',
        'GET /reservations/r1',
      ]);
      expect(vm.completedConfirmations, contains('k1'));
      vm.dispose();
    },
  );

  testWidgets('a spoken "no" charges nothing, asks what to do and listens', (
    tester,
  ) async {
    final (vm, voice, paths) = await pendingSheet(tester);
    voice.onText!('No, mejor no', true);
    await tester.pump(const Duration(milliseconds: 300));
    expect(paths, isNot(contains('/copilot/confirm/k1')));
    expect(paths, isNot(contains('/copilot/chat')));
    expect(vm.pendingProposal, isNull);
    expect(vm.entries.last.text, contains('no hice ningún cobro'));
    expect(voice.starts, 2, reason: 'waits for the next answer');
    // A later "sí" no longer targets the declined payment.
    voice.onText!('sí', true);
    await tester.pump(const Duration(milliseconds: 300));
    expect(paths, isNot(contains('/copilot/confirm/k1')));
    vm.dispose();
  });

  testWidgets('a different request is sent to the agent instead of paying', (
    tester,
  ) async {
    final (vm, voice, paths) = await pendingSheet(tester);
    voice.onText!('busca otro más barato', true);
    await tester.pump(const Duration(milliseconds: 300));
    expect(paths, contains('/copilot/chat'));
    expect(paths, isNot(contains('/copilot/confirm/k1')));
    vm.dispose();
  });
}
