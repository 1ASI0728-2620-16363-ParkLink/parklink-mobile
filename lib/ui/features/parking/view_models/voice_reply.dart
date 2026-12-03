/// How a spoken answer to a yes/no question from Copilot should be treated.
enum VoiceReply { yes, no, other }

const _accents = {'á': 'a', 'é': 'e', 'í': 'i', 'ó': 'o', 'ú': 'u', 'ü': 'u'};

String _normalize(String text) {
  var out = text.toLowerCase();
  _accents.forEach((from, to) => out = out.replaceAll(from, to));
  return out
      .replaceAll(RegExp(r'[^a-zñ ]'), ' ')
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
}

bool _hasAny(String text, List<String> phrases) =>
    phrases.any((p) => RegExp('(^| )$p( |\$)').hasMatch(text));

// Refusals win over everything: "no, no pagues" must never pay.
const _no = [
  'no',
  'nop',
  'nel',
  'nunca',
  'cancela',
  'cancelar',
  'cancelalo',
  'espera',
  'esperate',
  'detente',
  'olvidalo',
  'ahora no',
  'mejor no',
  'todavia no',
  'aun no',
];

const _yes = {
  'si',
  'si dale',
  'si por favor',
  'claro que si',
  'dale',
  'ok',
  'okay',
  'adelante',
  'perfecto adelante',
  'procede',
  'hazlo',
  'confirmo',
  'si confirmo',
  'lo confirmo',
  'si lo confirmo',
  'confirma',
  'confirmalo',
  'si confirma',
  'confirmame',
  'de acuerdo',
  'por supuesto',
  'afirmativo',
  'esta bien',
};

const _pay = {
  'confirmo pago',
  'confirmo el pago',
  'si confirmo el pago',
  'paga',
  'pagalo',
  'si pagalo',
  'paga y reserva',
};

const _reserve = {
  'reserva',
  'reservalo',
  'si reservalo',
  'confirmo la reserva',
  'confirmame la reserva',
};

/// Only an explicit answer to the current proposal can authorize a payment.
VoiceReply classifyVoiceReply(String text, {String? action}) {
  final t = _normalize(text);
  if (t.isEmpty) return VoiceReply.other;
  if (_hasAny(t, _no)) return VoiceReply.no;
  if (text.contains('?') || text.contains('¿')) return VoiceReply.other;
  if (_yes.contains(t)) return VoiceReply.yes;
  if (_pay.contains(t) &&
      (action == null || action == 'pay' || action == 'hold_and_pay')) {
    return VoiceReply.yes;
  }
  if (_reserve.contains(t) &&
      (action == null ||
          action == 'hold' ||
          action == 'hold_and_pay' ||
          action == 'offer')) {
    return VoiceReply.yes;
  }
  if (t == 'confirmo la cancelacion' &&
      (action == null || action == 'cancel')) {
    return VoiceReply.yes;
  }
  return VoiceReply.other;
}
