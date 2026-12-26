import 'package:flutter/services.dart';

/// Bridges Flutter to Android's native MediaCodec H.264 SurfaceTexture decoder
/// and MediaStore gallery image saver.
class NativeMediaBridge {
  static const MethodChannel _channel = MethodChannel('dev.coredeck/native_media');

  static void setErrorCallback(VoidCallback? onDecodeError) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'h264Error') {
        onDecodeError?.call();
      }
    });
  }

  static Future<int?> createH264Decoder({
    required int width,
    required int height,
  }) async {
    try {
      final res = await _channel.invokeMethod<dynamic>('h264Create', {
        'width': width,
        'height': height,
      });
      if (res is int) return res;
      return null;
    } catch (_) {
      return null;
    }
  }

  static Future<bool> decodeH264Frame(Uint8List bytes) async {
    try {
      final ok = await _channel.invokeMethod<bool>('h264Decode', {'bytes': bytes});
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
}
