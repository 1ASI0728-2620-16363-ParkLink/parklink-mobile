import 'dart:async';

import 'package:flutter/material.dart';
import '../../../../data/services/voice_input_service.dart';
import '../../../../domain/models/parking_space.dart';
import '../../../core/app_bottom_sheet.dart';
import '../../../core/app_theme.dart';
import '../view_models/copilot_view_model.dart';
import '../view_models/voice_reply.dart';
import 'copilot_avatar.dart';

String _money(Object? cents) =>
    'S/ ${(num.parse('$cents') / 100).toStringAsFixed(2)}';
String _time(Object? value) {
  final d = DateTime.parse('$value').toUtc().subtract(const Duration(hours: 5));
  String two(int n) => '$n'.padLeft(2, '0');
  return '${two(d.day)}/${two(d.month)} ${two(d.hour)}:${two(d.minute)} · Lima';
}

/// Lima wall-clock (UTC-5, no DST) <-> UTC, matching the rest of the app.
DateTime _toLima(DateTime utc) =>
    utc.toUtc().subtract(const Duration(hours: 5));
DateTime _fromLima(DateTime day, int hour, int minute) => DateTime.utc(
  day.year,
  day.month,
  day.day,
  hour,
  minute,
).add(const Duration(hours: 5));

/// Default booking window: today, starting one hour from now (rounded up to
/// the next 5 minutes), lasting one hour.
(DateTime, DateTime) defaultCopilotInterval([DateTime? now]) {
  final base = (now ?? DateTime.now()).toUtc().add(const Duration(hours: 1));
  final extra = (5 - base.minute % 5) % 5;
  final start = DateTime.utc(
    base.year,
    base.month,
    base.day,
    base.hour,
    base.minute,
  ).add(Duration(minutes: extra));
  return (start, start.add(const Duration(hours: 1)));
}

String _hhmm(DateTime lima) =>
    '${lima.hour.toString().padLeft(2, '0')}:${lima.minute.toString().padLeft(2, '0')}';

String _dayLabel(DateTime lima, DateTime today) {
  final day = DateTime(lima.year, lima.month, lima.day);
  final diff = day.difference(DateTime(today.year, today.month, today.day));
  if (diff.inDays == 0) return 'Hoy';
  if (diff.inDays == 1) return 'Mañana';
  return '${lima.day.toString().padLeft(2, '0')}/${lima.month.toString().padLeft(2, '0')}';
}

/// "Hoy · 15:30 – 16:30" (adds the end day when it differs).
String copilotIntervalLabel(DateTime start, DateTime end, [DateTime? now]) {
  final today = _toLima(now ?? DateTime.now());
  final s = _toLima(start), e = _toLima(end);
  final sameDay = s.year == e.year && s.month == e.month && s.day == e.day;
  return '${_dayLabel(s, today)} · ${_hhmm(s)} – '
      '${sameDay ? '' : '${_dayLabel(e, today)} '}${_hhmm(e)}';
}

/// Returned by [CopilotSheet] when Copilot created or paid a reservation, so
/// the caller can show the same payment/confirmation screen as manual booking.
class CopilotReservation {
  const CopilotReservation(this.reservation, {this.space});
  final Map<String, dynamic> reservation;
  final ParkingSpace? space;
}

class CopilotSheet extends StatefulWidget {
  const CopilotSheet({
    required this.viewModel,
    this.voice,
    this.speaker,
    this.autoListen = true,
    super.key,
  });
  final CopilotViewModel viewModel;

  /// Reads replies aloud; defaults to the device text-to-speech engine.
  final VoiceOutput? speaker;

  /// Dictation engine; defaults to the device speech recognizer.
  final VoiceInput? voice;

  /// Starts dictation as soon as the sheet opens.
  final bool autoListen;
  @override
  State<CopilotSheet> createState() => _CopilotSheetState();
}

class _CopilotSheetState extends State<CopilotSheet> {
  final input = TextEditingController(), scroll = ScrollController();
  final composerFocus = FocusNode();
  late final VoiceInput voice = widget.voice ?? SpeechVoiceInput.shared;
  late final VoiceOutput speaker = widget.speaker ?? TtsVoiceOutput.shared;
  late int spokenEntries = widget.viewModel.entries.length;
  bool listening = false, voiceUnavailable = false, muted = false;
  bool speaking = false, confirming = false;
  int voiceTurn = 0, playbackTurn = 0;
  double level = 0;

