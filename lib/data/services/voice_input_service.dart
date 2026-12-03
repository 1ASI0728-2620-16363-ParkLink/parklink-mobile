import 'package:flutter/foundation.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:speech_to_text/speech_recognition_result.dart';
import 'package:speech_to_text/speech_to_text.dart';

/// Dictation port used by the Copilot sheet. Kept small so tests can fake it.
abstract class VoiceInput {
  bool get listening;

  /// Starts dictation. [onText] receives partial and final transcripts;
  /// [isFinal] is true once the recognizer finished the utterance.
  /// [onLevel] receives a normalized 0..1 sound level.
  /// [onStopped] fires when the recognizer stops for any reason.
  /// Returns false when speech recognition is unavailable or denied.
  Future<bool> start({
    required void Function(String text, bool isFinal) onText,
    void Function(double level)? onLevel,
    void Function()? onStopped,
  });
  Future<void> stop();
  Future<void> cancel();
}

class SpeechVoiceInput implements VoiceInput {
  SpeechVoiceInput([SpeechToText? speech]) : _speech = speech ?? SpeechToText();
  static final shared = SpeechVoiceInput();
  final SpeechToText _speech;
  bool _ready = false;
  String? _locale;
  void Function(bool completed)? _finishSession;
  Future<bool>? _starting;
  Future<void>? _cancelling;

  @override
  bool get listening => _speech.isListening;

  Future<bool> _init() async {
    if (_ready) return true;
    _ready = await _speech.initialize(
      onStatus: (status) {
        // notListening can arrive before the final transcript. Only done
        // means the recognizer has delivered it and released the microphone.
        if (status == SpeechToText.doneStatus) {
          _finishSession?.call(true);
        }
      },
      onError: (_) => _finishSession?.call(false),
    );
    if (_ready) {
      final locales = await _speech.locales();
      String? pick(bool Function(String id) test) {
        for (final l in locales) {
          if (test(l.localeId.replaceAll('-', '_'))) return l.localeId;
        }
        return null;
      }

      _locale =
          pick((id) => id == 'es_PE') ??
          pick((id) => id == 'es_419' || id == 'es_US') ??
          pick((id) => id.startsWith('es'));
    }
    return _ready;
  }

  @override
  Future<bool> start({
    required void Function(String text, bool isFinal) onText,
    void Function(double level)? onLevel,
    void Function()? onStopped,
  }) async {
    await _cancelling;
    if (_starting != null) return false;
    final starting = _listen(onText, onLevel, onStopped);
    _starting = starting;
    try {
      return await starting;
    } finally {
      _starting = null;
    }
  }

  Future<bool> _listen(
    void Function(String, bool) onText,
    void Function(double)? onLevel,
    void Function()? onStopped,
  ) async {
    try {
      if (!await _init()) return false;
      String? transcript;
      _finishSession = (completed) {
        _finishSession = null;
        if (completed && transcript != null) onText(transcript!, true);
        onStopped?.call();
      };
      await _speech.listen(
        onResult: (SpeechRecognitionResult result) {
          if (_finishSession == null) return;
          if (result.finalResult) {
            transcript = result.recognizedWords;
          } else {
            onText(result.recognizedWords, false);
          }
        },
        onSoundLevelChange: onLevel == null
            // Platform levels are roughly -2..10 dB; normalize to 0..1.
            ? null
            : (db) => onLevel(((db + 2) / 12).clamp(0, 1).toDouble()),
        listenOptions: SpeechListenOptions(
          localeId: _locale,
          partialResults: true,
          cancelOnError: true,
          listenMode: ListenMode.dictation,
          pauseFor: const Duration(seconds: 3),
          listenFor: const Duration(seconds: 45),
        ),
      );
      if (!listening && _finishSession != null) {
        // The plugin can acknowledge listen before emitting its start status.
        await Future<void>.delayed(const Duration(milliseconds: 300));
      }
      if (listening) return true;
      _finishSession = null;
      return false;
    } on Object {
      _finishSession = null;
      return false;
    }
  }

  @override
  Future<void> stop() => _speech.stop();

  @override
  Future<void> cancel() async {
    final cancelling = _cancelling ??= _cancel();
    try {
      await cancelling;
    } finally {
      _cancelling = null;
    }
  }

  Future<void> _cancel() async {
    await _starting;
    _finishSession = null;
    await _speech.cancel();
  }
}

/// Spoken replies port used by the Copilot sheet. Kept small so tests can fake it.
abstract class VoiceOutput {
  /// Speaks [text] and completes when finished (or interrupted).
  Future<void> speak(String text);
  Future<void> stop();
}

class TtsVoiceOutput implements VoiceOutput {
  TtsVoiceOutput([FlutterTts? tts]) : _tts = tts ?? FlutterTts();
  static final shared = TtsVoiceOutput();
  final FlutterTts _tts;
  Future<void>? _initialization;
  int _turn = 0;

  Future<void> _init() async {
    await _tts.awaitSpeakCompletion(true);
    // Share the session with speech recognition so listening after a reply
    // keeps working, and play through the speaker rather than the earpiece.
    await _tts.setSharedInstance(true);
    await _tts.setIosAudioCategory(
      IosTextToSpeechAudioCategory.playAndRecord,
      const [
        IosTextToSpeechAudioCategoryOptions.defaultToSpeaker,
        IosTextToSpeechAudioCategoryOptions.allowBluetooth,
        IosTextToSpeechAudioCategoryOptions.allowBluetoothA2DP,
        IosTextToSpeechAudioCategoryOptions.mixWithOthers,
      ],
      IosTextToSpeechAudioMode.voicePrompt,
    );
    for (final language in const ['es-PE', 'es-MX', 'es-US', 'es-ES']) {
      if (await _tts.isLanguageAvailable(language) == true) {
        await _tts.setLanguage(language);
        break;
      }
    }
    await _tts.setSpeechRate(0.5);
  }

  @override
  Future<void> speak(String text) async {
    final turn = ++_turn;
    // Never let a missing "done" callback freeze the conversation: allow
    // roughly the time it takes to say the text, then move on.
    final budget = Duration(
      milliseconds: 3000 + 450 * text.split(RegExp(r'\s+')).length,
    );
    try {
      await (_initialization ??= _init()).timeout(const Duration(seconds: 3));
      if (turn != _turn) return;
      await _tts.speak(text).timeout(budget);
    } on Object {
      if (turn == _turn) await stop();
    }
    if (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS) {
      // Give AVAudioSession time to hand the route back to recognition.
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
  }

  @override
  Future<void> stop() async {
    _turn++;
    try {
      await _tts.stop();
    } on Object {
      // Nothing to stop.
    }
  }
}

/// Turns a chat reply into something natural to hear: drops demo tags and
/// reads "S/ 8.50" as "8 soles con 50".
String speakableReply(String text) => text
    .replaceAll(RegExp(r'\[[^\]]*\]\s*'), '')
    .replaceAllMapped(
      RegExp(r'S/\s?(\d+)(?:\.(\d{2}))?'),
      (m) => m[2] == null || m[2] == '00'
          ? '${m[1]} soles'
          : '${m[1]} soles con ${m[2]}',
    )
    .trim();
