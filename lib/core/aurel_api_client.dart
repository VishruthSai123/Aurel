import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

class AurelApiException implements Exception {
  AurelApiException(this.message, {this.code, this.usage});
  final String message;
  final String? code;
  final Map<String, dynamic>? usage;

  @override
  String toString() => message;
}

class AurelUsage {
  const AurelUsage({
    required this.plan,
    required this.voiceSecondsUsed,
    required this.voiceLimitSeconds,
    required this.textMessagesUsed,
    required this.textLimit,
    required this.transcriptionSecondsUsed,
    required this.transcriptionLimitSeconds,
    required this.periodStart,
    required this.periodEnd,
    required this.canStartVoice,
    this.activeVoiceSessionId,
    this.planExpiresAt,
  });

  final String plan;
  final int voiceSecondsUsed;
  final int voiceLimitSeconds;
  final int textMessagesUsed;
  final int textLimit;
  final int transcriptionSecondsUsed;
  final int transcriptionLimitSeconds;
  final DateTime periodStart;
  final DateTime periodEnd;
  final bool canStartVoice;
  final String? activeVoiceSessionId;
  final DateTime? planExpiresAt;

  int get voiceRemainingSeconds =>
      (voiceLimitSeconds - voiceSecondsUsed).clamp(0, 100000000);
  int get textRemaining => (textLimit - textMessagesUsed).clamp(0, 1000000);
  int get transcriptionRemainingSeconds =>
      (transcriptionLimitSeconds - transcriptionSecondsUsed).clamp(
        0,
        100000000,
      );

  factory AurelUsage.fromJson(Map<String, dynamic> json) => AurelUsage(
    plan: json['plan']?.toString() ?? 'free',
    voiceSecondsUsed: (json['voice_seconds_used'] as num?)?.toInt() ?? 0,
    voiceLimitSeconds: (json['voice_limit_seconds'] as num?)?.toInt() ?? 1800,
    textMessagesUsed: (json['text_messages_used'] as num?)?.toInt() ?? 0,
    textLimit: (json['text_limit'] as num?)?.toInt() ?? 50,
    transcriptionSecondsUsed:
        (json['transcription_seconds_used'] as num?)?.toInt() ?? 0,
    transcriptionLimitSeconds:
        (json['transcription_limit_seconds'] as num?)?.toInt() ?? 600,
    periodStart:
        DateTime.tryParse(json['period_start']?.toString() ?? '') ??
        DateTime.now(),
    periodEnd:
        DateTime.tryParse(json['period_end']?.toString() ?? '') ??
        DateTime.now(),
    canStartVoice: json['can_start_voice'] == true,
    activeVoiceSessionId: json['active_voice_session_id']?.toString(),
    planExpiresAt: DateTime.tryParse(json['plan_expires_at']?.toString() ?? ''),
  );

  Map<String, dynamic> toJson() => {
    'plan': plan,
    'voice_seconds_used': voiceSecondsUsed,
    'voice_limit_seconds': voiceLimitSeconds,
    'text_messages_used': textMessagesUsed,
    'text_limit': textLimit,
    'transcription_seconds_used': transcriptionSecondsUsed,
    'transcription_limit_seconds': transcriptionLimitSeconds,
    'period_start': periodStart.toIso8601String(),
    'period_end': periodEnd.toIso8601String(),
    'can_start_voice': canStartVoice,
    'active_voice_session_id': activeVoiceSessionId,
    'plan_expires_at': planExpiresAt?.toIso8601String(),
  };
}

class AuthSession {
  const AuthSession({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresIn,
    required this.userId,
    required this.email,
    required this.displayName,
    required this.confirmationRequired,
  });

  final String accessToken;
  final String refreshToken;
  final int expiresIn;
  final String userId;
  final String email;
  final String displayName;
  final bool confirmationRequired;

  factory AuthSession.fromJson(Map<String, dynamic> json) {
    final user = json['user'] is Map
        ? Map<String, dynamic>.from(json['user'] as Map)
        : const <String, dynamic>{};
    return AuthSession(
      accessToken: json['access_token']?.toString() ?? '',
      refreshToken: json['refresh_token']?.toString() ?? '',
      expiresIn: (json['expires_in'] as num?)?.toInt() ?? 3600,
      userId: user['id']?.toString() ?? '',
      email: user['email']?.toString() ?? '',
      displayName: user['display_name']?.toString() ?? '',
      confirmationRequired: json['confirmation_required'] == true,
    );
  }
}