  @override
  void initState() {
    super.initState();
    widget.viewModel.loadStatus();
    widget.viewModel.addListener(speakNewReplies);
    ensureInterval();
    if (widget.autoListen) {
      WidgetsBinding.instance.addPostFrameCallback((_) => startVoice());
    }
  }

  @override
  void dispose() {
    widget.viewModel.removeListener(speakNewReplies);
    if (speaking) unawaited(speaker.stop());
    if (listening) unawaited(voice.cancel());
    composerFocus.dispose();
    input.dispose();
    scroll.dispose();
    super.dispose();
  }

  Future<void> speakNewReplies() async {
    if (!mounted || confirming) return;
    final entries = widget.viewModel.entries;
    if (entries.length <= spokenEntries) return;
    final fresh = entries.sublist(spokenEntries).where((entry) => !entry.user);
    spokenEntries = entries.length;
    if (fresh.isEmpty) return;
    scrollToLatest();
    await stopVoice();
    if (!mounted) return;
    final turn = ++playbackTurn;
    final text = spokenReply(fresh.last);
    if (!muted && text.isNotEmpty) {
      if (speaking) await speaker.stop();
      if (!mounted || turn != playbackTurn) return;
      setState(() => speaking = true);
      await speaker.speak(text);
      if (!mounted || turn != playbackTurn) return;
      setState(() => speaking = false);
    }
    await resumeVoice();
  }

  Future<void> resumeVoice() async {
    if (mounted &&
        widget.autoListen &&
        !composerFocus.hasFocus &&
        input.text.isEmpty &&
        ModalRoute.of(context)?.isCurrent != false) {
      await startVoice();
    }
  }

  /// What Copilot says aloud for a reply: the message plus, when it needs a
  /// decision, the amount and an explicit question.
  String spokenReply(CopilotEntry entry) {
    final proposal = entry.data?['proposal'] as Map?;
    final summary = proposal?['summary'] as Map?;
    if (summary != null) {
      final title = speakableReply('${summary['title']}');
      final schedule = summary['start'] != null && summary['end'] != null
          ? ' para ${copilotIntervalLabel(DateTime.parse('${summary['start']}'), DateTime.parse('${summary['end']}')).replaceAll(' – ', ' a ').replaceAll(' · ', ' de ')}'
          : '';
      return 'Preparé $title. ${speakableReply('El total es ${_money(summary['amount'])}$schedule.')} '
          '${confirmQuestion(summary)}';
    }
    final text = speakableReply(entry.text);
    if (text.contains('?')) return text;
    final reservations = entry.data?['reservations'] as List?;
    final followUp = reservations != null && reservations.isNotEmpty
        ? '¿Quieres hacer algo más con tu reserva?'
        : '¿En qué más te ayudo?';
    return '$text $followUp'.trim();
  }

  static String confirmQuestion(Map summary) => switch (summary['action']) {
    'cancel' => '¿Confirmo la cancelación? Responde sí o no.',
    'pay' || 'hold_and_pay' => '¿Confirmo el pago? Responde sí o no.',
    _ => '¿Confirmo la reserva? Responde sí o no.',
  };

  /// Both typed and dictated answers follow the same consent flow.
  Future<bool> handleReply(String text) async {
    final vm = widget.viewModel;
    final pending = vm.pendingProposal;
    final suggested = vm.suggestedSpaceId;
    if (pending == null && suggested == null) return false;
    final action = pending?.summary['action'] as String?;
    switch (classifyVoiceReply(text, action: action ?? 'offer')) {
      case VoiceReply.yes:
        if (pending != null) {
          vm.addUserNote(text);
          await confirmProposal(pending.id, pending.summary);
        } else {
          await vm.send(text, selectedSpaceId: suggested);
        }
        return true;
      case VoiceReply.no:
        vm.addUserNote(text);
        if (pending != null) vm.decline(pending.id);
        vm.addNote(
          pending?.summary['action'] == 'cancel'
              ? 'De acuerdo, mantengo tu reserva. ¿Necesitas algo más?'
              : 'Entendido, no hice ningún cobro. ¿Quieres que busque otra opción o cambio el horario?',
          user: false,
        );
        return true;
      case VoiceReply.other:
        return false;
    }
  }

