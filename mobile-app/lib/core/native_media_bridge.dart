import 'package:flutter/services.dart';

/// Bridges Flutter to Android's native MediaCodec H.264 SurfaceProducer decoder
/// (zero-copy ImageReader HardwareBuffer on Impeller / API 29+ with automatic SurfaceTexture
/// fallback, using a raw BinaryCodec channel on a background TaskQueue)
/// and MediaStore gallery image saver.
class NativeMediaBridge {
  static const MethodChannel _channel = MethodChannel('dev.coredeck/native_media');
  static const BasicMessageChannel<ByteData?> _h264FrameChannel =
      BasicMessageChannel<ByteData?>('dev.coredeck/h264_frame', BinaryCodec());
  static const BasicMessageChannel<ByteData?> _audioPcmChannel =
      BasicMessageChannel<ByteData?>('dev.coredeck/audio_pcm', BinaryCodec());
  static const BasicMessageChannel<ByteData?> _naraAudioPcmChannel =
      BasicMessageChannel<ByteData?>('dev.coredeck/nara_audio_pcm', BinaryCodec());
  static const BasicMessageChannel<ByteData?> _micPcmChannel =
      BasicMessageChannel<ByteData?>('dev.coredeck/mic_pcm', BinaryCodec());

  static VoidCallback? _onDecodeError;
  static void Function(Map<String, dynamic> stats)? _onDecodeStats;
  static VoidCallback? _onRequestIdr;
  static void Function(String text)? _onDisplayStreamText;
  static void Function(Uint8List jpegBytes)? _onDisplayStreamJpeg;
  static VoidCallback? _onDisplayStreamFirstFrame;
  static void Function(String reason)? _onDisplayStreamClosed;
  static VoidCallback? _onNaraTtsDone;
  static void Function(String sharedText)? _onSharedTextReceived;
  static void Function(Uint8List pcmBytes)? _onMicPcmChunk;
  static void Function(double level)? _onMicLevel;
  static void Function(double rms, double zcr)? _onMicVoiceMetrics;
  static VoidCallback? _onOfflineWakeWordDetected;
  static VoidCallback? _onWaVnDone;
  static void Function({
    required String url,
    required String filePath,
    required String title,
  })? _onVideoPlayerDownloadOriginal;
  static VoidCallback? _onOpenDownloadsTab;
  static bool _handlerRegistered = false;