class VoiceToken {
  const VoiceToken({
    required this.url,
    required this.token,
    required this.room,
    required this.sessionId,
    required this.identity,
    required this.expiresIn,
    this.language = 'en-IN',
    this.usage,
  });

  final String url;
  final String token;
  final String room;
  final String sessionId;
  final String identity;
  final String language;
  final int expiresIn;
  final AurelUsage? usage;
}

class AurelTranslationSession {
  const AurelTranslationSession({
    required this.url,
    required this.token,
    required this.room,
    required this.identity,
    required this.sessionId,
    required this.code,
    required this.mode,
    required this.status,
    required this.role,
    required this.myLanguage,
    required this.peerLanguage,
    required this.expiresIn,
    required this.maxSegments,
    this.expiresAt,
    this.usage,
  });

  final String url;
  final String token;
  final String room;
  final String identity;
  final String sessionId;
  final String code;
  final String mode;
  final String status;
  final String role;
  final String myLanguage;
  final String? peerLanguage;
  final int expiresIn;
  final int maxSegments;
  final DateTime? expiresAt;
  final AurelUsage? usage;

  factory AurelTranslationSession.fromJson(Map<String, dynamic> json) {
    final url = json['url']?.toString() ?? '';
    final token = json['token']?.toString() ?? '';
    final room = json['room']?.toString() ?? '';
    final sessionId = json['session_id']?.toString() ?? '';
    if (url.isEmpty || token.isEmpty || room.isEmpty || sessionId.isEmpty) {
      throw AurelApiException(
        'The interpreter backend returned an incomplete session.',
      );
    }
    return AurelTranslationSession(
      url: url,
      token: token,
      room: room,
      identity: json['identity']?.toString() ?? '',
      sessionId: sessionId,
      code: json['code']?.toString() ?? '',
      mode: json['mode']?.toString() ?? 'solo',
      status: json['status']?.toString() ?? 'active',
      role: json['role']?.toString() ?? 'solo',
      myLanguage: json['my_language']?.toString() ?? 'en-IN',
      peerLanguage: json['peer_language']?.toString(),
      expiresIn: (json['expires_in'] as num?)?.toInt() ?? 900,
      maxSegments: (json['max_segments'] as num?)?.toInt() ?? 0,
      expiresAt: DateTime.tryParse(json['expires_at']?.toString() ?? ''),
      usage: json['usage'] is Map
          ? AurelUsage.fromJson(Map<String, dynamic>.from(json['usage'] as Map))
          : null,
    );
  }
}

class ChatReply {
  const ChatReply({required this.reply, this.usage});
  final String reply;
  final AurelUsage? usage;
}

class TranslationReply {
  const TranslationReply({required this.translation, this.usage});
  final String translation;
  final AurelUsage? usage;
}

class SummaryReply {
  const SummaryReply({
    required this.summary,
    required this.keyPoints,
    required this.actionItems,
    this.usage,
  });
  final String summary;
  final List<String> keyPoints;
  final List<String> actionItems;
  final AurelUsage? usage;
}

class BriefingReply {
  const BriefingReply({required this.script, this.usage});
  final String script;
  final AurelUsage? usage;
}

class TtsReply {
  const TtsReply({required this.audio, required this.mimeType, this.usage});
  final Uint8List audio;
  final String mimeType;
  final AurelUsage? usage;
}

class TranscriptionReply {
  const TranscriptionReply({
    required this.transcript,
    required this.durationSeconds,
    this.usage,
  });
  final String transcript;
  final int durationSeconds;
  final AurelUsage? usage;
}

class AurelApiClient {
  AurelApiClient({
    required this.baseUrl,
    required this.deviceId,
    this.accessToken,
  });

  final String baseUrl;
  final String deviceId;
  final String? accessToken;

  Map<String, String> get _headers => {
    'X-Aurel-Device': deviceId,
    'Content-Type': 'application/json',
    'Accept': 'application/json',
    if (accessToken != null && accessToken!.isNotEmpty)
      'Authorization': 'Bearer $accessToken',
  };

  Map<String, String> get _multipartHeaders => {
    'X-Aurel-Device': deviceId,
    'Accept': 'application/json',
    if (accessToken != null && accessToken!.isNotEmpty)
      'Authorization': 'Bearer $accessToken',
  };

  Uri _uri(String path) => Uri.parse('$baseUrl$path');

  Future<Map<String, dynamic>> health() async {
    final response = await http
        .get(_uri('/health'), headers: {'Accept': 'application/json'})
        .timeout(const Duration(seconds: 8));
    return _decode(response);
  }

