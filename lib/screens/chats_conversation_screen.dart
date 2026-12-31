// ============================================================================
// ONE CONVERSATION — full screen (opened from المحادثات or "محادثات اليوم").
//
// Layout (top -> bottom):
//   header: back · title (tap to rename) · save button
//   messages: heard speech on the LEFT (+ "توضيح النص"),
//             the user's typed text as a voice message on the RIGHT
//   bottom bar: typing field + ✦ (improve), then the mic or send button
// A brand-new conversation shows the start card instead of the messages.
//
// Needs internet: mic (speech -> text), send (text -> speech), ✦ improve.
// Works offline: typing, reading, playing saved audio, saved improvements.
// The mic also needs the big listen button (الرئيسية) on.
//
// Sections below: back / leave · title · listening · sending · playback ·
// AI enhancement · automatic title · scrolling · build · then the small widgets.
//
// NAMING RULES (Chats page)
// - Private classes in this file start with "_Chats" (e.g. _ChatsComposerBar).
// - Public classes shared between the chats files start with "Chats".
// - Keys follow page_element: chats_... (see the Keys list in the guide).
// - Booleans start with "is" / "has". Functions describe what they do.
// - Colors / text styles / sizes come ONLY from lib/core/theme.
//   No Color(0x...) and no fontSize in this file.
// - Spelling: hesak (not heask).
// ============================================================================

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/data/hesak_mode_store.dart';
import '../core/theme/hesak_colors.dart';
import '../core/theme/hesak_sizes.dart';
import '../core/theme/hesak_text_styles.dart';
import '../core/data/hesak_connection.dart';
import '../services/ai/hesak_conversation_title_service.dart';
import '../services/ai/hesak_online_request.dart';
import '../services/ai/hesak_speech_to_text_service.dart';
import '../services/ai/hesak_text_enhance_service.dart';
import '../services/ai/hesak_text_clarify_service.dart';
import '../services/ai/hesak_tts_service.dart';
import '../services/conversation_service.dart';
import '../widgets/hesak_confirm_dialog.dart';
import '../widgets/hesak_listening_required.dart';
import '../widgets/hesak_toast.dart';
import 'chats_models.dart';

/// Body text of a chat bubble.
/// TODO: ask the team to add `HesakTextStyles.chatMessage` (14.5, w400,
/// height 1.7, textPrimary) and use it here instead of this copyWith.
TextStyle get _chatsMessageTextStyle => HesakTextStyles.itemTitle.copyWith(
  fontWeight: FontWeight.w400,
  height: 1.7,
);

/// Gradient of the bar's centre button, reused for the main chat actions.
LinearGradient get _chatsPrimaryGradient => LinearGradient(
  begin: Alignment.topLeft,
  end: Alignment.bottomRight,
  colors: <Color>[HesakColors.primaryMuted, HesakColors.primary],
);

/// What the user chose in the text-enhancement sheet.
enum _ChatsEnhancementChoice { accept, keepOriginal }

/// One conversation, full screen. The bottom bar is NOT shown here
/// (it is pushed on the root navigator from chats_screen.dart).
class ChatsConversationScreen extends StatefulWidget {
  const ChatsConversationScreen({super.key, required this.conversation});

  final ChatsConversation conversation;

  @override
  State<ChatsConversationScreen> createState() =>
      _ChatsConversationScreenState();
}