  static void _ensureHandler() {
    if (_handlerRegistered) return;
    _handlerRegistered = true;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'h264Error') {
        _onDecodeError?.call();
      } else if (call.method == 'h264Stats' && call.arguments is Map) {
        final map = Map<String, dynamic>.from(call.arguments as Map);
        _onDecodeStats?.call(map);
      } else if (call.method == 'h264RequestIdr') {
        _onRequestIdr?.call();
      } else if (call.method == 'displayStreamText' && call.arguments is String) {
        _onDisplayStreamText?.call(call.arguments as String);
      } else if (call.method == 'displayStreamJpeg' && call.arguments is Uint8List) {
        _onDisplayStreamJpeg?.call(call.arguments as Uint8List);
      } else if (call.method == 'displayStreamFirstFrame') {
        _onDisplayStreamFirstFrame?.call();
      } else if (call.method == 'displayStreamClosed') {
        _onDisplayStreamClosed?.call((call.arguments ?? 'closed').toString());
      } else if (call.method == 'naraTtsDone') {
        _onNaraTtsDone?.call();
      } else if (call.method == 'sharedTextReceived' && call.arguments is String) {
        _onSharedTextReceived?.call(call.arguments as String);
      } else if (call.method == 'micPcm' && call.arguments is Uint8List) {
        _onMicPcmChunk?.call(call.arguments as Uint8List);
      } else if (call.method == 'micLevel' && call.arguments is num) {
        _onMicLevel?.call((call.arguments as num).toDouble());
      } else if (call.method == 'micVoiceMetrics' && call.arguments is Map) {
        final m = call.arguments as Map;
        final rms = (m['rms'] is num) ? (m['rms'] as num).toDouble() : 0.0;
        final zcr = (m['zcr'] is num) ? (m['zcr'] as num).toDouble() : 0.08;
        _onMicVoiceMetrics?.call(rms, zcr);
      } else if (call.method == 'offlineWakeWordDetected') {
        _onOfflineWakeWordDetected?.call();
      } else if (call.method == 'waVnDone') {
        _onWaVnDone?.call();
      } else if (call.method == 'videoPlayerDownloadOriginal' && call.arguments is Map) {
        final m = call.arguments as Map;
        final url = (m['url'] ?? '').toString().trim();
        final filePath = (m['filePath'] ?? '').toString().trim();
        final title = (m['title'] ?? '').toString().trim();
        _onVideoPlayerDownloadOriginal?.call(
          url: url,
          filePath: filePath,
          title: title,
        );
      } else if (call.method == 'openDownloadsTab') {
        _onOpenDownloadsTab?.call();
      }
    });
    _micPcmChannel.setMessageHandler((ByteData? message) async {
      if (message != null && _onMicPcmChunk != null) {
        final bytes = message.buffer.asUint8List(message.offsetInBytes, message.lengthInBytes);
        _onMicPcmChunk!.call(bytes);
      }
      return null;
    });
  }

  static void setSharedTextCallback(void Function(String sharedText)? callback) {
    _ensureHandler();
    _onSharedTextReceived = callback;
  }

  static void setVideoPlayerCallbacks({
    void Function({
      required String url,
      required String filePath,
      required String title,
    })? onDownloadOriginal,
    VoidCallback? onOpenDownloadsTab,
  }) {
    _ensureHandler();
    _onVideoPlayerDownloadOriginal = onDownloadOriginal;
    _onOpenDownloadsTab = onOpenDownloadsTab;
  }

  static Future<String?> getPendingSharedText() async {
    try {
      final res = await _channel.invokeMethod<String>('getPendingSharedText');
      if (res != null && res.trim().isNotEmpty) return res.trim();
      return null;
    } catch (_) {
      return null;
    }
  }

  static Future<bool> openVideoStream({
    required String url,
    required String title,
    String? originalUrl,
    String? hlsBaseUrl,
    String? subtitleUrl,
    String defaultQuality = '720p',
    String? filePath,
    Uint8List? thumbnailBytes,
    List<Map<String, dynamic>>? playlist,
    int? currentIndex,
  }) async {
    try {
      final ok = await _channel.invokeMethod<bool>('openVideoStream', {
        'url': url,
        'title': title,
        if (originalUrl != null && originalUrl.isNotEmpty)
          'originalUrl': originalUrl,
        if (hlsBaseUrl != null && hlsBaseUrl.isNotEmpty)
          'hlsBaseUrl': hlsBaseUrl,
        if (subtitleUrl != null && subtitleUrl.isNotEmpty)
          'subtitleUrl': subtitleUrl,
        'defaultQuality': defaultQuality,
        if (filePath != null && filePath.isNotEmpty) 'filePath': filePath,
        if (thumbnailBytes != null && thumbnailBytes.isNotEmpty)
          'thumbnailBytes': thumbnailBytes,
        if (playlist != null && playlist.isNotEmpty) 'playlist': playlist,
        if (currentIndex != null && currentIndex >= 0)
          'currentIndex': currentIndex,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> attachVideoStreamUrl(String url) async {
    try {
      await _channel.invokeMethod<bool>('attachVideoStreamUrl', {
        'url': url,
      });
    } catch (_) {}
  }

  static void setCallbacks({
    VoidCallback? onDecodeError,
    void Function(Map<String, dynamic> stats)? onDecodeStats,
    VoidCallback? onRequestIdr,
  }) {
    _ensureHandler();
    _onDecodeError = onDecodeError;
    _onDecodeStats = onDecodeStats;
    _onRequestIdr = onRequestIdr;
  }

  static void setNaraTtsDoneCallback(VoidCallback? onDone) {
    _ensureHandler();
    _onNaraTtsDone = onDone;
  }

  static void setErrorCallback(VoidCallback? onDecodeError) {
    setCallbacks(onDecodeError: onDecodeError);
  }

  static Future<int?> createH264Decoder({
    required int width,
    required int height,
    int fps = 60,
  }) async {
    try {
      final res = await _channel.invokeMethod<dynamic>('h264Create', {
        'width': width,
        'height': height,
        'fps': fps.clamp(15, 120),
      });
      if (res is int) return res;
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Updates the active H.264 decoder Surface frame rate hint (API 30+) without reinitializing the Surface.
  static Future<bool> setH264TargetFps(int fps) async {
    try {
      final ok = await _channel.invokeMethod<bool>('h264SetTargetFps', {
        'fps': fps.clamp(15, 120),
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// Sends a raw H.264 Annex-B Access Unit directly to Android's background MediaCodec thread
  /// without Map/MethodCall serialization overhead.
  static Future<void> decodeH264Frame(Uint8List bytes) async {
    try {
      await _h264FrameChannel.send(ByteData.sublistView(bytes));
    } catch (_) {}
  }

  static void setDisplayStreamCallbacks({
    void Function(String text)? onText,
    void Function(Uint8List jpegBytes)? onJpeg,
    VoidCallback? onFirstFrame,
    void Function(String reason)? onClosed,
  }) {
    _ensureHandler();
    _onDisplayStreamText = onText;
    _onDisplayStreamJpeg = onJpeg;
    _onDisplayStreamFirstFrame = onFirstFrame;
    _onDisplayStreamClosed = onClosed;
  }

  /// Starts native Kotlin TCP_NODELAY WebSocket directly feeding `H264SurfaceDecoder`
  /// on an `URGENT_DISPLAY` thread (zero Dart isolate / Flutter UI thread hops for H.264 frames).
  static Future<bool> startNativeDisplayStream({
    required String url,
    required Map<String, String> headers,
  }) async {
    try {
      final ok = await _channel.invokeMethod<bool>('displayStreamStart', {
        'url': url,
        'headers': headers,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> sendNativeDisplayStreamText(String text) async {
    try {
      final ok = await _channel.invokeMethod<bool>('displayStreamSendText', {
        'text': text,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// Sends a 13-byte `[0x47, ...]` virtual gamepad binary state packet directly through the
  /// native Kotlin TCP_NODELAY WebSocket writer with AtomicReference coalescing.
  static Future<bool> sendVirtualGamepadPacket(Uint8List packet) async {
    if (packet.length != 13) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('displayStreamSendGamepad', {
        'packet': packet,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// Sends an arbitrary binary packet (`0x4B` direct key/mouse, `0x4D` camera/mouse delta,
  /// or `0x47` gamepad state) through the native Kotlin TCP_NODELAY display WebSocket.
  static Future<bool> sendDisplayBinaryPacket(Uint8List packet) async {
    if (packet.isEmpty) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('displayStreamSendBinary', {
        'packet': packet,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// Returns `true` when at least one non-virtual physical Bluetooth/USB gamepad or joystick
  /// (`SOURCE_GAMEPAD` or `SOURCE_JOYSTICK`) is currently connected to Android.
  static Future<bool> hasPhysicalGamepad() async {
    try {
      final ok = await _channel.invokeMethod<bool>('hasPhysicalGamepad');
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> stopNativeDisplayStream() async {
    try {
      await _channel.invokeMethod<bool>('displayStreamStop');
    } catch (_) {}
  }

  /// Enables/disables native Kotlin physical gamepad capture + gyro session (0% Dart hop).
  static Future<bool> setGamepadCaptureEnabled(bool enabled) async {
    try {
      final ok = await _channel.invokeMethod<bool>('setGamepadCaptureEnabled', {
        'enabled': enabled,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// Enables/disables native dual-motor controller rumble passthrough.
  static Future<bool> setRumbleEnabled(bool enabled) async {
    try {
      final ok = await _channel.invokeMethod<bool>('setRumbleEnabled', {
        'enabled': enabled,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// Configures native Kotlin gyroscope aiming (`mode`: 'off' | 'hold_lt' | 'always',
  /// `sensitivity`: 0.25..3.0, `invertX`, `invertY`, `deadzone`: 0.0..0.15 rad/s).
  static Future<bool> setGyroAimConfig({
    required String mode,
    required double sensitivity,
    bool invertX = false,
    bool invertY = false,
    double deadzone = 0.02,
  }) async {
    try {
      final ok = await _channel.invokeMethod<bool>('setGyroAimConfig', {
        'mode': mode,
        'sensitivity': sensitivity.clamp(0.25, 3.0),
        'invertX': invertX,
        'invertY': invertY,
        'deadzone': deadzone.clamp(0.0, 0.15),
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// Returns whether Android's built-in `MediaCodec("audio/opus")` decoder (API 29+) is available.
  static Future<bool> isOpusAudioSupported() async {
    try {
      final ok = await _channel.invokeMethod<bool>('isOpusAudioSupported');
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> disposeH264Decoder() async {
    try {
      await _channel.invokeMethod<void>('h264Dispose');
    } catch (_) {}
  }

  /// Acquires/releases Android's WIFI_MODE_FULL_LOW_LATENCY lock during Monitor streaming
  /// so the Wi-Fi radio disables power-save beacon sleep (eliminates 100–400ms RTT spikes).
  static Future<bool> setWifiLowLatencyLock(bool enabled) async {
    try {
      final ok = await _channel.invokeMethod<bool>('setWifiLowLatencyLock', {
        'enabled': enabled,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// Keeps the Android screen awake (FLAG_KEEP_SCREEN_ON) while Monitor Mode is open
  /// so the display never dims or times out while watching.
  static Future<bool> setKeepScreenOn(bool enabled) async {
    try {
      final ok = await _channel.invokeMethod<bool>('setKeepScreenOn', {
        'enabled': enabled,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<String> getThermalStatus() async {
    try {
      final status = await _channel.invokeMethod<String>('getThermalStatus');
      return (status != null && status.isNotEmpty) ? status : 'unknown';
    } catch (_) {
      return 'unknown';
    }
  }

  static Future<String> saveJpegToGallery({
    required Uint8List bytes,
    required String fileName,
  }) async {
    final saved = await _channel.invokeMethod<String>('saveToGallery', {
      'bytes': bytes,
      'fileName': fileName,
    });
    return saved ?? 'Pictures/CoreDeck/$fileName';
  }

  static Future<bool> openExternalUrl(String url) async {
    try {
      final ok = await _channel.invokeMethod<bool>('openUrl', {'url': url});
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> launchAndroidApp(String packageName) async {
    try {
      final ok = await _channel.invokeMethod<bool>('launchApp', {'packageName': packageName});
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// Forces native Android Activity orientation:
  /// 'sensor_landscape' (locks horizontal AND flips 180° via sensor even if system Auto-Rotate is OFF),
  /// 'portrait', or 'unspecified'.
  static Future<void> setScreenOrientation(String mode) async {
    try {
      await _channel.invokeMethod<bool>('setScreenOrientation', {'mode': mode});
    } catch (_) {}
  }

  static Future<bool> startAudioPlayback({
    int sampleRate = 48000,
    int channels = 2,
    bool speechMode = false,
    String encoding = 'pcm16',
    String transport = 'lan',
  }) async {
    try {
      final ok = await _channel.invokeMethod<bool>('audioStart', {
        'sampleRate': sampleRate,
        'channels': channels,
        'speechMode': speechMode,
        'encoding': encoding,
        'transport': transport,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> enqueueAudioPcm(Uint8List pcmBytes) async {
    try {
      await _audioPcmChannel.send(ByteData.sublistView(pcmBytes));
    } catch (_) {}
  }

  static Future<void> stopAudioPlayback() async {
    try {
      await _channel.invokeMethod<bool>('audioStop');
    } catch (_) {}
  }

  static Future<void> flushAudioPlayback() async {
    try {
      await _channel.invokeMethod<bool>('audioFlush');
    } catch (_) {}
  }

  /// Smoothly ducks/restores Laptop -> HP `musicAudioPlayer` gain (`0.0`..`1.0`)
  /// without ever stopping or interfering with its 48kHz stereo AudioTrack.
  static Future<void> setMusicAudioDuck(double gain, {int rampMs = 120}) async {
    try {
      await _channel.invokeMethod<bool>('audioSetDuck', {
        'gain': gain.clamp(0.0, 1.0),
        'rampMs': rampMs.clamp(0, 600),
      });
    } catch (_) {}
  }

  /// Dedicated isolated 24kHz mono speech player for Nara Live (`/ws/nara-live`).
  static Future<bool> startNaraAudioPlayback({
    int sampleRate = 24000,
    int channels = 1,
  }) async {
    try {
      final ok = await _channel.invokeMethod<bool>('naraAudioStart', {
        'sampleRate': sampleRate,
        'channels': channels,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> enqueueNaraAudioPcm(Uint8List bytes) async {
    try {
      await _naraAudioPcmChannel.send(ByteData.sublistView(bytes));
    } catch (_) {}
  }

  static Future<void> flushNaraAudioPlayback() async {
    try {
      await _channel.invokeMethod<bool>('naraAudioFlush');
    } catch (_) {}
  }

  static Future<void> stopNaraAudioPlayback() async {
    try {
      await _channel.invokeMethod<bool>('naraAudioStop');
    } catch (_) {}
  }

  static Future<bool> playTtsAudioBytes(Uint8List mp3Bytes) async {
    try {
      final ok = await _channel.invokeMethod<bool>('playTtsAudio', {'bytes': mp3Bytes});
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> stopTtsAudio() async {
    try {
      await _channel.invokeMethod<bool>('stopTtsAudio');
    } catch (_) {}
  }

  static void setMicCallbacks({
    void Function(Uint8List pcmBytes)? onPcmChunk,
    void Function(double level)? onLevel,
    void Function(double rms, double zcr)? onVoiceMetrics,
  }) {
    _ensureHandler();
    _onMicPcmChunk = onPcmChunk;
    _onMicLevel = onLevel;
    _onMicVoiceMetrics = onVoiceMetrics;
  }

  static Future<bool> startPhoneMicCapture({int sampleRate = 16000}) async {
    _ensureHandler();
    try {
      final ok = await _channel.invokeMethod<bool>('micStreamStart', {
        'sampleRate': sampleRate,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> stopPhoneMicCapture() async {
    try {
      await _channel.invokeMethod<bool>('micStreamStop');
    } catch (_) {}
  }

  /// Queries the actual active capture sample rate negotiated by [PhoneMicStreamer]
  /// (e.g. 48000 Hz or automatic 16000 Hz hardware fallback) so `/ws/mic/ingest?sampleRate=...`
  /// always matches the real AudioRecord rate with zero pitch distortion.
  static Future<int> getPhoneMicSampleRate({int fallback = 16000}) async {
    try {
      final rate = await _channel.invokeMethod<int>('micGetSampleRate');
      if (rate != null && rate > 0) return rate;
      return fallback;
    } catch (_) {
      return fallback;
    }
  }

  /// Drains up to 400ms of recent 16kHz mono PCM16 audio buffered by [PhoneMicStreamer]
  /// so Hands-Free 2.0 / wake-word activation never clips the user's opening syllable.
  static Future<Uint8List> getPhoneMicPreRoll() async {
    try {
      final res = await _channel.invokeMethod<Uint8List>('micGetPreRoll');
      return res ?? Uint8List(0);
    } catch (_) {
      return Uint8List(0);
    }
  }

  static void setOfflineWakeWordCallback(VoidCallback? onDetected) {
    _ensureHandler();
    _onOfflineWakeWordDetected = onDetected;
  }

  static Future<bool> startOfflineWakeWord() async {
    _ensureHandler();
    try {
      final ok = await _channel.invokeMethod<bool>('wakeWordStart');
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> stopOfflineWakeWord() async {
    try {
      await _channel.invokeMethod<bool>('wakeWordStop');
    } catch (_) {}
  }

  /// Requests Android 13+ POST_NOTIFICATIONS runtime permission gracefully.
  static Future<bool> requestNotificationPermission() async {
    try {
      final ok = await _channel.invokeMethod<bool>('requestNotificationPermission');
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  /// Displays a local Android system notification (used by `watch_done` when a PC process/build finishes).
  static Future<bool> showLocalNotification({
    required String title,
    required String body,
    int id = 5182,
  }) async {
    try {
      final ok = await _channel.invokeMethod<bool>('showLocalNotification', {
        'title': title,
        'body': body,
        'id': id,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  // --- WhatsApp Native Android PTT Recording (MediaRecorder OGG/Opus) & Voice Note Player (MediaPlayer) ---

  static void setWaVoiceNoteDoneCallback(VoidCallback? onDone) {
    _ensureHandler();
    _onWaVnDone = onDone;
  }

  static Future<({bool ok, String mimeType, String? error, bool missingPlugin})> startWaPttRecord() async {
    _ensureHandler();
    try {
      final res = await _channel.invokeMethod<dynamic>('waPttStart');
      if (res is Map) {
        return (
          ok: res['ok'] == true,
          mimeType: (res['mimeType'] ?? 'audio/ogg; codecs=opus').toString(),
          error: res['error']?.toString(),
          missingPlugin: false,
        );
      }
      return (ok: false, mimeType: 'audio/ogg; codecs=opus', error: 'invalid_response', missingPlugin: false);
    } on MissingPluginException {
      return (ok: false, mimeType: 'audio/ogg; codecs=opus', error: 'missing_plugin', missingPlugin: true);
    } catch (e) {
      return (ok: false, mimeType: 'audio/ogg; codecs=opus', error: e.toString(), missingPlugin: false);
    }
  }

  static Future<({bool ok, Uint8List bytes, String mimeType, int durationMs, String? error, bool missingPlugin})>
      stopWaPttRecord() async {
    try {
      final res = await _channel.invokeMethod<dynamic>('waPttStop');
      if (res is Map) {
        final rawBytes = res['bytes'];
        final bytes = rawBytes is Uint8List
            ? rawBytes
            : (rawBytes is List ? Uint8List.fromList(rawBytes.cast<int>()) : Uint8List(0));
        return (
          ok: res['ok'] == true && bytes.isNotEmpty,
          bytes: bytes,
          mimeType: (res['mimeType'] ?? 'audio/ogg; codecs=opus').toString(),
          durationMs: (res['durationMs'] is num) ? (res['durationMs'] as num).toInt() : 0,
          error: res['error']?.toString(),
          missingPlugin: false,
        );
      }
      return (
        ok: false,
        bytes: Uint8List(0),
        mimeType: 'audio/ogg; codecs=opus',
        durationMs: 0,
        error: 'invalid_response',
        missingPlugin: false,
      );
    } on MissingPluginException {
      return (
        ok: false,
        bytes: Uint8List(0),
        mimeType: 'audio/ogg; codecs=opus',
        durationMs: 0,
        error: 'missing_plugin',
        missingPlugin: true,
      );
    } catch (e) {
      return (
        ok: false,
        bytes: Uint8List(0),
        mimeType: 'audio/ogg; codecs=opus',
        durationMs: 0,
        error: e.toString(),
        missingPlugin: false,
      );
    }
  }

  static Future<void> cancelWaPttRecord() async {
    try {
      await _channel.invokeMethod<bool>('waPttCancel');
    } catch (_) {}
  }

  static Future<({bool ok, int durationMs, bool missingPlugin})> playWaVoiceNote({
    required Uint8List bytes,
    String mimeType = 'audio/ogg',
    double speed = 1.0,
  }) async {
    _ensureHandler();
    try {
      final res = await _channel.invokeMethod<dynamic>('waVnPlay', {
        'bytes': bytes,
        'mimeType': mimeType,
        'speed': speed,
      });
      if (res is Map) {
        return (
          ok: res['ok'] == true,
          durationMs: (res['durationMs'] is num) ? (res['durationMs'] as num).toInt() : 0,
          missingPlugin: false,
        );
      }
      return (ok: false, durationMs: 0, missingPlugin: false);
    } on MissingPluginException {
      return (ok: false, durationMs: 0, missingPlugin: true);
    } catch (_) {
      return (ok: false, durationMs: 0, missingPlugin: false);
    }
  }

  static Future<bool> setWaVoiceNoteSpeed(double speed) async {
    try {
      final ok = await _channel.invokeMethod<bool>('waVnSetSpeed', {'speed': speed});
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> stopWaVoiceNote() async {
    try {
      await _channel.invokeMethod<bool>('waVnStop');
    } catch (_) {}
  }

  // --- 2-Way Image Clipboard, Screenshot Auto-Sync, OTP Listener, Shizuku & Ring My Phone ---

  static Future<void> updateNativeBridgeConfig({
    String? baseUrl,
    String? clientId,
    String? clientSecret,
  }) async {
    try {
      await _channel.invokeMethod<bool>('updateNativeBridgeConfig', {
        'baseUrl': baseUrl,
        'clientId': clientId,
        'clientSecret': clientSecret,
      });
    } catch (_) {}
  }

  static Future<bool> copyImageToClipboard({
    required Uint8List bytes,
    required String fileName,
  }) async {
    try {
      final ok = await _channel.invokeMethod<bool>('copyImageToClipboard', {
        'bytes': bytes,
        'fileName': fileName,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> showClipboardImageNotification({
    required Uint8List bytes,
    required String fileName,
  }) async {
    try {
      final ok = await _channel.invokeMethod<bool>('showClipboardImageNotification', {
        'bytes': bytes,
        'fileName': fileName,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<Map<String, dynamic>> getSyncUtilsNativeStatus() async {
    try {
      final res = await _channel.invokeMethod<dynamic>('getSyncUtilsNativeStatus');
      if (res is Map) {
        return Map<String, dynamic>.from(res);
      }
      return const {};
    } catch (_) {
      return const {};
    }
  }

  static Future<void> setImageSyncPcToHpEnabled(bool enabled) async {
    try {
      await _channel.invokeMethod<bool>('setImageSyncPcToHpEnabled', {'enabled': enabled});
    } catch (_) {}
  }

  static Future<({bool ok, bool permissionRequired})> setAutoSyncScreenshotEnabled(
    bool enabled,
  ) async {
    try {
      final res = await _channel.invokeMethod<dynamic>('setAutoSyncScreenshotEnabled', {
        'enabled': enabled,
      });
      if (res is Map) {
        return (
          ok: res['ok'] == true,
          permissionRequired: res['permissionRequired'] == true,
        );
      }
      return (ok: false, permissionRequired: false);
    } catch (_) {
      return (ok: false, permissionRequired: false);
    }
  }

  static Future<({bool ok, bool notificationListenerEnabled})> setAutoCopyOtpEnabled(
    bool enabled,
  ) async {
    try {
      final res = await _channel.invokeMethod<dynamic>('setAutoCopyOtpEnabled', {
        'enabled': enabled,
      });
      if (res is Map) {
        return (
          ok: res['ok'] == true,
          notificationListenerEnabled: res['notificationListenerEnabled'] == true,
        );
      }
      return (ok: false, notificationListenerEnabled: false);
    } catch (_) {
      return (ok: false, notificationListenerEnabled: false);
    }
  }

  static Future<bool> openNotificationListenerSettings() async {
    try {
      final ok = await _channel.invokeMethod<bool>('openNotificationListenerSettings');
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> setShizukuBgClipEnabled(bool enabled) async {
    try {
      await _channel.invokeMethod<bool>('setShizukuBgClipEnabled', {'enabled': enabled});
    } catch (_) {}
  }

  static Future<bool> startRingPhone({String fromHost = 'PC'}) async {
    try {
      final ok = await _channel.invokeMethod<bool>('startRingPhone', {
        'fromHost': fromHost,
      });
      return ok == true;
    } catch (_) {
      return false;
    }
  }

  static Future<void> stopRingPhone() async {
    try {
      await _channel.invokeMethod<bool>('stopRingPhone');
    } catch (_) {}
  }
}