  Future<Map<String, dynamic>> config() async {
    final response = await http
        .get(_uri('/v1/config'), headers: {'Accept': 'application/json'})
        .timeout(const Duration(seconds: 8));
    return _decode(response);
  }

  Future<AuthSession> signUp({
    required String email,
    required String password,
    String? displayName,
  }) async {
    final response = await http
        .post(
          _uri('/v1/auth/signup'),
          headers: {
            'Content-Type': 'application/json',
            'Accept': 'application/json',
          },
          body: jsonEncode({
            'email': email,
            'password': password,
            if (displayName != null && displayName.trim().isNotEmpty)
              'display_name': displayName.trim(),
          }),
        )
        .timeout(const Duration(seconds: 30));
    return AuthSession.fromJson(_decode(response));
  }

  Future<AuthSession> signIn({
    required String email,
    required String password,
  }) async {
    final response = await http
        .post(
          _uri('/v1/auth/login'),
          headers: {
            'Content-Type': 'application/json',
            'Accept': 'application/json',
          },
          body: jsonEncode({'email': email, 'password': password}),
        )
        .timeout(const Duration(seconds: 30));
    return AuthSession.fromJson(_decode(response));
  }

  Future<AuthSession> refresh(String refreshToken) async {
    final response = await http
        .post(
          _uri('/v1/auth/refresh'),
          headers: {
            'Content-Type': 'application/json',
            'Accept': 'application/json',
          },
          body: jsonEncode({'refresh_token': refreshToken}),
        )
        .timeout(const Duration(seconds: 30));
    return AuthSession.fromJson(_decode(response));
  }

  Future<void> logout() async {
    try {
      await http
          .post(_uri('/v1/auth/logout'), headers: _headers)
          .timeout(const Duration(seconds: 8));
    } catch (_) {}
  }

  Future<Map<String, dynamic>> me() async {
    final response = await http
        .get(_uri('/v1/auth/me'), headers: _headers)
        .timeout(const Duration(seconds: 10));
    return _decode(response);
  }

  Future<VoiceToken> fetchVoiceToken({String language = 'en-IN'}) async {
    try {
      return await _requestVoiceToken(language);
    } on AurelApiException catch (error) {
      final active = error.usage?['active_voice_session_id']?.toString() ?? '';
      if (error.code == 'session_active' && active.isNotEmpty) {
        // A previous app process may have crashed before /voice/end. Close the
        // orphaned backend session and retry once. Keep this cleanup short so
        // the live screen's startup deadline can still show a useful result.
        await endVoiceSession(
          active,
        ).timeout(const Duration(seconds: 3), onTimeout: () => null);
        return _requestVoiceToken(language);
      }
      rethrow;
    }
  }

  Future<VoiceToken> _requestVoiceToken(String language) async {
    final response = await http
        .post(
          _uri('/v1/voice/token'),
          headers: _headers,
          body: jsonEncode({
            'language': language,
            'display_name': 'AUREL listener',
          }),
        )
        .timeout(const Duration(seconds: 45));
    final data = _decode(response);
    final url = data['url']?.toString() ?? '';
    final token = data['token']?.toString() ?? '';
    final room = data['room']?.toString() ?? '';
    final sessionId = data['session_id']?.toString() ?? '';
    if (url.isEmpty || token.isEmpty || room.isEmpty || sessionId.isEmpty) {
      throw AurelApiException(
        'The voice backend returned an incomplete token.',
      );
    }
    return VoiceToken(
      url: url,
      token: token,
      room: room,
      sessionId: sessionId,
      identity: data['identity']?.toString() ?? '',
      expiresIn: (data['expires_in'] as num?)?.toInt() ?? 600,
      language: data['language']?.toString() ?? language,
      usage: _usage(data['usage']),
    );
  }

  Future<AurelTranslationSession> createTranslationSession({
    required String mode,
    required String myLanguage,
    required String peerLanguage,
    String? displayName,
  }) async {
    final response = await http
        .post(
          _uri('/v1/translate/session'),
          headers: _headers,
          body: jsonEncode({
            'mode': mode,
            'my_language': myLanguage,
            'peer_language': peerLanguage,
            if (displayName != null && displayName.trim().isNotEmpty)
              'display_name': displayName.trim(),
          }),
        )
        .timeout(const Duration(seconds: 120));
    return AurelTranslationSession.fromJson(_decode(response));
  }