class _ChatsConversationScreenState extends State<ChatsConversationScreen>
    with SingleTickerProviderStateMixin {
  final ScrollController _messagesScrollController = ScrollController();
  final TextEditingController _composerController = TextEditingController();
  final TextEditingController _titleController = TextEditingController();

  /// Drives the moving bars while listening.
  late final AnimationController _listeningBarsController =
  AnimationController(vsync: this, duration: Duration(seconds: 1));

  bool _isListening = false;

  /// Live words of the sentence still being spoken ('' = none).
  /// confirmed = heard the same twice (stays) · pending = last guesses (may change).
  String _liveConfirmed = '';
  String _livePending = '';

  /// false = show only confirmed words (a deaf user should not read guesses).
  static const bool _showPendingWords = false;

  /// Everything heard since the mic was turned on stays in ONE live card,
  /// even across pauses. It becomes a message only when listening stops.
  String _turnText = '';
  bool _isEditingTitle = false;


  /// Accepted enhancements whose purple box is currently open.
  final Set<String> _openEnhancedMessageIds = <String>{};

  /// Voice playback (text-to-speech messages).
  String? _playingMessageId;
  int _playingWordIndex = 0;
  Timer? _playbackTimer;

  /// Real audio playback: the highlight follows the audio position.
  StreamSubscription<Duration>? _audioPositionSubscription;
  StreamSubscription<void>? _audioCompletedSubscription;

  /// Demo only: fake incoming speech while listening.
  Timer? _demoTranscriptTimer;

  /// Listening stops by itself after this long with no new words
  /// (mic left on by mistake, or something stuck).
  Timer? _silenceTimer;
  static const Duration _silenceLimit = Duration(seconds: 20);

  /// Requests in progress (show loading, block repeated taps).
  bool _isSending = false;
  bool _isStartingListening = false;
  bool _isEnhancingComposer = false;
  bool _isNamingConversation = false; // The AI is choosing a title
  final Set<String> _enhancingMessageIds = <String>{};
  final Set<String> _preparingAudioIds = <String>{};

  /// Scroll indicator + jump-to-end button state.
  double _scrollProgress = 1.0;
  double _visibleFraction = 1.0;
  bool _isAtBottom = true;

  ChatsConversation get _conversation => widget.conversation;

  bool get _hasComposerText => _composerController.text.trim().isNotEmpty;

  @override
  void initState() {
    super.initState();
    _messagesScrollController.addListener(_updateScrollIndicator);
    _composerController.addListener(() => setState(() {}));
    // The big listen button turned off -> stop listening here too.
    HesakModeStore.instance.addListener(_stopIfMainListeningOff);
    // The internet dropped -> speech-to-text stops (it runs on the server).
    HesakConnection.instance.addListener(_stopIfInternetDropped);
    WidgetsBinding.instance
        .addPostFrameCallback((_) => _updateScrollIndicator());
  }

  @override
  void dispose() {
    HesakModeStore.instance.removeListener(_stopIfMainListeningOff);
    HesakConnection.instance.removeListener(_stopIfInternetDropped);
    _playbackTimer?.cancel();
    _stopFollowingAudio();
    _demoTranscriptTimer?.cancel();
    _silenceTimer?.cancel();
    final String heardText = _heardTextNotYetAdded;
    if (heardText.isNotEmpty) {
      // Leaving the screen mid-turn: keep what was said.
      _conversation.messages.add(ChatsMessage(
        id: 'in_${DateTime.now().microsecondsSinceEpoch}',
        kind: ChatsMessageKind.speechToText,
        originalText: heardText,
        sentAt: DateTime.now(),
      ));
      _conversation.markStarted();
    }
    HesakSpeechToTextService.instance.stop();
    _listeningBarsController.dispose();
    _messagesScrollController.dispose();
    _composerController.dispose();
    _titleController.dispose();
    super.dispose();
  }

  // -------------------------------------------------------------------------
  // Back / leave
  // -------------------------------------------------------------------------

  /// Brand-new and nothing sent or heard yet. Turning the mic on is NOT
  /// enough: a conversation starts (and is saved) only with its first real
  /// message, heard (speech -> text) or sent (text -> speech).
  bool get _isUntouchedNewConversation =>
      !_conversation.hasStartedListening &&
      _conversation.messages.isEmpty &&
      _heardTextNotYetAdded.isEmpty;

  /// Words already heard but not added as a message yet (current turn).
  String get _heardTextNotYetAdded =>
      <String>[_turnText, _liveConfirmed].where((String s) => s.isNotEmpty).join(' ');

  /// Back arrow / phone back:
  ///   - nothing done yet, or already saved -> leave right away
  ///   - otherwise -> asks EVERY time (shared HesakConfirmDialog style):
  ///       "حفظ" = save and leave · "خروج دون حفظ" = leave · tap outside = stay
  Future<void> _handleBackPressed() async {
    // Words heard but not added yet become a message first (so they are kept).
    final String heardText = _heardTextNotYetAdded;
    if (heardText.isNotEmpty) {
      _turnText = '';
      _liveConfirmed = '';
      _livePending = '';
      _addIncomingMessage(heardText);
    }
    if (_isUntouchedNewConversation || _conversation.isSaved) {
      Navigator.of(context).pop();
      return;
    }
    final bool? shouldSave = await showHesakChoiceDialog(
      context,
      title: 'هل تريد حفظ المحادثة؟',
      message: 'ستُحذف المحادثة تلقائيًا بعد 24 ساعة إذا لم تحفظها',
      confirmLabel: 'حفظ',
      cancelLabel: 'خروج دون حفظ',
      icon: Icons.bookmark_border_rounded,
      isDanger: false,
    );
    if (!mounted || shouldSave == null) return; // Closed: stay here
    if (shouldSave) _conversation.isSaved = true;
    Navigator.of(context).pop();
  }

  /// Saves / un-saves this conversation from the header button.
  void _toggleConversationSaved() {
    setState(() => _conversation.isSaved = !_conversation.isSaved);
    showHesakToast(
      context,
      _conversation.isSaved ? 'تم حفظ المحادثة' : 'تم إلغاء حفظ المحادثة',
      icon: _conversation.isSaved ? Icons.bookmark_rounded : Icons.bookmark_border_rounded,
      atTop: true, // The keyboard may cover the bottom here
    );
  }

  // -------------------------------------------------------------------------
  // Title editing (tap the title at any time)
  // -------------------------------------------------------------------------

  /// Turns the title into a text field.
  void _startEditingTitle() {
    _titleController.text = _conversation.title;
    setState(() => _isEditingTitle = true);
  }

  /// true only when the typed name is really different from the current
  /// one (typing it back to the old name makes ✓ grey again).
  bool get _hasNewTitle {
    final String typed = _titleController.text.trim();
    return typed.isNotEmpty && typed != _conversation.title.trim();
  }

  /// Applies the typed title. Nothing changed -> just closes the field.
  void _saveEditedTitle() {
    final bool hasChanged = _hasNewTitle;
    setState(() {
      if (hasChanged) {
        _conversation.title = _titleController.text.trim();
        _conversation.markEdited(); // A real change -> new "last change" time
      }
      _isEditingTitle = false;
    });
    // Saved conversations are saved again right away; others are saved
    // when the user leaves the conversation.
    if (hasChanged && _conversation.isSaved) {
      ConversationService.instance.saveConversation(_conversation);
    }
    if (hasChanged) showHesakToast(context, 'تم تغيير اسم المحادثة', atTop: true);
  }

  // -------------------------------------------------------------------------
  // Listening (speech → text)
  // -------------------------------------------------------------------------

  /// Follows the big listen button (الرئيسية):
  ///  - the mic turns faded / normal right away when it's turned off / on
  ///  - listening here stops when it's turned off
  void _stopIfMainListeningOff() {
    if (!mounted) return;
    if (!_isListening || HesakModeStore.instance.isListening) {
      setState(() {}); // Just redraw the mic (faded or normal)
      return;
    }
    _stopSpeechToText();
  }

  /// The internet dropped while turning speech into text -> stop it and tell
  /// the user. The big listen button stays on (it works without internet).
  void _stopIfInternetDropped() {
    if (!mounted || !_isListening || HesakConnection.instance.isOnline) return;
    if (!HesakSpeechToTextService.instance.needsInternet) return;
    _stopSpeechToText();
    showHesakToast(
      context,
      'انقطع الاتصال بالإنترنت',
      icon: Icons.wifi_off_rounded,
      atTop: true, // The keyboard may cover the bottom here
    );
  }

  /// Stops listening in this conversation (the bars and the text stop).
  void _stopSpeechToText() {
    setState(() => _isListening = false);
    _listeningBarsController.stop();
    _demoTranscriptTimer?.cancel();
    _silenceTimer?.cancel();
    _stopServerSpeechToText();
  }

  /// Starts (again) the 20-second silence countdown. Called when listening
  /// starts and every time new words arrive.
  void _restartSilenceTimer() {
    _silenceTimer?.cancel();
    if (!_isListening) return;
    _silenceTimer = Timer(_silenceLimit, _stopAfterSilence);
  }

  /// 20 seconds with no new words: stop listening (what was heard is kept
  /// as a message, like pressing stop).
  void _stopAfterSilence() {
    if (!mounted || !_isListening) return;
    _stopSpeechToText();
    showHesakToast(
      context,
      'توقف الاستماع لعدم وجود كلام',
      icon: Icons.mic_off_rounded,
      atTop: true, // The keyboard may cover the bottom here
    );
  }

  /// Stops the server stream; the live line goes away once the last text arrived.
  void _stopServerSpeechToText() {
    HesakSpeechToTextService.instance.stop().whenComplete(() {
      if (!mounted) return;
      _commitTurn(); // the last words become a message
      setState(() {
        _liveConfirmed = '';
        _livePending = '';
      });
    });
  }

  /// Listening stopped: the live card (finished sentences + the last
  /// confirmed words) becomes one normal message.
  void _commitTurn() {
    if (!mounted) return;
    final String text = _heardTextNotYetAdded;
    _turnText = '';
    _liveConfirmed = '';
    if (text.isEmpty) return;
    _addIncomingMessage(text);
  }
  /// Shows the right message for an internet failure.
  /// [offlineMessage] = no internet before starting (nothing was sent).
  void _showNetworkError(HesakNetworkException error, String offlineMessage) {
    if (!mounted) return;
    showHesakToast(
      context,
      error.wasOffline ? offlineMessage : 'انقطع الاتصال بالإنترنت، حاول مرة أخرى',
      icon: Icons.wifi_off_rounded,
      atTop: true, // The keyboard covers the bottom here
    );
  }

  /// Any other failure (not the internet).
  void _showFailure(String message) {
    if (!mounted) return;
    showHesakToast(context, message, icon: Icons.error_outline_rounded, atTop: true);
  }

  /// Starts / stops listening. While listening, typing is disabled
  /// (the composer is replaced by the listening bar).
  /// Starting needs the big listen button (الرئيسية) on, and the internet
  /// because speech-to-text runs on the server.
  Future<void> _toggleListening() async {
    if (_isStartingListening || _isSending) return; // Block repeated taps
    if (!_isListening) {
      _isStartingListening = true;
      try {
        if (!await hesakRequireListening(context)) return;
        if (!mounted) return;
        final HesakSpeechToTextService stt = HesakSpeechToTextService.instance;
        if (stt.needsInternet && !await HesakConnection.instance.checkNow()) {
          _showNetworkError(
            HesakNetworkException(wasOffline: true),
            'تحويل الكلام إلى نص يتطلب اتصالًا بالإنترنت',
          );
          return;
        }
      } finally {
        _isStartingListening = false;
      }
    }
    if (!mounted) return;
    // Only the mic changes here: the conversation starts with its first
    // real message (see _addIncomingMessage / _sendComposerText).
    setState(() => _isListening = !_isListening);
    if (_isListening) {
      _listeningBarsController.repeat();
      _restartSilenceTimer();
      if (HesakSpeechToTextService.instance.isConnected) {
        _startRealSpeechToText(); // Faster-Whisper on the Hesak server
      } else {
        _startDemoTranscript(); // No HESAK_SERVER_URL in env.json -> demo
      }
    } else {
      _listeningBarsController.stop();
      _demoTranscriptTimer?.cancel();
      _silenceTimer?.cancel();
      _stopServerSpeechToText();
    }
  }


  /// Connects to the server; every finished sentence becomes a message on the left.
  Future<void> _startRealSpeechToText() async {
    try {
      await HesakSpeechToTextService.instance.start(
        // A sentence is finished: add it to the live card (stays open until
        // the user stops listening).
        onText: (String text) {
          if (!mounted) return;
          setState(() {
            _turnText = _turnText.isEmpty ? text : '$_turnText $text';
            _liveConfirmed = '';
            _livePending = '';
          });
          _restartSilenceTimer(); // New words -> the 20 seconds start again
          if (_isAtBottom) _scrollToEnd();
        },
        // Word by word while the person is still talking.
        onLive: (String confirmed, String pending) {
          if (!mounted) return;
          final bool isNew =
              _turnText.isEmpty && _liveConfirmed.isEmpty && _livePending.isEmpty;
          // Only real new words count (repeated updates during silence don't).
          final bool hasNewWords = (confirmed != _liveConfirmed || pending != _livePending) &&
              (confirmed.isNotEmpty || pending.isNotEmpty);
          if (hasNewWords) _restartSilenceTimer();
          setState(() {
            _liveConfirmed = confirmed;
            _livePending = pending;
          });
          if (isNew || _isAtBottom) _scrollToEnd();
        },
        onConnectionLost: () {
          if (!mounted || !_isListening) return;
          _stopSpeechToText();
          _showFailure('انقطع الاتصال بخادم تحويل الكلام');
        },
      );
    } catch (e) {
      debugPrint('🔴 [STT] could not start: $e');
      if (!mounted || !_isListening) return;
      _stopSpeechToText();
      _showFailure('تعذّر الاتصال بخادم تحويل الكلام');
    }
  }  void _startDemoTranscript() {
    _demoTranscriptTimer?.cancel();
    _demoTranscriptTimer = Timer(Duration(milliseconds: 2600), () {
      if (!mounted || !_isListening) return;
      _addIncomingMessage('مرحبا كيف اقدر اساعدك اليوم');
    });
  }

  /// Adds heard speech (already turned into text) on the left.
  void _addIncomingMessage(String text) {
    _restartSilenceTimer(); // Heard speech counts as talking
    setState(() {
      _conversation.markStarted(); // First real message = the conversation starts
      _conversation.messages.add(ChatsMessage(
        id: 'in_${DateTime.now().microsecondsSinceEpoch}',
        kind: ChatsMessageKind.speechToText,
        originalText: text,
        sentAt: DateTime.now(),
      ));
    });
    _scrollToEnd();
    _suggestTitleIfNeeded();
  }

  // -------------------------------------------------------------------------
  // Sending (text → speech)
  // -------------------------------------------------------------------------

  /// Sends the composer text as a voice message (text shown under it).
  /// Generating new speech needs the internet. On failure the typed text
  /// stays in the field so the user can try again.

  Future<void> _sendComposerText() async {
    final String text = _composerController.text.trim();


    if (text.isEmpty || _isListening || _isSending || _isStartingListening) return;

    setState(() => _isSending = true);
    final String messageId = 'out_${DateTime.now().microsecondsSinceEpoch}';
    String? audioFileName;
    try {
      audioFileName = await hesakRunOnline(() async {
        final HesakTtsService tts = HesakTtsService.instance;
        // Not connected yet: no audio file is created (mock playback).
        if (!tts.isConnected) return null;
        return tts.generateAndSave(
          text: text,
          conversationId: _conversation.id,
          messageId: messageId,
        );
      });
    } on HesakNetworkException catch (e) {
      _showNetworkError(e, 'تحويل النص إلى صوت يتطلب اتصالًا بالإنترنت');
      return;
    } catch (e) {
      debugPrint('tts error: $e');
      _showFailure('تعذّر تحويل النص إلى صوت، حاول مرة أخرى');
      return;
    } finally {
      if (mounted) setState(() => _isSending = false);
    }
    if (!mounted) return;

    final ChatsMessage message = ChatsMessage(
      id: messageId,
      kind: ChatsMessageKind.textToSpeech,
      originalText: text,
      sentAt: DateTime.now(),
      voiceDuration: chatsEstimateVoiceDuration(text),
      audioFileName: audioFileName,
    );
    setState(() {
      _conversation.messages.add(message);
      _conversation.markStarted();
      // Clear only if the user didn't change the text meanwhile.
      if (_composerController.text.trim() == text) _composerController.clear();
    });
    _scrollToEnd();
    _playMessage(message); // speak it right away
    _suggestTitleIfNeeded();
  }

  // -------------------------------------------------------------------------
  // Voice playback with spoken-word highlight
  // -------------------------------------------------------------------------

  /// Play button of a voice message.
  ///   - Saved audio on the phone -> plays it (no internet, no ElevenLabs call).
  ///   - No saved audio -> must be generated again (needs internet).
  ///   - TTS not connected yet -> mock playback (word highlight only).
  Future<void> _playMessage(ChatsMessage message) async {
    final HesakTtsService tts = HesakTtsService.instance;
    final bool isStopping = _playingMessageId == message.id;
    if (isStopping || !tts.isConnected) {
      if (isStopping) tts.stop();
      _stopFollowingAudio();
      _togglePlayback(message);
      return;
    }
    if (_preparingAudioIds.contains(message.id)) return;
    setState(() => _preparingAudioIds.add(message.id)); // Before any await

    try {
      final String? fileName = message.audioFileName;
      if (fileName != null && await tts.hasSavedAudio(fileName)) {
        if (!mounted) return;
        final Duration? duration = await tts.playSaved(fileName);
        _followAudio(message, duration);
        return;
      }

      // Audio missing on this phone: generate it again (needs internet).
      final String newFileName = await hesakRunOnline(() => tts.generateAndSave(
        text: message.originalText,
        conversationId: _conversation.id,
        messageId: message.id,
      ));
      if (!mounted) return;
      message.audioFileName = newFileName;
      ConversationService.instance.saveConversation(_conversation);
      final Duration? duration = await tts.playSaved(newFileName);
      _followAudio(message, duration);
    } on HesakNetworkException catch (e) {
      _showNetworkError(e, 'تحويل النص إلى صوت يتطلب اتصالًا بالإنترنت');
    } catch (e) {
      debugPrint('tts error: $e');
      _showFailure('تعذّر تحويل النص إلى صوت، حاول مرة أخرى');
    } finally {
      if (mounted) setState(() => _preparingAudioIds.remove(message.id));
    }
  }

  /// Real audio is playing: the highlight follows WHERE the audio is now
  /// (not a guessed timer), so it stays with the voice (male or female).
  /// Unknown length -> falls back to the timer below.
  void _followAudio(ChatsMessage message, Duration? duration) {
    if (!mounted) return;
    if (duration == null || duration == Duration.zero) {
      _togglePlayback(message);
      return;
    }
    _playbackTimer?.cancel();
    _stopFollowingAudio();

    final List<double> wordEnds = chatsWordEndFractions(message.originalWords);
    final double totalMs = duration.inMilliseconds.toDouble();
    setState(() {
      _playingMessageId = message.id;
      _playingWordIndex = 0;
    });

    final HesakTtsService tts = HesakTtsService.instance;
    _audioPositionSubscription = tts.positionStream.listen((position) {
      if (!mounted || _playingMessageId != message.id) return;
      final double progress = position.inMilliseconds / totalMs;
      // The word being spoken = the first word that hasn't ended yet.
      int index = wordEnds.indexWhere((end) => progress < end);
      if (index == -1) index = wordEnds.length - 1;
      if (index != _playingWordIndex) setState(() => _playingWordIndex = index);
    });
    _audioCompletedSubscription = tts.completedStream.listen((_) {
      _stopFollowingAudio();
      if (mounted && _playingMessageId == message.id) {
        setState(() => _playingMessageId = null);
      }
    });
  }

  /// Stops moving the highlight with the audio.
  void _stopFollowingAudio() {
    _audioPositionSubscription?.cancel();
    _audioPositionSubscription = null;
    _audioCompletedSubscription?.cancel();
    _audioCompletedSubscription = null;
  }

  /// Mock playback: moves the word highlight (no real audio yet).
  void _togglePlayback(ChatsMessage message) {
    _playbackTimer?.cancel();
    if (_playingMessageId == message.id) {
      setState(() => _playingMessageId = null);
      // TODO: stop the text-to-speech engine.
      return;
    }
    final int wordCount = message.originalWords.length;
    final Duration duration =
        message.voiceDuration ?? chatsEstimateVoiceDuration(message.originalText);
    final Duration perWord = Duration(
        milliseconds: (duration.inMilliseconds / math.max(wordCount, 1)).round());

    setState(() {
      _playingMessageId = message.id;
      _playingWordIndex = 0;
    });
    // TODO: speak message.originalText with the text-to-speech engine and
    // move _playingWordIndex from its word-boundary callback instead.
    _playbackTimer = Timer.periodic(perWord, (timer) {
      if (!mounted) {
        timer.cancel();
        return;
      }
      if (_playingWordIndex + 1 >= wordCount) {
        timer.cancel();
        setState(() => _playingMessageId = null);
      } else {
        setState(() => _playingWordIndex++);
      }
    });
  }

  // -------------------------------------------------------------------------
  // AI enhancement
  // -------------------------------------------------------------------------

  /// For a heard message: "توضيح النص" shows the clarified text RIGHT AWAY
  /// in the purple box under the original (no accept / keep window).
  /// The original always stays on top and is never changed.
  /// Tapped again after "إخفاء النص الموضح": shows the saved text (offline too).
  Future<void> _enhanceIncomingMessage(ChatsMessage message) async {
    if (_enhancingMessageIds.contains(message.id)) return;
    // Already improved before (saved): show it, no internet needed.
    if (message.enhancedText == null) {
      setState(() => _enhancingMessageIds.add(message.id));
      try {
        message.enhancedText = await hesakRunOnline(
                () => HesakTextClarifyService.instance.clarify(message.originalText));
      } on HesakNetworkException catch (e) {
        _showNetworkError(e, 'توضيح النص يتطلب اتصالًا بالإنترنت');
        return;
      } catch (e) {
        debugPrint('enhance error: $e');
        _showFailure('تعذّر توضيح النص، حاول مرة أخرى');
        return;
      } finally {
        if (mounted) setState(() => _enhancingMessageIds.remove(message.id));
      }
    }
    if (!mounted) return;
    // Shown again after "إخفاء النص الموضح": just open it, nothing to save.
    if (message.isEnhancementAccepted) {
      setState(() => _openEnhancedMessageIds.add(message.id));
      return;
    }
    setState(() {
      message.isEnhancementAccepted = true;
      _openEnhancedMessageIds.add(message.id);
      _conversation.markEdited();
    });
    // Same as renaming: saved conversations are saved again right away.
    if (_conversation.isSaved) {
      ConversationService.instance.saveConversation(_conversation);
    }
  }

  /// For the composer (the ✦ button next to the typing field) — the ONLY
  /// place with the accept / keep window: accept puts the enhanced text in
  /// the field; keep / ✕ leaves the user's text as it is. Nothing is sent.
  /// On failure the typed text is never changed.
  Future<void> _enhanceComposerText() async {
    final String original = _composerController.text.trim();
    if (_isListening || _isEnhancingComposer) return;
    // Nothing typed yet -> explain instead of doing nothing.
    if (original.isEmpty) {
      await showHesakNoticeDialog(
        context,
        title: 'لا يوجد نص لتحسينه',
        message: 'اكتب رسالتك أولًا، ثم اضغط ✦ لتحسين صياغتها',
        icon: Icons.auto_awesome_rounded,
      );
      return;
    }

    setState(() => _isEnhancingComposer = true);
    final String enhanced;
    try {
      enhanced = await hesakRunOnline(
              () => HesakTextEnhanceService.instance.enhance(original));
    } on HesakNetworkException catch (e) {
      _showNetworkError(e, 'تحسين النص يتطلب اتصالًا بالإنترنت');
      return;
    } catch (e) {
      debugPrint('enhance error: $e');
      _showFailure('تعذّر تحسين النص، حاول مرة أخرى');
      return;
    } finally {
      if (mounted) setState(() => _isEnhancingComposer = false);
    }
    if (!mounted) return;

    final _ChatsEnhancementChoice? choice = await _showEnhancementSheet(
      originalText: original,
      enhancedText: enhanced,
      sourceLabel: 'يقترح حِسّك صياغة أوضح لرسالتك، ويمكنك قبولها أو إبقاء النص الأصلي',
    );
    // Replace only if the user didn't change the text meanwhile.
    if (choice == _ChatsEnhancementChoice.accept &&
        _composerController.text.trim() == original) {
      _composerController.text = enhanced;
      _composerController.selection =
          TextSelection.collapsed(offset: enhanced.length);
    }
  }

  /// Opens the bottom sheet that shows original vs enhanced text.
  Future<_ChatsEnhancementChoice?> _showEnhancementSheet({
    required String originalText,
    required String enhancedText,
    required String sourceLabel,
  }) {
    return showModalBottomSheet<_ChatsEnhancementChoice>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      barrierColor: HesakColors.textPrimary.withValues(alpha: 0.16),
      builder: (_) => _ChatsEnhancementSheet(
        originalText: originalText,
        enhancedText: enhancedText,
        sourceLabel: sourceLabel,
      ),
    );
  }

  // -------------------------------------------------------------------------
  // Automatic title (AI)
  // -------------------------------------------------------------------------

  /// A new conversation is called "محادثة جديدة" until something is said.
  /// After a message is sent or heard, the AI reads the first messages and
  /// gives it a short title (e.g. "موعد المستشفى").
  /// - The title is set ONCE (a greeting gets one too, e.g. "تحية وسلام").
  ///   After that only the user can change it, by renaming the conversation.
  /// - Runs quietly: no loader and no error message. If it fails (offline,
  ///   no key), "محادثة جديدة" stays and the next message tries again.
  /// - A name the user typed is never replaced (also while they type one).
  /// - Not a user change: the conversation's "last change" time stays.
  Future<void> _suggestTitleIfNeeded() async {
    if (_isNamingConversation) return;
    // Already named (by the AI or the user) -> never change it again.
    if (!chatsIsDefaultConversationTitle(_conversation.title)) return;
    final HesakConversationTitleService service = HesakConversationTitleService.instance;
    if (!service.isConnected) return;

    final String currentTitle = _conversation.title;
    _isNamingConversation = true;
    try {
      final String? title = await hesakRunOnline(
              () => service.suggestTitle(_textForTitle()));
      if (title == null) return; // Unusable reply: try with the next message

      // Another conversation already has this title -> add a number
      // ("موعد المستشفى 2"). If the list can't be loaded, keep the title.
      final List<ChatsConversation>? all =
      await ConversationService.instance.loadConversations();
      final String uniqueTitle = all == null
          ? title
          : HesakConversationTitleService.uniqueTitle(
          title,
          all
              .where((ChatsConversation c) => c.id != _conversation.id)
              .map((ChatsConversation c) => c.title));

      // The user renamed it (or is renaming it) meanwhile -> keep their name.
      if (_conversation.title != currentTitle || _isEditingTitle) return;

      if (mounted) {
        setState(() => _conversation.title = uniqueTitle);
      } else {
        _conversation.title = uniqueTitle; // Left meanwhile: the list shows it too
      }
      // Left already, or saved: save now so the new title is kept.
      if (!mounted || _conversation.isSaved) {
        ConversationService.instance.saveConversation(_conversation);
      }
    } catch (e) {
      debugPrint('conversation title error: $e'); // Quiet: the auto name stays
    } finally {
      _isNamingConversation = false;
    }
  }

  /// The first messages (typed + heard), enough for the AI to see the topic.
  String _textForTitle() {
    const int maxLength = 600;
    final StringBuffer text = StringBuffer();
    for (final ChatsMessage message in _conversation.messages) {
      if (text.length >= maxLength) break;
      text.writeln(message.originalText.trim());
    }
    final String all = text.toString().trim();
    return all.length > maxLength ? all.substring(0, maxLength) : all;
  }

  // -------------------------------------------------------------------------
  // Scrolling
  // -------------------------------------------------------------------------

  /// Updates the side indicator and the jump-to-end button.
  void _updateScrollIndicator() {
    if (!_messagesScrollController.hasClients) return;
    final ScrollPosition position = _messagesScrollController.position;
    final double total = position.maxScrollExtent + position.viewportDimension;
    setState(() {
      _visibleFraction = total <= 0
          ? 1.0
          : (position.viewportDimension / total).clamp(0.1, 1.0).toDouble();
      _scrollProgress = position.maxScrollExtent <= 0
          ? 1.0
          : (position.pixels / position.maxScrollExtent)
          .clamp(0.0, 1.0)
          .toDouble();
      _isAtBottom = position.pixels >= position.maxScrollExtent - 24;
    });
  }

  /// Smoothly scrolls to the newest message.
  void _scrollToEnd() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_messagesScrollController.hasClients) return;
      _messagesScrollController.animateTo(
        _messagesScrollController.position.maxScrollExtent,
        duration: Duration(milliseconds: 350),
        curve: Curves.easeOut,
      );
    });
  }

  // -------------------------------------------------------------------------
  // Build
  // -------------------------------------------------------------------------

  // Typing always works (even offline). Only actions that need a
  // server / API check the internet: send (text -> speech), ✦ improve,
  // and the mic (speech -> text).

  @override
  Widget build(BuildContext context) {
    // Rebuilds when listening turns on / off (HesakModeStore).
    return ListenableBuilder(
      listenable: HesakModeStore.instance,
      builder: (context, _) => _buildPage(context),
    );
  }

  /// The whole page: header, messages (or start card), bottom bar.
  Widget _buildPage(BuildContext context) {
    // Hidden while listening (the "جارٍ الاستماع…" hint shows instead).
    final bool isShowingStartCard = _isUntouchedNewConversation && !_isListening;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _handleBackPressed();
      },
      child: Scaffold(
        backgroundColor: HesakColors.chatsConversationBackground,
        body: SafeArea(
          child: Column(
            children: <Widget>[
              // ---- Header: back · title · save ----
              _ChatsConversationHeader(
                title: _conversation.title,
                isEditingTitle: _isEditingTitle,
                titleController: _titleController,
                isSaved: _conversation.isSaved,
                onBack: _handleBackPressed,
                onStartEditingTitle: _startEditingTitle,
                onSaveTitle: _saveEditedTitle,
                onToggleSaved: _toggleConversationSaved,
              ),
              // ---- Start card (new conversation) OR the messages ----
              Expanded(
                child: isShowingStartCard
                    ? Center(
                  child: _ChatsStartListeningCard(
                      onStart: _toggleListening),
                )
                    : Stack(
                  children: <Widget>[
                    _buildMessagesList(),
                    _ChatsScrollIndicator(
                      progress: _scrollProgress,
                      visibleFraction: _visibleFraction,
                    ),
                    if (!_isAtBottom)
                      Positioned(
                        right: 16,
                        bottom: 12,
                        child: _ChatsJumpToEndButton(
                            onPressed: _scrollToEnd),
                      ),
                  ],
                ),
              ),
              // ---- Bottom bar: typing field + ✦, mic / send ----
              _ChatsComposerBar(
                controller: _composerController,
                isListening: _isListening,
                hasText: _hasComposerText,
                listeningBars: _listeningBarsController,
                onEnhance: _enhanceComposerText,
                isEnhancing: _isEnhancingComposer,
                isSending: _isSending,
                onSend: _sendComposerText,
                onToggleListening: _toggleListening,
                // Faded mic while the listen button (الرئيسية) is off.
                isMicAvailable: HesakModeStore.instance.isListening,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Date separator + bubbles, or a hint when there are no messages yet.
  Widget _buildMessagesList() {
    final List<ChatsMessage> messages = _conversation.messages;
    // The open card = sentences of this turn + the words being said now.
    final String liveText =
    <String>[_turnText, _liveConfirmed].where((String s) => s.isNotEmpty).join(' ');
    final bool hasLiveWords =
        liveText.isNotEmpty || (_showPendingWords && _livePending.isNotEmpty);

    if (messages.isEmpty && !hasLiveWords) {
      // Nothing written here unless listening is on.
      if (!_isListening) return SizedBox.expand();
      return Center(
        child: Padding(
          padding: EdgeInsets.all(HesakSizes.pagePadding),
          child: Text(
            'جارٍ الاستماع… سيظهر الكلام من حولك هنا نصًا',
            textAlign: TextAlign.center,
            style: _chatsMessageTextStyle.copyWith(
                color: HesakColors.textSecondary),
          ),
        ),
      );
    }

    // A date line before the first message, and again every time a new day
    // starts (e.g. 4 أكتوبر 11:50 م … then 5 أكتوبر after midnight).
    final List<Object> items = <Object>[];
    for (int i = 0; i < messages.length; i++) {
      if (i == 0 || !chatsIsSameDay(messages[i - 1].sentAt, messages[i].sentAt)) {
        items.add(messages[i].sentAt); // DateTime = date line
      }
      items.add(messages[i]);
    }
    if (hasLiveWords) items.add(_liveWordsMarker); // the sentence being spoken, last

    return ListView.separated(
      key: Key('chats_messages_list'),
      controller: _messagesScrollController,
      // 22 on the left leaves room for the scroll indicator.
      padding: EdgeInsets.fromLTRB(22, 14, 20, 24),
      itemCount: items.length,
      separatorBuilder: (_, __) => SizedBox(height: 14),
      itemBuilder: (_, index) {
        final Object item = items[index];
        if (item is DateTime) {
          return _ChatsDateSeparator(label: chatsFormatDate(item));
        }
        if (identical(item, _liveWordsMarker)) {
          return _ChatsLiveBubble(
            confirmed: liveText,
            pending: _showPendingWords ? _livePending : '',
          );
        }
        final ChatsMessage message = item as ChatsMessage;
        if (message.kind == ChatsMessageKind.speechToText) {
          return _ChatsIncomingBubble(
            message: message,
            isEnhancedTextOpen: _openEnhancedMessageIds.contains(message.id),
            onEnhance: () => _enhanceIncomingMessage(message),
            isEnhancing: _enhancingMessageIds.contains(message.id),
            onToggleEnhancedText: () => setState(() {
              if (!_openEnhancedMessageIds.remove(message.id)) {
                _openEnhancedMessageIds.add(message.id);
              }
            }),
          );
        }
        return _ChatsOutgoingVoiceBubble(
          message: message,
          isPlaying: _playingMessageId == message.id,
          playingWordIndex: _playingWordIndex,
          onTogglePlayback: () => _playMessage(message),
        );
      },
    );
  }
}

// ---------------------------------------------------------------------------
// Header
// ---------------------------------------------------------------------------

/// Back chevron, editable title, save button, divider.
class _ChatsConversationHeader extends StatelessWidget {
  const _ChatsConversationHeader({
    required this.title,
    required this.isEditingTitle,
    required this.titleController,
    required this.isSaved,
    required this.onBack,
    required this.onStartEditingTitle,
    required this.onSaveTitle,
    required this.onToggleSaved,
  });

  final String title;
  final bool isEditingTitle;
  final TextEditingController titleController;
  final bool isSaved;
  final VoidCallback onBack;
  final VoidCallback onStartEditingTitle;
  final VoidCallback onSaveTitle;
  final VoidCallback onToggleSaved;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 8, 16, 0),
      child: Column(
        children: <Widget>[
          Row(
            children: <Widget>[
              IconButton(
                key: Key('chats_conversation_back_button'),
                tooltip: 'رجوع إلى المحادثات',
                onPressed: onBack,
                // Mirrors in RTL, so it points right (">") like the design.
                icon: Icon(
                  Icons.arrow_back_ios_new_rounded,
                  size: HesakSizes.iconNavTab,
                  color: HesakColors.textPrimary,
                ),
              ),
              Expanded(
                child: isEditingTitle
                    ? _ChatsTitleEditor(
                    controller: titleController,
                    currentTitle: title,
                    onSave: onSaveTitle)
                    : _ChatsTitleButton(
                    title: title, onPressed: onStartEditingTitle),
              ),
              _ChatsCircleIconButton(
                key: Key('chats_conversation_save_button'),
                tooltip: isSaved ? 'إلغاء حفظ المحادثة' : 'حفظ المحادثة',
                icon: isSaved
                    ? Icons.bookmark_rounded
                    : Icons.bookmark_add_outlined,
                iconColor:
                isSaved ? HesakColors.primaryMuted : HesakColors.primary,
                background:
                isSaved ? HesakColors.primaryLight : HesakColors.surface,
                onPressed: onToggleSaved,
              ),
            ],
          ),
          SizedBox(height: 10),
          _ChatsFadingDivider(),
        ],
      ),
    );
  }
}

/// Title + small pencil. Tap to rename at any time.
class _ChatsTitleButton extends StatelessWidget {
  const _ChatsTitleButton({required this.title, required this.onPressed});

  final String title;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: 'اسم المحادثة: $title. اضغط لتعديله',
      child: InkWell(
        key: Key('chats_conversation_title'),
        onTap: onPressed,
        borderRadius: BorderRadius.circular(14),
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: 44),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Flexible(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: HesakTextStyles.greeting,
                ),
              ),
              SizedBox(width: 6),
              Icon(Icons.edit_outlined,
                  size: HesakSizes.iconInChip, color: HesakColors.textSecondary),
            ],
          ),
        ),
      ),
    );
  }
}

