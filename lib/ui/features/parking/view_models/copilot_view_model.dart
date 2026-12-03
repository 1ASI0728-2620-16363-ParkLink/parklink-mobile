import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import '../../../../data/repositories/parking_repository.dart';

class CopilotEntry {
  const CopilotEntry({required this.user, required this.text, this.data});
  final bool user;
  final String text;
  final Map<String, dynamic>? data;
}

class CopilotViewModel extends ChangeNotifier {
  CopilotViewModel(this.repository);
  final ParkingRepository repository;
  final _entries = <CopilotEntry>[];
  final completedConfirmations = <String>{};
  List<CopilotEntry> get entries => List.unmodifiable(_entries);
  Map<String, dynamic>? status;
  Map<String, dynamic>? _lastRequest;
  String? conversationId, error;
  DateTime? start, end;
  double latitude = -12.0464, longitude = -77.0428;
  bool busy = false, disposed = false;
  ({String id, bool waitForPayment, bool accepted})? _operation;
  bool get hasPendingOperation => _operation != null;
  bool get canRetryChat => _lastRequest != null;

  Future<void> loadStatus() async {
    try {
      status =
          await repository.request('GET', '/copilot/status')
              as Map<String, dynamic>;
    } on Object catch (e) {
      error = e.toString();
    }
    _notify();
  }

  static const widenedRadius = 20000;

  Future<Map<String, dynamic>> _chat(Map<String, dynamic> body) async =>
      await repository.request(
            'POST',
            '/copilot/chat',
            body: body,
            timeout: const Duration(seconds: 55),
          )
          as Map<String, dynamic>;

  static bool _isEmptySearch(Map<String, dynamic> r) =>
      const ['search', 'reserve'].contains(r['action']) &&
      ((r['items'] as List?)?.isEmpty ?? true) &&
      r['proposal'] == null;

  /// Only the latest turn can ask for consent. A new request supersedes it.
  ({String id, Map<String, dynamic> summary})? get pendingProposal {
    if (hasPendingOperation || _entries.isEmpty) return null;
    final proposal = _entries.last.data?['proposal'];
    if (proposal is! Map ||
        proposal['confirmationId'] is! String ||
        proposal['summary'] is! Map<String, dynamic>) {
      return null;
    }
    final id = proposal['confirmationId'] as String;
    if (completedConfirmations.contains(id) ||
        declinedConfirmations.contains(id)) {
      return null;
    }
    return (id: id, summary: proposal['summary'] as Map<String, dynamic>);
  }

  String? get suggestedSpaceId {
    if (hasPendingOperation || _entries.isEmpty) return null;
    final reply = _entries.last.data;
    final selected = reply?['selected'];
    return reply?['action'] == 'search' && selected is Map
        ? selected['id'] as String?
        : null;
  }

  void interval(DateTime? beginning, DateTime? ending) {
    start = beginning;
    end = ending;
    _notify();
  }

  Future<void> send(String message, {String? selectedSpaceId}) async {
    if (disposed || busy || hasPendingOperation || message.trim().isEmpty) {
      return;
    }
    _entries.add(CopilotEntry(user: true, text: message.trim()));
    _lastRequest = {
      'requestId': const Uuid().v4(),
      if (conversationId != null) 'conversationId': conversationId,
      'message': selectedSpaceId == null
          ? message.trim()
          : 'Reserva este estacionamiento',
      'selectedSpaceId': ?selectedSpaceId,
      'latitude': latitude,
      'longitude': longitude,
      'radius': 5000,
      if (start != null && end != null)
        'start': start!.toUtc().toIso8601String(),
      if (start != null && end != null) 'end': end!.toUtc().toIso8601String(),
    };
    await retry();
  }

  Future<Map<String, dynamic>?> retry() async {
    if (disposed || busy) return null;
    final operation = _operation;
    if (operation != null) {
      return confirm(operation.id, waitForPayment: operation.waitForPayment);
    }
    if (_lastRequest == null) return null;
    busy = true;
    error = null;
    _notify();
    try {
      var response = await _chat(_lastRequest!);
      // Nothing nearby: widen once to the whole district instead of answering
      // "no hay espacios" when the closest supply is just outside 5 km.
      if (_isEmptySearch(response) &&
          (_lastRequest!['radius'] as num) < widenedRadius) {
        final widened = {
          ..._lastRequest!,
          'requestId': const Uuid().v4(),
          'radius': widenedRadius,
          'conversationId': response['conversationId'],
        };
        final second = await _chat(widened);
        if (!_isEmptySearch(second)) {
          response = {
            ...second,
            'message':
                'No había espacios a ${(_lastRequest!['radius'] as num) ~/ 1000} km, así que amplié la búsqueda a ${widenedRadius ~/ 1000} km. ${second['message']}',
          };
        }
      }
      conversationId = response['conversationId'] as String;
      _lastRequest = null;
      _entries.add(
        CopilotEntry(
          user: false,
          text: '${response['message']}',
          data: response,
        ),
      );
    } on Object catch (e) {
      error = e.toString();
    } finally {
      busy = false;
      _notify();
    }
    return null;
  }