  Future<AurelTranslationSession> joinTranslationSession({
    required String code,
    required String myLanguage,
    String? displayName,
  }) async {
    final response = await http
        .post(
          _uri('/v1/translate/session/join'),
          headers: _headers,
          body: jsonEncode({
            'code': code.trim().toUpperCase(),
            'my_language': myLanguage,
            if (displayName != null && displayName.trim().isNotEmpty)
              'display_name': displayName.trim(),
          }),
        )
        .timeout(const Duration(seconds: 120));
    return AurelTranslationSession.fromJson(_decode(response));
  }

  Future<AurelTranslationSession> refreshTranslationSession({
    required String sessionId,
    String? displayName,
  }) async {
    final response = await http
        .post(
          _uri('/v1/translate/session/$sessionId/token'),
          headers: _headers,
          body: jsonEncode({
            if (displayName != null && displayName.trim().isNotEmpty)
              'display_name': displayName.trim(),
          }),
        )
        .timeout(const Duration(seconds: 90));
    return AurelTranslationSession.fromJson(_decode(response));
  }

  Future<void> endTranslationSession(String sessionId) async {
    final response = await http
        .post(_uri('/v1/translate/session/$sessionId/end'), headers: _headers)
        .timeout(const Duration(seconds: 45));
    _decode(response);
  }

  Future<AurelUsage?> endVoiceSession(String sessionId) async {
    try {
      final response = await http
          .post(
            _uri('/v1/voice/end'),
            headers: _headers,
            body: jsonEncode({'session_id': sessionId}),
          )
          .timeout(const Duration(seconds: 8));
      final data = _decode(response);
      return _usage(data['usage']);
    } catch (_) {
      // Best effort. The server also closes stale sessions.
      return null;
    }
  }

  Future<ChatReply> chat({
    required String prompt,
    List<Map<String, String>> history = const [],
    String? system,
  }) async {
    final payload = <String, dynamic>{'prompt': prompt, 'history': history};
    if (system != null) payload['system'] = system;
    final response = await http
        .post(_uri('/v1/chat'), headers: _headers, body: jsonEncode(payload))
        .timeout(const Duration(seconds: 60));
    final data = _decode(response);
    return ChatReply(
      reply: data['reply']?.toString() ?? '',
      usage: _usage(data['usage']),
    );
  }

  Future<TranslationReply> translate({
    required String text,
    required String targetLanguage,
    String? sourceLanguage,
  }) async {
    final response = await http
        .post(
          _uri('/v1/translate'),
          headers: _headers,
          body: jsonEncode({
            'text': text,
            'target_language': targetLanguage,
            if (sourceLanguage != null && sourceLanguage != 'Auto-detect')
              'source_language': sourceLanguage,
          }),
        )
        .timeout(const Duration(seconds: 90));
    final data = _decode(response);
    return TranslationReply(
      translation: data['translation']?.toString() ?? '',
      usage: _usage(data['usage']),
    );
  }

  Future<SummaryReply> summarize({
    required String text,
    required String length,
  }) async {
    final response = await http
        .post(
          _uri('/v1/summarize'),
          headers: _headers,
          body: jsonEncode({'text': text, 'length': length}),
        )
        .timeout(const Duration(seconds: 90));
    final data = _decode(response);
    final points = data['key_points'];
    final actions = data['action_items'];
    return SummaryReply(
      summary: data['summary']?.toString() ?? '',
      keyPoints: points is List
          ? points.map((e) => e.toString()).toList()
          : const [],
      actionItems: actions is List
          ? actions.map((e) => e.toString()).toList()
          : const [],
      usage: _usage(data['usage']),
    );
  }

  Future<BriefingReply> briefing({
    required List<Map<String, dynamic>> reminders,
    required List<Map<String, dynamic>> notes,
    required int lengthSeconds,
    required bool includeReminders,
    required bool includeNotes,
    required bool includeWeather,
  }) async {
    final response = await http
        .post(
          _uri('/v1/briefing'),
          headers: _headers,
          body: jsonEncode({
            'reminders': reminders,
            'notes': notes,
            'length_seconds': lengthSeconds,
            'include_reminders': includeReminders,
            'include_notes': includeNotes,
            'include_weather': includeWeather,
          }),
        )
        .timeout(const Duration(seconds: 90));
    final data = _decode(response);
    return BriefingReply(
      script: data['script']?.toString() ?? '',
      usage: _usage(data['usage']),
    );
  }