/// Inline text field + ✓ shown while renaming.
/// ✓ is grey until the name really changes (back to the old name = grey).
class _ChatsTitleEditor extends StatelessWidget {
  const _ChatsTitleEditor({
    required this.controller,
    required this.currentTitle,
    required this.onSave,
  });

  final TextEditingController controller;
  final String currentTitle;
  final VoidCallback onSave;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 44,
      padding: EdgeInsetsDirectional.fromSTEB(12, 0, 4, 0),
      decoration: BoxDecoration(
        color: HesakColors.surface,
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: HesakColors.primaryMuted, width: 1.5),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: TextField(
              key: Key('chats_conversation_title_input'),
              controller: controller,
              autofocus: true,
              textInputAction: TextInputAction.done,
              onSubmitted: (_) => onSave(),
              style: HesakTextStyles.cardTitle
                  .copyWith(color: HesakColors.primaryDark),
              decoration: InputDecoration(
                isCollapsed: true,
                border: InputBorder.none,
              ),
            ),
          ),
          // Rebuilds on every letter to turn ✓ purple / grey.
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: controller,
            builder: (context, value, _) {
              final String typed = value.text.trim();
              final bool hasChanged =
                  typed.isNotEmpty && typed != currentTitle.trim();
              return Semantics(
                button: true,
                enabled: hasChanged,
                label: 'حفظ الاسم',
                child: GestureDetector(
                  key: Key('chats_conversation_title_save'),
                  onTap: onSave, // Nothing changed -> just closes the field
                  child: AnimatedContainer(
                    duration: Duration(milliseconds: 150),
                    width: 36,
                    height: 36,
                    decoration: BoxDecoration(
                      color: hasChanged
                          ? HesakColors.primary
                          : HesakColors.modeUnselectedFill,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(Icons.check_rounded,
                        size: HesakSizes.iconInChip + 1,
                        color: hasChanged
                            ? HesakColors.onPrimary
                            : HesakColors.iconInactive),
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }
}

/// 44px round button with a border (save button in the header).
class _ChatsCircleIconButton extends StatelessWidget {
  const _ChatsCircleIconButton({
    super.key,
    required this.tooltip,
    required this.icon,
    required this.iconColor,
    required this.background,
    required this.onPressed,
  });

  final String tooltip;
  final IconData icon;
  final Color iconColor;
  final Color background;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: tooltip,
      child: Material(
        color: background,
        shape: CircleBorder(
            side: BorderSide(color: HesakColors.surfaceBorder)),
        child: InkWell(
          customBorder: CircleBorder(),
          onTap: onPressed,
          child: SizedBox(
            width: 44,
            height: 44,
            child: Icon(icon, size: HesakSizes.iconInChip + 4, color: iconColor),
          ),
        ),
      ),
    );
  }
}

/// Same fading divider as HesakPageHeader (lavenderAccent, 1px).
class _ChatsFadingDivider extends StatelessWidget {
  const _ChatsFadingDivider();

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 1,
      margin: EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: <Color>[
            HesakColors.lavenderAccent.withValues(alpha: 0),
            HesakColors.lavenderAccent,
            HesakColors.lavenderAccent.withValues(alpha: 0),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Start card (only for a brand-new conversation, only once)
// ---------------------------------------------------------------------------

/// The big card in the middle of a new conversation (starts listening).
class _ChatsStartListeningCard extends StatelessWidget {
  const _ChatsStartListeningCard({required this.onStart});

  final VoidCallback onStart;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: Key('chats_start_card'),
      width: 300, // comfortable reading width on phones
      padding: EdgeInsets.fromLTRB(20, 22, 20, 20),
      decoration: BoxDecoration(
        color: HesakColors.surface,
        border: Border.all(color: HesakColors.surfaceBorder),
        borderRadius: BorderRadius.circular(HesakSizes.radiusCard),
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: HesakColors.primary.withValues(alpha: 0.06),
            blurRadius: 16,
            offset: Offset(0, 4),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Container(
            width: 56,
            height: 56,
            decoration: BoxDecoration(
              color: HesakColors.primaryLight,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Icon(Icons.mic_none_rounded,
                size: HesakSizes.iconInBox + 5, color: HesakColors.primary),
          ),
          SizedBox(height: 12),
          Text('محادثة جديدة', style: HesakTextStyles.cardTitle),
          SizedBox(height: 6),
          Text(
            'سيظهر الكلام من حولك هنا نصًا، وسيتحوّل ما تكتبه إلى صوت',
            textAlign: TextAlign.center,
            style: HesakTextStyles.body.copyWith(height: 1.7),
          ),
          SizedBox(height: 16),
          SizedBox(
            width: double.infinity,
            height: 50,
            child: TextButton.icon(
              key: Key('chats_start_listening_button'),
              onPressed: onStart,
              style: TextButton.styleFrom(
                backgroundColor: HesakColors.primary,
                foregroundColor: HesakColors.onPrimary,
                shape: StadiumBorder(),
              ),
              icon: Icon(Icons.mic_none_rounded,
                  size: HesakSizes.iconInChip + 3),
              label: Text('بدء الاستماع',
                  style: HesakTextStyles.itemTitle
                      .copyWith(color: HesakColors.onPrimary)),
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Messages
// ---------------------------------------------------------------------------

/// "7 سبتمبر 2026" pill between lines.
class _ChatsDateSeparator extends StatelessWidget {
  const _ChatsDateSeparator({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: <Widget>[
        Expanded(child: Divider(color: HesakColors.listDivider)),
        Container(
          margin: EdgeInsets.symmetric(horizontal: 10),
          padding: EdgeInsets.symmetric(horizontal: 12, vertical: 4),
          decoration: BoxDecoration(
            color: HesakColors.surface,
            border: Border.all(color: HesakColors.surfaceBorder),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(label, style: HesakTextStyles.modeLabel),
        ),
        Expanded(child: Divider(color: HesakColors.listDivider)),
      ],
    );
  }
}

/// Heard speech turned into text. Always on the physical LEFT, with a tail
/// at the bottom-left. Nothing is written above the bubble.
/// "✦ توضيح النص" shows the clarified text; then only "إخفاء النص الموضح"
/// shows, and hiding brings "✦ توضيح النص" back.
class _ChatsIncomingBubble extends StatelessWidget {
  const _ChatsIncomingBubble({
    required this.message,
    required this.isEnhancedTextOpen,
    required this.onEnhance,
    required this.isEnhancing,
    required this.onToggleEnhancedText,
  });

  final ChatsMessage message;
  final bool isEnhancedTextOpen;
  final VoidCallback onEnhance;
  final bool isEnhancing; // Request running -> small loader, taps ignored
  final VoidCallback onToggleEnhancedText;

  @override
  Widget build(BuildContext context) {
    // The clarified box is on screen -> only "إخفاء النص الموضح" under it.
    final bool isShowingClarified =
        message.isEnhancementAccepted && isEnhancedTextOpen;

    // Physical left on purpose: the design fixes heard speech on the left
    // and the user's voice on the right, whatever the text direction.
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: EdgeInsets.only(left: 8),
        child: ConstrainedBox(
          constraints: BoxConstraints(minWidth: 230, maxWidth: 290),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              _ChatsBubbleWithTail(
                color: HesakColors.surface,
                isTailOnLeft: true,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    // The original text always stays on top.
                    Text(message.originalText, style: _chatsMessageTextStyle),
                    if (isShowingClarified) ...<Widget>[
                      SizedBox(height: 6),
                      _ChatsEnhancedTextBox(text: message.enhancedText ?? ''),
                    ],
                    SizedBox(height: 8),
                    Row(
                      children: <Widget>[
                        if (isShowingClarified)
                        // ---- "إخفاء النص الموضح" ----
                          TextButton(
                            key: Key('chats_toggle_enhanced_${message.id}'),
                            onPressed: onToggleEnhancedText,
                            style: TextButton.styleFrom(
                              foregroundColor: HesakColors.primary,
                              minimumSize: Size(0, 36),
                              padding:
                              EdgeInsets.symmetric(horizontal: 6),
                            ),
                            child: Text(
                              'إخفاء النص الموضح',
                              style: HesakTextStyles.chipLabel.copyWith(
                                  decoration: TextDecoration.underline),
                            ),
                          )
                        else
                        // ---- "✦ توضيح النص" (new, or saved one hidden) ----
                          _ChatsEnhanceChip(onPressed: onEnhance, isLoading: isEnhancing),
                        Spacer(),
                        Text(chatsFormatTime(message.sentAt),
                            style: HesakTextStyles.caption
                                .copyWith(color: HesakColors.textSecondary)),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Purple box "✦ النص الموضح" with the AI text, under the original.
class _ChatsEnhancedTextBox extends StatelessWidget {
  const _ChatsEnhancedTextBox({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: HesakColors.primaryLight,
        border: Border.all(color: HesakColors.primaryLightBorder),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(Icons.auto_awesome_rounded,
                  size: 12, color: HesakColors.primary),
              SizedBox(width: 4),
              Text('النص الموضح',
                  style: HesakTextStyles.caption.copyWith(
                      color: HesakColors.primary,
                      fontWeight: FontWeight.w700)),
            ],
          ),
          SizedBox(height: 2),
          Text(text, style: _chatsMessageTextStyle),
        ],
      ),
    );
  }
}

/// "✦ توضيح النص" chip inside the bubble.
class _ChatsEnhanceChip extends StatelessWidget {
  const _ChatsEnhanceChip({required this.onPressed, this.isLoading = false});

  final VoidCallback onPressed;
  final bool isLoading;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      child: InkWell(
        key: Key('chats_message_enhance_chip'),
        onTap: isLoading ? null : onPressed,
        borderRadius: BorderRadius.circular(HesakSizes.radiusChip),
        child: Container(
          height: 34,
          padding: EdgeInsets.symmetric(horizontal: 12),
          decoration: BoxDecoration(
            color: HesakColors.primaryLight,
            border: Border.all(color: HesakColors.primaryLightBorder),
            borderRadius: BorderRadius.circular(HesakSizes.radiusChip),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              isLoading
                  ? _ChatsSmallLoader(color: HesakColors.primary)
                  : Icon(Icons.auto_awesome_rounded,
                  size: HesakSizes.iconInChip - 2, color: HesakColors.primary),
              SizedBox(width: 6),
              Text('توضيح النص', style: HesakTextStyles.chipLabel),
            ],
          ),
        ),
      ),
    );
  }
}

/// The user's typed text turned into speech. Always on the physical RIGHT.
/// Player on top, text under it; words light up while spoken.
class _ChatsOutgoingVoiceBubble extends StatelessWidget {
  const _ChatsOutgoingVoiceBubble({
    required this.message,
    required this.isPlaying,
    required this.playingWordIndex,
    required this.onTogglePlayback,
  });

  final ChatsMessage message;
  final bool isPlaying;
  final int playingWordIndex;
  final VoidCallback onTogglePlayback;

  @override
  Widget build(BuildContext context) {
    final List<String> words = message.originalWords;
    final double progress =
    isPlaying ? (playingWordIndex + 1) / words.length : 1.0;

    return Align(
      alignment: Alignment.centerRight,
      child: Padding(
        padding: EdgeInsets.only(right: 8),
        child: SizedBox(
          width: 282, // fits the player comfortably on 360px phones
          child: _ChatsBubbleWithTail(
            color: HesakColors.primaryLight,
            isTailOnLeft: false,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                // Media controls keep left-to-right order.
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: Row(
                    children: <Widget>[
                      _ChatsPlayButton(
                        key: Key('chats_voice_play_${message.id}'),
                        isPlaying: isPlaying,
                        onPressed: onTogglePlayback,
                      ),
                      SizedBox(width: 10),
                      Expanded(
                        child: _ChatsVoiceWaveform(
                          seed: message.id.hashCode,
                          progress: progress,
                          isPlaying: isPlaying,
                        ),
                      ),
                      SizedBox(width: 10),
                      Text(
                        chatsFormatVoiceDuration(message.voiceDuration ??
                            chatsEstimateVoiceDuration(message.originalText)),
                        style: HesakTextStyles.modeLabel.copyWith(
                            color: HesakColors.primary,
                            fontWeight: FontWeight.w700),
                      ),
                    ],
                  ),
                ),
                SizedBox(height: 8),
                Container(height: 0.8, color: HesakColors.primaryLightBorder),
                SizedBox(height: 8),
                Semantics(
                  label: message.originalText,
                  excludeSemantics: true,
                  child: Wrap(
                    spacing: 4,
                    runSpacing: 2,
                    children: <Widget>[
                      for (int i = 0; i < words.length; i++)
                        _ChatsSpokenWord(
                          word: words[i],
                          state: !isPlaying
                              ? _ChatsWordState.idle
                              : i == playingWordIndex
                              ? _ChatsWordState.current
                              : i < playingWordIndex
                              ? _ChatsWordState.spoken
                              : _ChatsWordState.upcoming,
                        ),
                    ],
                  ),
                ),
                SizedBox(height: 6),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: <Widget>[
                    Text(chatsFormatTime(message.sentAt),
                        style: HesakTextStyles.caption
                            .copyWith(color: HesakColors.primaryMuted)),
                    SizedBox(width: 4),
                    Icon(Icons.done_all_rounded,
                        size: 16, color: HesakColors.primaryMuted),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Highlight state of one word while a voice message plays.
enum _ChatsWordState { idle, spoken, current, upcoming }

/// One word of a voice message, highlighted while it is spoken.
class _ChatsSpokenWord extends StatelessWidget {
  const _ChatsSpokenWord({required this.word, required this.state});

  final String word;
  final _ChatsWordState state;

  @override
  Widget build(BuildContext context) {
    final bool isCurrent = state == _ChatsWordState.current;
    return AnimatedContainer(
      duration: Duration(milliseconds: 150),
      padding: EdgeInsets.symmetric(horizontal: 3),
      decoration: BoxDecoration(
        color: isCurrent ? HesakColors.primary : Colors.transparent,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        word,
        style: _chatsMessageTextStyle.copyWith(
          color: switch (state) {
            _ChatsWordState.current => HesakColors.onPrimary,
            _ChatsWordState.upcoming => HesakColors.iconInactive,
            _ => HesakColors.textPrimary,
          },
          fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w400,
        ),
      ),
    );
  }
}

/// 40px round play / pause button.
class _ChatsPlayButton extends StatelessWidget {
  const _ChatsPlayButton({
    super.key,
    required this.isPlaying,
    required this.onPressed,
  });

  final bool isPlaying;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: isPlaying ? 'إيقاف مؤقت' : 'تشغيل الرسالة الصوتية',
      child: GestureDetector(
        onTap: onPressed,
        child: Container(
          width: 40,
          height: 40,
          decoration: BoxDecoration(
            color: HesakColors.primary,
            shape: BoxShape.circle,
            boxShadow: <BoxShadow>[
              BoxShadow(
                color: HesakColors.primary.withValues(alpha: 0.25),
                blurRadius: 10,
                offset: Offset(0, 4),
              ),
            ],
          ),
          child: Icon(
            isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
            size: HesakSizes.iconInBox,
            color: HesakColors.onPrimary,
          ),
        ),
      ),
    );
  }
}

/// Decorative waveform; the played part is darker.
/// TODO: draw the real amplitude of the generated audio.
class _ChatsVoiceWaveform extends StatelessWidget {
  const _ChatsVoiceWaveform({
    required this.seed,
    required this.progress,
    required this.isPlaying,
  });

  final int seed;
  final double progress;
  final bool isPlaying;

  static const int _barCount = 30;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 32,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: List<Widget>.generate(_barCount, (i) {
          final double height =
              7 + (math.sin((seed % 97 + 1) * 12.9898 + i * 1.7).abs() * 22);
          final bool isPlayed = !isPlaying || i < (_barCount * progress).round();
          return Container(
            width: 3,
            height: height,
            decoration: BoxDecoration(
              color: isPlaying
                  ? (isPlayed ? HesakColors.primary : HesakColors.lavenderAccent)
                  : HesakColors.primaryMuted,
              borderRadius: BorderRadius.circular(2),
            ),
          );
        }),
      ),
    );
  }
}

/// Bubble body with a stretched tail at the bottom corner.
class _ChatsBubbleWithTail extends StatelessWidget {
  const _ChatsBubbleWithTail({
    required this.color,
    required this.isTailOnLeft,
    required this.child,
  });

  final Color color;
  final bool isTailOnLeft;
  final Widget child;

  static const double _tailWidth = 12;
  static const double _tailHeight = 18;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: HesakColors.primary.withValues(alpha: 0.10),
            blurRadius: 6,
            offset: Offset(0, 2),
          ),
        ],
        borderRadius: BorderRadius.circular(18),
      ),
      child: Stack(
        clipBehavior: Clip.none,
        children: <Widget>[
          Container(
            padding: EdgeInsets.fromLTRB(14, 10, 14, 10),
            decoration: BoxDecoration(
              color: color,
              borderRadius: BorderRadius.only(
                topLeft: Radius.circular(18),
                topRight: Radius.circular(18),
                bottomLeft: Radius.circular(isTailOnLeft ? 4 : 18),
                bottomRight: Radius.circular(isTailOnLeft ? 18 : 4),
              ),
            ),
            child: child,
          ),
          Positioned(
            bottom: 0,
            left: isTailOnLeft ? -7 : null,
            right: isTailOnLeft ? null : -7,
            child: CustomPaint(
              size: Size(_tailWidth, _tailHeight),
              painter: _ChatsBubbleTailPainter(
                  color: color, isTailOnLeft: isTailOnLeft),
            ),
          ),
        ],
      ),
    );
  }
}

/// Draws the curved tail that stretches out of the bubble corner.
class _ChatsBubbleTailPainter extends CustomPainter {
  const _ChatsBubbleTailPainter({
    required this.color,
    required this.isTailOnLeft,
  });

  final Color color;
  final bool isTailOnLeft;

  @override
  void paint(Canvas canvas, Size size) {
    final double w = size.width;
    final double h = size.height;
    // Drawn for the left side, then mirrored for the right side.
    final Path path = Path()
      ..moveTo(w, 0)
      ..lineTo(w, h)
      ..lineTo(w * 0.13, h)
      ..cubicTo(w * 0.04, h, 0, h * 0.94, w * 0.08, h * 0.89)
      ..cubicTo(w * 0.5, h * 0.61, w * 0.87, h * 0.33, w, 0)
      ..close();
    if (!isTailOnLeft) {
      canvas.translate(w, 0);
      canvas.scale(-1, 1);
    }
    canvas.drawPath(path, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_ChatsBubbleTailPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.isTailOnLeft != isTailOnLeft;
}

// ---------------------------------------------------------------------------
// Scroll helpers
// ---------------------------------------------------------------------------

/// Slim bar on the left edge showing where you are in the conversation.
class _ChatsScrollIndicator extends StatelessWidget {
  const _ChatsScrollIndicator({
    required this.progress,
    required this.visibleFraction,
  });

  final double progress;
  final double visibleFraction;

  @override
  Widget build(BuildContext context) {
    return Positioned(
      left: 6,
      top: 10,
      bottom: 10,
      width: 4,
      child: ExcludeSemantics(
        child: LayoutBuilder(
          builder: (_, constraints) {
            final double trackHeight = constraints.maxHeight;
            final double thumbHeight =
            math.max(44.0, trackHeight * visibleFraction);
            return Stack(
              children: <Widget>[
                Container(
                  decoration: BoxDecoration(
                    color: HesakColors.listDivider,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                Positioned(
                  top: (trackHeight - thumbHeight) * progress,
                  left: 0,
                  right: 0,
                  height: thumbHeight,
                  child: Container(
                    decoration: BoxDecoration(
                      color: HesakColors.primaryMuted,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// ↓ button that appears when the user scrolls up.
class _ChatsJumpToEndButton extends StatelessWidget {
  const _ChatsJumpToEndButton({required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: 'الانتقال إلى آخر المحادثة',
      child: GestureDetector(
        key: Key('chats_jump_to_end_button'),
        onTap: onPressed,
        child: Container(
          width: 48,
          height: 48,
          decoration: BoxDecoration(
            color: HesakColors.surface,
            shape: BoxShape.circle,
            border: Border.all(color: HesakColors.primaryLightBorder),
            boxShadow: <BoxShadow>[
              BoxShadow(
                color: HesakColors.primaryDark.withValues(alpha: 0.16),
                blurRadius: 20,
                offset: Offset(0, 8),
              ),
            ],
          ),
          child: Icon(Icons.arrow_downward_rounded,
              size: HesakSizes.iconInBox, color: HesakColors.primary),
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Composer
// ---------------------------------------------------------------------------

/// Bottom bar: text field + ✦, and the mic (empty) or send (has text).
/// While listening the whole bar becomes the listening bar.
class _ChatsComposerBar extends StatelessWidget {
  const _ChatsComposerBar({
    required this.controller,
    required this.isListening,
    required this.hasText,
    required this.listeningBars,
    required this.onEnhance,
    required this.isEnhancing,
    required this.isSending,
    required this.onSend,
    required this.onToggleListening,
    required this.isMicAvailable,
  });

  final TextEditingController controller;
  final bool isListening;
  final bool isMicAvailable; // false = the listen button (الرئيسية) is off -> faded mic
  final bool hasText;
  final Animation<double> listeningBars;
  final VoidCallback onEnhance;
  final bool isEnhancing; // ✦ request running
  final bool isSending; // Text -> speech request running
  final VoidCallback onSend;
  final VoidCallback onToggleListening;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.fromLTRB(16, 10, 16, 10),
      decoration: BoxDecoration(
        color: HesakColors.chatsConversationBackground,
        border: Border(top: BorderSide(color: HesakColors.surfaceBorder)),
      ),
      child: isListening
          ? _ChatsListeningBar(
          bars: listeningBars, onStop: onToggleListening)
          : Row(
        children: <Widget>[
          Expanded(
            child: _ChatsComposerField(
              controller: controller,
              hasText: hasText,
              onEnhance: onEnhance,
              isEnhancing: isEnhancing,
            ),
          ),
          SizedBox(width: 10),
          hasText || isSending
              ? _ChatsSendButton(onPressed: onSend, isLoading: isSending)
              : _ChatsListenButton(onPressed: onToggleListening, isAvailable: isMicAvailable),
        ],
      ),
    );
  }
}

/// Small round loader used inside buttons while a request runs.
class _ChatsSmallLoader extends StatelessWidget {
  const _ChatsSmallLoader({required this.color, this.size = 16});

  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CircularProgressIndicator(strokeWidth: 2, color: color),
    );
  }
}

/// "اكتب نصًا ليتحوّل إلى صوت…" + the ✦ enhance button inside.
class _ChatsComposerField extends StatelessWidget {
  const _ChatsComposerField({
    required this.controller,
    required this.hasText,
    required this.onEnhance,
    required this.isEnhancing,
  });

  final TextEditingController controller;
  final bool hasText;
  final VoidCallback onEnhance;
  final bool isEnhancing;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 52,
      padding: EdgeInsetsDirectional.fromSTEB(16, 0, 6, 0),
      decoration: BoxDecoration(
        color: HesakColors.surface,
        border: Border.all(color: HesakColors.surfaceBorder),
        borderRadius: BorderRadius.circular(26),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: TextField(
              key: Key('chats_message_input'),
              controller: controller,
              textInputAction: TextInputAction.newline,
              minLines: 1,
              maxLines: 3,
              style: HesakTextStyles.itemTitle
                  .copyWith(fontWeight: FontWeight.w400),
              decoration: InputDecoration(
                isCollapsed: true,
                border: InputBorder.none,
                hintText: 'اكتب نصًا ليتحوّل إلى صوت…',
                hintStyle: HesakTextStyles.itemTitle.copyWith(
                  fontWeight: FontWeight.w400,
                  color: HesakColors.textSecondary,
                ),
              ),
            ),
          ),
          // Faded when there is no text; tapping it then opens the
          // "لا يوجد نص لتحسينه" window (see _enhanceComposerText).
          Semantics(
            button: true,
            label: hasText
                ? 'تحسين النص المكتوب بالذكاء الاصطناعي'
                : 'تحسين النص، اكتب نصًا أولًا',
            child: GestureDetector(
              key: Key('chats_ai_enhance_button'),
              onTap: isEnhancing ? null : onEnhance,
              child: AnimatedOpacity(
                duration: Duration(milliseconds: 150),
                opacity: hasText ? 1.0 : 0.45,
                child: AnimatedContainer(
                  duration: Duration(milliseconds: 150),
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color:
                    hasText ? HesakColors.primary : HesakColors.primaryLight,
                    shape: BoxShape.circle,
                    border: Border.all(color: HesakColors.primaryLightBorder),
                  ),
                  child: isEnhancing
                      ? Center(
                      child: _ChatsSmallLoader(color: HesakColors.onPrimary))
                      : Icon(
                    Icons.auto_awesome_rounded,
                    size: HesakSizes.iconInChip + 3,
                    color: hasText
                        ? HesakColors.onPrimary
                        : HesakColors.primary,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Empty field: round purple mic button (no label; the screen-reader
/// label explains it).
/// [isAvailable] false = the listen button (الرئيسية) is off: the mic looks
/// faded, exactly like the ✦ button when there's no text (light lavender,
/// purple icon, 45%). A tap still works: it shows the shared window
/// "يجب تشغيل زر الاستماع أولًا" (from _toggleListening).
class _ChatsListenButton extends StatelessWidget {
  const _ChatsListenButton({required this.onPressed, required this.isAvailable});

  final VoidCallback onPressed;
  final bool isAvailable;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: isAvailable
          ? 'استماع: تحويل الكلام من حولك إلى نص'
          : 'استماع غير متاح: شغّل زر الاستماع في الرئيسية أولًا',
      child: GestureDetector(
        key: Key('chats_listen_button'),
        onTap: onPressed,
        child: AnimatedOpacity(
          duration: Duration(milliseconds: 150),
          opacity: isAvailable ? 1.0 : 0.45, // Same as the faded ✦
          child: AnimatedContainer(
            duration: Duration(milliseconds: 150),
            width: 52, // same size as the send button it turns into
            height: 52,
            decoration: isAvailable
                ? BoxDecoration(
              gradient: _chatsPrimaryGradient,
              shape: BoxShape.circle,
              boxShadow: <BoxShadow>[
                BoxShadow(
                  color: HesakColors.primary.withValues(alpha: 0.28),
                  blurRadius: 18,
                  offset: Offset(0, 8),
                ),
              ],
            )
                : BoxDecoration(
              // Same colors as the faded ✦ button.
              color: HesakColors.primaryLight,
              shape: BoxShape.circle,
              border: Border.all(color: HesakColors.primaryLightBorder),
            ),
            child: Icon(
              Icons.mic_none_rounded,
              size: HesakSizes.iconInBox + 1,
              color: isAvailable ? HesakColors.onPrimary : HesakColors.primary,
            ),
          ),
        ),
      ),
    );
  }
}

/// Has text: round send button.
class _ChatsSendButton extends StatelessWidget {
  const _ChatsSendButton({required this.onPressed, this.isLoading = false});

  final VoidCallback onPressed;
  final bool isLoading; // Request running -> loader, taps ignored

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: 'إرسال وتحويل النص إلى صوت',
      child: GestureDetector(
        key: Key('chats_send_button'),
        onTap: isLoading ? null : onPressed,
        child: Container(
          width: 52,
          height: 52,
          decoration: BoxDecoration(
            gradient: _chatsPrimaryGradient,
            shape: BoxShape.circle,
            boxShadow: <BoxShadow>[
              BoxShadow(
                color: HesakColors.primary.withValues(alpha: 0.28),
                blurRadius: 18,
                offset: Offset(0, 8),
              ),
            ],
          ),
          // send_rounded mirrors in RTL so it points the reading way.
          child: isLoading
              ? Center(
              child: _ChatsSmallLoader(color: HesakColors.onPrimary, size: 20))
              : Icon(Icons.send_rounded,
              size: HesakSizes.iconInChip + 5, color: HesakColors.onPrimary),
        ),
      ),
    );
  }
}

/// Whole-width bar while listening: stop button, moving bars, "يستمع…".
class _ChatsListeningBar extends StatelessWidget {
  const _ChatsListeningBar({required this.bars, required this.onStop});

  final Animation<double> bars;
  final VoidCallback onStop;

  static const int _barCount = 22;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: Key('chats_listening_bar'),
      height: 52,
      padding: EdgeInsets.fromLTRB(6, 0, 16, 0),
      decoration: BoxDecoration(
        gradient: _chatsPrimaryGradient,
        borderRadius: BorderRadius.circular(26),
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: HesakColors.primary.withValues(alpha: 0.28),
            blurRadius: 18,
            offset: Offset(0, 8),
          ),
        ],
      ),
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Row(
          children: <Widget>[
            Semantics(
              button: true,
              label: 'إيقاف الاستماع',
              child: GestureDetector(
                key: Key('chats_listening_stop_button'),
                onTap: onStop,
                child: Container(
                  width: 40,
                  height: 40,
                  decoration: BoxDecoration(
                    color: HesakColors.onPrimary,
                    shape: BoxShape.circle,
                  ),
                  alignment: Alignment.center,
                  child: Container(
                    width: 13,
                    height: 13,
                    decoration: BoxDecoration(
                      color: HesakColors.primary,
                      borderRadius: BorderRadius.circular(3),
                    ),
                  ),
                ),
              ),
            ),
            SizedBox(width: 12),
            Expanded(
              child: ExcludeSemantics(
                child: AnimatedBuilder(
                  animation: bars,
                  builder: (_, __) {
                    final double t = bars.value * 2 * math.pi;
                    return Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: List<Widget>.generate(_barCount, (i) {
                        final double height = 5 +
                            (math.sin(t + i * 0.9) * math.cos(i * 0.35))
                                .abs() *
                                22;
                        return Container(
                          width: 3,
                          height: height,
                          margin: EdgeInsets.symmetric(horizontal: 1.5),
                          decoration: BoxDecoration(
                            color: HesakColors.onPrimary.withValues(alpha: 0.9),
                            borderRadius: BorderRadius.circular(2),
                          ),
                        );
                      }),
                    );
                  },
                ),
              ),
            ),
            SizedBox(width: 12),
            Text('يستمع…',
                style: HesakTextStyles.itemTitle
                    .copyWith(color: HesakColors.onPrimary)),
          ],
        ),
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Sheets & dialogs
// ---------------------------------------------------------------------------

/// Bottom sheet: original on top, enhanced under it,
/// "قبول النص المحسّن" / "إبقاء النص الأصلي". ✕ = keep original.
class _ChatsEnhancementSheet extends StatelessWidget {
  const _ChatsEnhancementSheet({
    required this.originalText,
    required this.enhancedText,
    required this.sourceLabel,
  });

  final String originalText;
  final String enhancedText;
  final String sourceLabel;

  @override
  Widget build(BuildContext context) {
    void closeWith(_ChatsEnhancementChoice choice) =>
        Navigator.of(context).pop(choice);

    return Container(
      key: Key('chats_enhance_sheet'),
      padding: EdgeInsets.fromLTRB(
          20, 10, 20, 24 + MediaQuery.of(context).padding.bottom),
      decoration: BoxDecoration(
        color: HesakColors.surface,
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: HesakColors.primaryDark.withValues(alpha: 0.12),
            blurRadius: 30,
            offset: Offset(0, -10),
          ),
        ],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Center(
            child: Container(
              width: 40,
              height: 5,
              decoration: BoxDecoration(
                color: HesakColors.primaryLightBorder,
                borderRadius: BorderRadius.circular(3),
              ),
            ),
          ),
          SizedBox(height: 14),
          Row(
            children: <Widget>[
              Icon(Icons.auto_awesome_rounded,
                  size: HesakSizes.iconInChip + 3,
                  color: HesakColors.primaryMuted),
              SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text('تحسين النص', style: HesakTextStyles.cardTitle),
                    Text(sourceLabel,
                        style: HesakTextStyles.caption
                            .copyWith(color: HesakColors.textSecondary)),
                  ],
                ),
              ),
              IconButton(
                key: Key('chats_enhance_close'),
                tooltip: 'إغلاق',
                onPressed: () => closeWith(_ChatsEnhancementChoice.keepOriginal),
                icon: Icon(Icons.close_rounded,
                    size: HesakSizes.iconInChip + 3,
                    color: HesakColors.iconInactive),
              ),
            ],
          ),
          SizedBox(height: 14),
          _ChatsSheetTextBlock(
            label: 'النص الأصلي',
            text: originalText,
            isEnhanced: false,
          ),
          SizedBox(height: 14),
          _ChatsSheetTextBlock(
            label: 'النص المحسّن',
            text: enhancedText,
            isEnhanced: true,
          ),
          SizedBox(height: 14),
          SizedBox(
            height: 52,
            child: TextButton(
              key: Key('chats_enhance_accept'),
              onPressed: () => closeWith(_ChatsEnhancementChoice.accept),
              style: TextButton.styleFrom(
                backgroundColor: HesakColors.primaryMuted,
                foregroundColor: HesakColors.onPrimary,
                shape: StadiumBorder(),
              ),
              child: Text('قبول النص المحسّن',
                  style: HesakTextStyles.itemTitle
                      .copyWith(color: HesakColors.onPrimary)),
            ),
          ),
          SizedBox(
            height: 44,
            child: TextButton(
              key: Key('chats_enhance_keep_original'),
              onPressed: () => closeWith(_ChatsEnhancementChoice.keepOriginal),
              style: TextButton.styleFrom(
                foregroundColor: HesakColors.primary,
                shape: StadiumBorder(),
              ),
              child: Text('إبقاء النص الأصلي',
                  style: HesakTextStyles.itemTitle
                      .copyWith(color: HesakColors.primary)),
            ),
          ),
        ],
      ),
    );
  }
}

/// Soft block in the enhancement sheet (grey = original, purple = enhanced).
class _ChatsSheetTextBlock extends StatelessWidget {
  const _ChatsSheetTextBlock({
    required this.label,
    required this.text,
    required this.isEnhanced,
  });

  final String label;
  final String text;
  final bool isEnhanced;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: isEnhanced
            ? HesakColors.primaryLight.withValues(alpha: 0.6)
            : HesakColors.background,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              if (isEnhanced) ...<Widget>[
                Icon(Icons.auto_awesome_rounded,
                    size: 12, color: HesakColors.primaryMuted),
                SizedBox(width: 4),
              ],
              Text(
                label,
                style: HesakTextStyles.caption.copyWith(
                  color: isEnhanced
                      ? HesakColors.primaryMuted
                      : HesakColors.iconInactive,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
          SizedBox(height: 2),
          Text(
            text,
            style: _chatsMessageTextStyle.copyWith(
              color: isEnhanced
                  ? HesakColors.textPrimary
                  : HesakColors.textSecondary,
              fontWeight: isEnhanced ? FontWeight.w500 : FontWeight.w400,
            ),
          ),
        ],
      ),
    );
  }
}

// ---------------------------------------------------------------------------
// Live words (the sentence still being spoken)
// ---------------------------------------------------------------------------

/// Marks the place of the live bubble in the messages list.
const Object _liveWordsMarker = Object();

/// The sentence someone is saying RIGHT NOW, growing word by word.
/// It becomes a normal message when the sentence ends.
class _ChatsLiveBubble extends StatelessWidget {
  const _ChatsLiveBubble({required this.confirmed, required this.pending});

  final String confirmed; // heard the same twice — will not change
  final String pending; // last guesses — may still change ('' = hidden)

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.centerLeft,
      child: Padding(
        padding: EdgeInsets.only(left: 8),
        child: ConstrainedBox(
          constraints: BoxConstraints(minWidth: 120, maxWidth: 290),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
            
            
              _ChatsBubbleWithTail(
                color: HesakColors.surface,
                isTailOnLeft: true,
                child: Text.rich(
                  TextSpan(children: <InlineSpan>[
                    TextSpan(text: confirmed, style: _chatsMessageTextStyle),
                    if (pending.isNotEmpty)
                      TextSpan(
                        text: confirmed.isEmpty ? pending : ' $pending',
                        style: _chatsMessageTextStyle, // shown at once, same look as the rest
                      ),
                    TextSpan(
                      text: ' ▍',
                      style: _chatsMessageTextStyle
                          .copyWith(color: HesakColors.primaryMuted),
                    ),
                  ]),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}