  Future<void> toggleMute() async {
    setState(() => muted = !muted);
    if (muted && speaking) {
      await stopSpeaking();
      await resumeVoice();
    }
  }

  Future<void> stopSpeaking() async {
    final turn = ++playbackTurn;
    if (!speaking) return;
    await speaker.stop();
    if (mounted && turn == playbackTurn) setState(() => speaking = false);
  }

  Future<void> startVoice() async {
    if (!mounted ||
        listening ||
        widget.viewModel.busy ||
        widget.viewModel.hasPendingOperation ||
        confirming) {
      return;
    }
    if (speaking) {
      await stopSpeaking();
      if (!mounted || listening || widget.viewModel.busy) return;
    }
    final turn = ++voiceTurn;
    setState(() {
      listening = true;
      voiceUnavailable = false;
    });
    final ok = await voice.start(
      onText: (text, isFinal) {
        if (!mounted || !listening || turn != voiceTurn) return;
        input.value = TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        );
        if (isFinal) {
          setState(() {
            listening = false;
            level = 0;
          });
          if (text.trim().isNotEmpty) unawaited(send(text));
        }
      },
      onLevel: (value) {
        if (mounted && listening && turn == voiceTurn) {
          setState(() => level = value);
        }
      },
      onStopped: () {
        if (mounted && listening && turn == voiceTurn) {
          setState(() {
            listening = false;
            level = 0;
          });
        }
      },
    );
    if (!ok && mounted && listening && turn == voiceTurn) {
      setState(() {
        listening = false;
        voiceUnavailable = true;
      });
    }
  }

  Future<void> stopVoice() async {
    if (!listening) return;
    voiceTurn++;
    setState(() {
      listening = false;
      level = 0;
    });
    await voice.cancel();
  }

  CopilotMood get mood => listening
      ? CopilotMood.listening
      : widget.viewModel.busy
      ? CopilotMood.thinking
      : CopilotMood.idle;

  ParkingSpace? spaceFor(Map<String, dynamic> reservation) {
    final id = reservation['space_id'] ?? reservation['spaceId'];
    if (id == null) return null;
    for (final entry in widget.viewModel.entries.reversed) {
      for (final item in entry.data?['items'] as List? ?? const []) {
        if (item is Map<String, dynamic> && item['id'] == id) {
          try {
            return ParkingSpace.fromJson(item);
          } on Object {
            return null;
          }
        }
      }
    }
    return null;
  }

  Future<void> confirmProposal(String id, Map<String, dynamic> summary) {
    final action = summary['action'];
    return finishConfirmation(
      () => widget.viewModel.confirm(
        id,
        waitForPayment: action == 'hold_and_pay' || action == 'pay',
      ),
    );
  }

  Future<void> finishConfirmation(
    Future<Map<String, dynamic>?> Function() check,
  ) async {
    if (confirming || widget.viewModel.busy) return;
    setState(() => confirming = true);
    await stopVoice();
    await stopSpeaking();
    if (!mounted) return;
    final reservation = await check();
    if (!mounted) return;
    setState(() => confirming = false);
    if (reservation == null) {
      scrollToLatest();
      return;
    }
    if (const [
      'CONFIRMED',
      'PENDING_PAYMENT',
    ].contains(reservation['status'])) {
      spokenEntries = widget.viewModel.entries.length;
      if (ModalRoute.of(context)?.isCurrent == false) return;
      Navigator.pop(
        context,
        CopilotReservation(reservation, space: spaceFor(reservation)),
      );
    } else {
      await speakNewReplies();
    }
  }

  Future<void> send([String? text]) async {
    final message = (text ?? input.text).trim();
    final vm = widget.viewModel;
    if (message.isEmpty || vm.busy || vm.hasPendingOperation || confirming) {
      return;
    }
    ensureInterval();
    input.clear();
    composerFocus.unfocus();
    await stopVoice();
    if (!mounted || vm.busy) return;
    if (!await handleReply(message) && mounted) {
      await stopSpeaking();
      if (mounted) await vm.send(message);
    }
    scrollToLatest();
  }

  void scrollToLatest() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !scroll.hasClients) return;
      unawaited(
        scroll.animateTo(
          scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        ),
      );
    });
  }

  Future<void> selectSpace(Map<String, dynamic> item) async {
    final vm = widget.viewModel;
    if (vm.busy || vm.hasPendingOperation || confirming) return;
    ensureInterval();
    input.clear();
    composerFocus.unfocus();
    await stopVoice();
    await stopSpeaking();
    if (!mounted || vm.busy) return;
    await vm.send(
      'Reserva este estacionamiento',
      selectedSpaceId: item['id'] as String,
    );
    scrollToLatest();
  }

  String replyText(CopilotEntry entry) {
    if (entry.data?['proposal'] != null) {
      return 'Revisa los datos antes de confirmar.';
    }
    if (entry.data?['action'] == 'search' && entry.data?['selected'] != null) {
      return 'Te recomiendo la primera opción. ¿Quieres que prepare la reserva?';
    }
    return entry.text;
  }

  Iterable<Map<String, dynamic>> optionsFor(CopilotEntry entry) sync* {
    if (entry.data?['proposal'] != null) return;
    final selected = entry.data?['selected'];
    if (selected is Map<String, dynamic>) yield selected;
    for (final item in entry.data?['items'] as List? ?? const []) {
      if (item is Map<String, dynamic> &&
          (selected is! Map || item['id'] != selected['id'])) {
        yield item;
      }
    }
  }

  /// Every request carries a schedule: keep the default (today, in one hour)
  /// unless the user picked one that is still in the future.
  void ensureInterval() {
    final vm = widget.viewModel;
    if (vm.start == null || !vm.start!.isAfter(DateTime.now())) {
      final (start, end) = defaultCopilotInterval();
      vm.interval(start, end);
    }
  }

  Future<void> chooseInterval() async {
    ensureInterval();
    final vm = widget.viewModel;
    final picked = await showAppBottomSheet<(DateTime, DateTime)>(
      context: context,
      builder: (_) => CopilotSchedulePicker(start: vm.start!, end: vm.end!),
    );
    if (picked != null && mounted) vm.interval(picked.$1, picked.$2);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.viewModel,
    builder: (context, _) {
      final vm = widget.viewModel;
      final entries = vm.entries;
      final locked = vm.busy || vm.hasPendingOperation || confirming;
      final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;
      return SizedBox(
        height:
            (MediaQuery.sizeOf(context).height * .88 -
                    MediaQuery.viewInsetsOf(context).bottom)
                .clamp(180.0, MediaQuery.sizeOf(context).height),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Column(
            children: [
              Row(
                children: [
                  CopilotAvatar(size: 44, mood: mood, level: level),
                  const SizedBox(width: 12),
                  const Expanded(
                    child: Text(
                      'Copilot',
                      style: TextStyle(
                        fontSize: 22,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: toggleMute,
                    tooltip: muted
                        ? 'Activar respuestas en voz alta'
                        : 'Silenciar respuestas en voz alta',
                    icon: Icon(
                      muted
                          ? Icons.volume_off_rounded
                          : Icons.volume_up_rounded,
                      color: appBlack,
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    tooltip: 'Cerrar asistente',
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              if (!keyboardOpen)
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    listening
                        ? 'Te escucho… dime qué estacionamiento necesitas'
                        : voiceUnavailable
                        ? 'Dictado no disponible. Puedes escribir tu mensaje.'
                        : vm.status == null
                        ? 'Verificando conexión…'
                        : vm.status!['runtimeReady'] == true &&
                              vm.status!['inferenceEnabled'] == true
                        ? 'LINK disponible'
                        : 'LINK no disponible en este momento',
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              if (!keyboardOpen)
                Container(
                  margin: const EdgeInsets.only(top: 12, bottom: 4),
                  padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF3F3F3),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Row(
                    children: [
                      const Icon(Icons.schedule, size: 22, color: appBlack),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Text(
                              'Horario de la reserva',
                              style: TextStyle(
                                fontSize: 12,
                                color: Color(0xFF5C5C5C),
                              ),
                            ),
                            Text(
                              vm.start == null
                                  ? '—'
                                  : copilotIntervalLabel(vm.start!, vm.end!),
                              style: const TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      ),
                      chatAction(
                        'Cambiar',
                        Icons.edit_calendar_outlined,
                        chooseInterval,
                      ),
                    ],
                  ),
                ),
              Expanded(
                child: ListView(
                  controller: scroll,
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  children: [
                    if (entries.isEmpty) ...[
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 16),
                        child: Text(
                          'Hola. Te ayudo a comparar espacios y preparar tu reserva. Antes de cualquier cambio, tú confirmas el importe y las condiciones.',
                        ),
                      ),
                      for (final text in [
                        'Busca el estacionamiento más cercano',
                        'Busca el estacionamiento más barato',
                        'Reserva el lugar más barato',
                        'Muéstrame mis reservas',
                      ])
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: OutlinedButton(
                            onPressed: vm.busy ? null : () => send(text),
                            child: Text(text),
                          ),
                        ),
                      const Text(
                        'Se utiliza el centro de tu mapa como referencia. Los pagos locales son sandbox y no mueven dinero real.',
                        style: TextStyle(fontSize: 12),
                      ),
                    ],
                    for (final entry in entries)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 8),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: entry.user
                              ? MainAxisAlignment.end
                              : MainAxisAlignment.start,
                          children: [
                            Flexible(
                              child: Container(
                                width: entry.user ? null : double.infinity,
                                padding: const EdgeInsets.all(16),
                                decoration: BoxDecoration(
                                  color: entry.user
                                      ? const Color(0xFFD7FCF7)
                                      : const Color(0xFFF0F0F0),
                                  borderRadius: BorderRadius.circular(20),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      replyText(entry),
                                      style: const TextStyle(color: appBlack),
                                    ),
                                    if (entry.data?['warning'] != null)
                                      Padding(
                                        padding: const EdgeInsets.only(top: 8),
                                        child: Text(
                                          '${entry.data!['warning']}',
                                          style: const TextStyle(
                                            fontSize: 12,
                                            color: Color(0xFF555555),
                                          ),
                                        ),
                                      ),
                                    for (final item in optionsFor(entry))
                                      space(
                                        item,
                                        actionable: entry == entries.last,
                                      ),
                                    for (final item
                                        in entry.data?['reservations']
                                                as List? ??
                                            [])
                                      reservation(
                                        item as Map<String, dynamic>,
                                        actionable: entry == entries.last,
                                      ),
                                    if (entry.data?['proposal'] != null)
                                      proposal(
                                        entry.data!['proposal']
                                            as Map<String, dynamic>,
                                      ),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    if (vm.busy)
                      const Padding(
                        padding: EdgeInsets.all(16),
                        child: Text('Consultando el estado…'),
                      ),
                    if (vm.error != null)
                      Semantics(
                        liveRegion: true,
                        child: Padding(
                          padding: const EdgeInsets.all(12),
                          child: Column(
                            children: [
                              Text(vm.error!),
                              if (vm.hasPendingOperation)
                                TextButton(
                                  onPressed: vm.busy
                                      ? null
                                      : () => finishConfirmation(vm.retry),
                                  child: const Text(
                                    'Consultar estado de la reserva',
                                  ),
                                )
                              else if (vm.canRetryChat)
                                TextButton(
                                  onPressed: vm.busy ? null : vm.retry,
                                  child: const Text('Reintentar el mensaje'),
                                ),
                            ],
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.only(top: 8, bottom: 8),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      Expanded(
                        child: TextField(
                          controller: input,
                          focusNode: composerFocus,
                          enabled: !locked,
                          minLines: 1,
                          maxLines: keyboardOpen ? 1 : 4,
                          maxLength: 1500,
                          decoration: InputDecoration(
                            labelText: listening
                                ? 'Escuchando…'
                                : 'Pide ayuda para estacionar',
                            counterText: '',
                          ),
                          onTap: stopVoice,
                          onSubmitted: (_) => send(),
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton.filled(
                        onPressed: locked
                            ? null
                            : listening
                            ? stopVoice
                            : startVoice,
                        tooltip: listening
                            ? 'Detener dictado'
                            : 'Dictar mensaje por voz',
                        style: IconButton.styleFrom(
                          backgroundColor: listening
                              ? appBlack
                              : const Color(0xFFEDEDED),
                          foregroundColor: listening ? appLime : appBlack,
                          minimumSize: const Size(52, 52),
                        ),
                        icon: Icon(
                          listening ? Icons.stop : Icons.mic_rounded,
                          color: locked
                              ? const Color(0xFF9A9A9A)
                              : listening
                              ? appLime
                              : appBlack,
                        ),
                      ),
                      const SizedBox(width: 8),
                      IconButton.filled(
                        onPressed: locked ? null : send,
                        tooltip: 'Enviar mensaje',
                        style: IconButton.styleFrom(
                          backgroundColor: appLime,
                          foregroundColor: appBlack,
                          minimumSize: const Size(52, 52),
                        ),
                        icon: const Icon(Icons.arrow_upward),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    },
  );
  Widget space(Map<String, dynamic> item, {required bool actionable}) {
    final body = item['body'] as Map<String, dynamic>;
    final photo = Uri.tryParse('${body['photoUrl'] ?? ''}');
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (photo != null && photo.scheme == 'https' && photo.host.isNotEmpty)
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: Image.network(
                photo.toString(),
                width: double.infinity,
                height: 140,
                fit: BoxFit.cover,
                errorBuilder: (_, _, _) => const SizedBox.shrink(),
              ),
            ),
          Text(
            '${body['title']}',
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
          Text('${body['address']}'),
          if (body['description'] is String &&
              (body['description'] as String).isNotEmpty)
            Text(body['description'] as String),
          Text(
            '${_money(body['hourlyRate'])} / hora · ${(item['distance_m'] as num).round()} m',
          ),
          if (actionable)
            Padding(
              padding: const EdgeInsets.only(top: 10),
              child: chatAction(
                'Revisar reserva',
                Icons.local_parking_rounded,
                () => selectSpace(item),
                primary: true,
              ),
            ),
        ],
      ),
    );
  }

  /// Compact chat button: cyan for the main action, outlined otherwise.
  /// Overrides the sheet's full-width minimum size so it fits in a Wrap.
  Widget chatAction(
    String label,
    IconData icon,
    VoidCallback onPressed, {
    bool primary = false,
  }) {
    final enabled =
        !widget.viewModel.busy &&
        !widget.viewModel.hasPendingOperation &&
        !confirming;
    final style = ButtonStyle(
      minimumSize: const WidgetStatePropertyAll(Size(0, 44)),
      padding: const WidgetStatePropertyAll(
        EdgeInsets.symmetric(horizontal: 14),
      ),
      shape: WidgetStatePropertyAll(
        RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      textStyle: const WidgetStatePropertyAll(
        TextStyle(
          fontFamily: 'Inter',
          fontSize: 14,
          fontWeight: FontWeight.w700,
        ),
      ),
      backgroundColor: WidgetStatePropertyAll(primary ? appLime : appWhite),
      foregroundColor: const WidgetStatePropertyAll(appBlack),
      side: WidgetStatePropertyAll(
        BorderSide(color: primary ? appLime : const Color(0xFFBDBDBD)),
      ),
    );
    return Opacity(
      opacity: enabled ? 1 : .45,
      child: OutlinedButton.icon(
        onPressed: enabled ? onPressed : null,
        style: style,
        icon: Icon(icon, size: 18, color: appBlack),
        label: Text(label),
      ),
    );
  }

  Widget reservation(Map<String, dynamic> item, {required bool actionable}) =>
      Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Reserva ${item['code']}',
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
            Text('${item['status']} · ${_money(item['amount'])}'),
            Text('${_time(item['start_time'])}\n${_time(item['end_time'])}'),
            if (actionable) ...[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  if (item['status'] == 'PENDING_PAYMENT')
                    chatAction(
                      'Revisar pago',
                      Icons.payments_outlined,
                      () => widget.viewModel.propose('pay', '${item['id']}'),
                      primary: true,
                    ),
                  chatAction(
                    'Actualizar estado',
                    Icons.refresh_rounded,
                    () => widget.viewModel.refreshReservation('${item['id']}'),
                  ),
                  if ([
                    'PENDING_PAYMENT',
                    'CONFIRMED',
                    'ACTIVE',
                  ].contains(item['status']))
                    chatAction(
                      'Revisar cancelación',
                      Icons.event_busy_outlined,
                      () => widget.viewModel.propose('cancel', '${item['id']}'),
                    ),
                ],
              ),
            ],
          ],
        ),
      );
  Widget proposal(Map<String, dynamic> item) {
    final summary = item['summary'] as Map<String, dynamic>,
        id = '${item['confirmationId']}';
    final done = widget.viewModel.completedConfirmations.contains(id);
    final active = widget.viewModel.pendingProposal?.id == id;
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Divider(),
          Text(
            '${summary['title']}',
            style: const TextStyle(fontWeight: FontWeight.bold),
          ),
          if (summary['address'] != null) Text('${summary['address']}'),
          if (summary['start'] != null)
            Text('${_time(summary['start'])}\n${_time(summary['end'])}'),
          Text(
            'Importe: ${_money(summary['amount'])} · PEN',
            style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
          ),
          Text('${summary['policy']}'),
          if (done) const Text('Operación procesada'),
          if (active) ...[
            const SizedBox(height: 12),
            FilledButton(
              onPressed: widget.viewModel.busy || confirming
                  ? null
                  : () => confirmProposal(id, summary),
              child: Text(switch (summary['action']) {
                'pay' => 'Confirmar e iniciar pago',
                'hold_and_pay' => 'Pagar y reservar',
                'cancel' => 'Confirmar cancelación',
                _ => 'Confirmar retención (sin cobro)',
              }),
            ),
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const Icon(Icons.mic_rounded, size: 16, color: appBlack),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      'Responde «sí» o «no», o toca el botón. La autorización vence en 5 minutos.',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// One modal to pick the day (calendar), the arrival time and the duration.
class CopilotSchedulePicker extends StatefulWidget {
  const CopilotSchedulePicker({
    required this.start,
    required this.end,
    super.key,
  });
  final DateTime start, end;
  @override
  State<CopilotSchedulePicker> createState() => _CopilotSchedulePickerState();
}

class _CopilotSchedulePickerState extends State<CopilotSchedulePicker> {
  static const durations = [1, 2, 3, 4, 6, 8];
  late DateTime day;
  late TimeOfDay time;
  late int hours;
  String? error;

  @override
  void initState() {
    super.initState();
    final lima = _toLima(widget.start);
    day = DateTime(lima.year, lima.month, lima.day);
    time = TimeOfDay(hour: lima.hour, minute: lima.minute);
    final span = widget.end.difference(widget.start).inMinutes / 60;
    hours = durations.contains(span.round()) ? span.round() : 1;
  }

  DateTime get today {
    final lima = _toLima(DateTime.now());
    return DateTime(lima.year, lima.month, lima.day);
  }

  Future<void> pickTime() async {
    final picked = await showTimePicker(context: context, initialTime: time);
    if (picked != null && mounted) {
      setState(() {
        time = picked;
        error = null;
      });
    }
  }

  void confirm() {
    final start = _fromLima(day, time.hour, time.minute);
    if (!start.isAfter(DateTime.now())) {
      setState(() => error = 'Elige una hora de ingreso futura.');
      return;
    }
    Navigator.pop(context, (start, start.add(Duration(hours: hours))));
  }

  @override
  Widget build(BuildContext context) {
    final first = today;
    final initial = day.isBefore(first) ? first : day;
    final start = _fromLima(day, time.hour, time.minute);
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            '¿Cuándo lo necesitas?',
            style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
          ),
          CalendarDatePicker(
            initialDate: initial,
            firstDate: first,
            lastDate: first.add(const Duration(days: 365)),
            onDateChanged: (value) => setState(() {
              day = value;
              error = null;
            }),
          ),
          const Text(
            'Hora de ingreso',
            style: TextStyle(fontSize: 13, color: Color(0xFF5C5C5C)),
          ),
          const SizedBox(height: 6),
          OutlinedButton.icon(
            onPressed: pickTime,
            icon: const Icon(Icons.access_time, color: appBlack),
            label: Text(
              _hhmm(DateTime(0, 1, 1, time.hour, time.minute)),
              style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
            ),
          ),
          const SizedBox(height: 16),
          const Text(
            'Duración',
            style: TextStyle(fontSize: 13, color: Color(0xFF5C5C5C)),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final h in durations)
                ChoiceChip(
                  label: Text('$h h'),
                  selected: hours == h,
                  onSelected: (_) => setState(() => hours = h),
                ),
            ],
          ),
          const SizedBox(height: 16),
          Text(
            copilotIntervalLabel(start, start.add(Duration(hours: hours))),
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
          ),
          if (error != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                error!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: Color(0xFFB3261E)),
              ),
            ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: confirm,
            child: const Text('Usar este horario'),
          ),
        ],
      ),
    );
  }
}