  Future<TtsReply> interpreterTts({
    required String text,
    required String language,
  }) async {
    final response = await http
        .post(
          _uri('/v1/translate/tts'),
          headers: _headers,
          body: jsonEncode({'text': text, 'language': language}),
        )
        .timeout(const Duration(seconds: 45));
    final data = _decode(response);
    final encoded = data['audio_base64']?.toString() ?? '';
    if (encoded.isEmpty) {
      throw AurelApiException('The speech backend returned no audio.');
    }
    return TtsReply(
      audio: base64Decode(encoded),
      mimeType: data['mime_type']?.toString() ?? 'audio/mpeg',
    );
  }

  Future<TtsReply> tts({required String text, String? language}) async {
    final response = await http
        .post(
          _uri('/v1/tts'),
          headers: _headers,
          body: jsonEncode({'text': text, 'language': ?language}),
        )
        .timeout(const Duration(seconds: 120));
    return _ttsReply(response);
  }

  /// Sarvam speech for AUREL Eyes blind mode. Uses the voice allowance instead
  /// of the text-chat allowance.
  Future<TtsReply> visionTts({required String text, String? language}) async {
    final response = await http
        .post(
          _uri('/v1/vision/tts'),
          headers: _headers,
          body: jsonEncode({'text': text, 'language': ?language}),
        )
        .timeout(const Duration(seconds: 45));
    return _ttsReply(response);
  }

  TtsReply _ttsReply(http.Response response) {
    final data = _decode(response);
    final encoded = data['audio_base64']?.toString() ?? '';
    if (encoded.isEmpty) {
      throw AurelApiException('The speech backend returned no audio.');
    }
    return TtsReply(
      audio: base64Decode(encoded),
      mimeType: data['mime_type']?.toString() ?? 'audio/mpeg',
      usage: _usage(data['usage']),
    );
  }

  Future<TranscriptionReply> transcribe({
    required String filePath,
    String language = 'en-IN',
    required int durationSeconds,
  }) async {
    final request = http.MultipartRequest('POST', _uri('/v1/transcribe'));
    request.headers.addAll(_multipartHeaders);
    request.fields['language'] = language;
    request.fields['duration_seconds'] = '$durationSeconds';
    request.files.add(await http.MultipartFile.fromPath('file', filePath));
    final streamed = await request.send().timeout(const Duration(seconds: 150));
    final response = await http.Response.fromStream(streamed);
    final data = _decode(response);
    return TranscriptionReply(
      transcript: data['transcript']?.toString() ?? '',
      durationSeconds:
          (data['duration_seconds'] as num?)?.toInt() ?? durationSeconds,
      usage: _usage(data['usage']),
    );
  }

  Future<AurelUsage> usage() async {
    final response = await http
        .get(_uri('/v1/usage'), headers: _headers)
        .timeout(const Duration(seconds: 10));
    return AurelUsage.fromJson(_decode(response));
  }

  Future<AurelUsage> verifyBilling({
    required String productId,
    required String purchaseToken,
  }) async {
    final response = await http
        .post(
          _uri('/v1/billing/verify'),
          headers: _headers,
          body: jsonEncode({
            'product_id': productId,
            'purchase_token': purchaseToken,
            'platform': 'google_play',
          }),
        )
        .timeout(const Duration(seconds: 45));
    final data = _decode(response);
    return AurelUsage.fromJson(Map<String, dynamic>.from(data['usage'] as Map));
  }

  Future<Map<String, dynamic>> billingProducts() async {
    final response = await http
        .get(
          _uri('/v1/billing/products'),
          headers: {'Accept': 'application/json'},
        )
        .timeout(const Duration(seconds: 10));
    return _decode(response);
  }

  AurelUsage? _usage(dynamic raw) {
    if (raw is Map) return AurelUsage.fromJson(Map<String, dynamic>.from(raw));
    return null;
  }

  Map<String, dynamic> _decode(http.Response response) {
    Map<String, dynamic> data = {};
    try {
      final parsed = jsonDecode(response.body);
      if (parsed is Map<String, dynamic>) data = parsed;
    } catch (_) {}
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final detail = data['detail'];
      if (detail is Map) {
        final map = Map<String, dynamic>.from(detail);
        final usage = map['usage'];
        throw AurelApiException(
          map['message']?.toString() ??
              'Server returned ${response.statusCode}.',
          code: map['code']?.toString(),
          usage: usage is Map ? Map<String, dynamic>.from(usage) : null,
        );
      }
      throw AurelApiException(
        detail?.toString() ?? 'Server returned ${response.statusCode}.',
      );
    }
    return data;
  }
}