  Future<void> propose(String action, String reservationId) async {
    if (disposed || busy || hasPendingOperation) return;
    _lastRequest = null;
    busy = true;
    error = null;
    _notify();
    try {
      final proposal =
          await repository.request(
                'POST',
                '/copilot/propose-action',
                body: {'action': action, 'reservationId': reservationId},
              )
              as Map<String, dynamic>;
      _entries.add(
        CopilotEntry(
          user: false,
          text:
              'Revisa el resumen. No se ha realizado ninguna operación todavía.',
          data: {'proposal': proposal},
        ),
      );
    } on Object catch (e) {
      error = e.toString();
    } finally {
      busy = false;
      _notify();
    }
  }

  /// Confirms a proposal and returns the server-verified reservation, or null
  /// when nothing was confirmed (busy, duplicate, failure).
  Future<Map<String, dynamic>?> confirm(
    String id, {
    bool waitForPayment = false,
  }) async {
    if (disposed ||
        busy ||
        completedConfirmations.contains(id) ||
        declinedConfirmations.contains(id) ||
        (_operation != null && _operation!.id != id)) {
      return null;
    }
    _operation ??= (id: id, waitForPayment: waitForPayment, accepted: false);
    _lastRequest = null;
    Map<String, dynamic>? verified;
    busy = true;
    error = null;
    _notify();
    try {
      if (!_operation!.accepted) {
        try {
          await repository.request('POST', '/copilot/confirm/$id');
          _operation = (id: id, waitForPayment: waitForPayment, accepted: true);
        } on ParkingApiException catch (e) {
          if (const [
            400,
            401,
            403,
            404,
            409,
            410,
            422,
          ].contains(e.statusCode)) {
            _operation = null;
            completedConfirmations.add(id);
          }
          rethrow;
        }
      }
      Map<String, dynamic>? operation;
      for (var i = 0; i < 40; i++) {
        if (disposed) return null;
        operation =
            await repository.request('GET', '/copilot/commands/$id')
                as Map<String, dynamic>;
        if (operation['status'] != 'PENDING') break;
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      if (operation?['status'] == 'PENDING') {
        throw ParkingApiException(
          'Solicitud recibida y todavía en proceso. Revisa su estado; no crees una segunda operación.',
        );
      }
      if (operation?['status'] == 'FAILED') {
        completedConfirmations.add(id);
        _operation = null;
        throw ParkingApiException(
          '${(operation?['result'] as Map?)?['message']}',
        );
      }
      final result = operation!['result'] as Map<String, dynamic>;
      final reservationId = (result['reservationId'] ?? result['id']) as String;
      var reservation =
          await repository.request('GET', '/reservations/$reservationId')
              as Map<String, dynamic>;
      if (waitForPayment) {
        for (
          var i = 0;
          i < 20 &&
              reservation['status'] == 'PENDING_PAYMENT' &&
              reservation['payment_attempt'] != null;
          i++
        ) {
          await Future<void>.delayed(const Duration(milliseconds: 500));
          if (disposed) return null;
          reservation =
              await repository.request('GET', '/reservations/$reservationId')
                  as Map<String, dynamic>;
        }
      }
      completedConfirmations.add(id);
      _operation = null;
      _entries.add(
        CopilotEntry(
          user: false,
          text: switch (reservation['status']) {
            'CONFIRMED' => 'El servidor confirmó tu reserva.',
            'CANCELLED' =>
              'Reserva cancelada. La devolución, si corresponde, se procesa por separado.',
            'PENDING_PAYMENT' =>
              'La plaza está retenida. El pago todavía no ha confirmado la reserva.',
            _ => 'Estado verificado con el servidor: ${reservation['status']}.',
          },
          data: {
            'reservations': [reservation],
          },
        ),
      );
      verified = reservation;
    } on Object catch (e) {
      error = e.toString();
    } finally {
      busy = false;
      _notify();
    }
    return verified;
  }

  Future<void> refreshReservation(String id) async {
    if (disposed || busy || hasPendingOperation) return;
    _lastRequest = null;
    busy = true;
    error = null;
    _notify();
    try {
      final reservation =
          await repository.request('GET', '/reservations/$id')
              as Map<String, dynamic>;
      _entries.add(
        CopilotEntry(
          user: false,
          text: 'Estado actualizado desde el servidor.',
          data: {
            'reservations': [reservation],
          },
        ),
      );
    } on Object catch (e) {
      error = e.toString();
    } finally {
      busy = false;
      _notify();
    }
  }

  /// Records a spoken command (e.g. "confirmo pago") in the conversation
  /// without sending it to the agent.
  void addUserNote(String text) => addNote(text, user: true);

  /// Adds a local turn (e.g. the reply to a spoken "no") without calling the agent.
  void addNote(String text, {required bool user}) {
    _entries.add(CopilotEntry(user: user, text: text));
    _notify();
  }

  /// Declined proposals cannot be confirmed by a later answer or tap.
  final declinedConfirmations = <String>{};

  void decline(String id) {
    declinedConfirmations.add(id);
    _notify();
  }

  @visibleForTesting
  void debugAddEntry(CopilotEntry entry) {
    _entries.add(entry);
    _notify();
  }

  void _notify() {
    if (!disposed) notifyListeners();
  }

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }
}
