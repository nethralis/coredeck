import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../models/deck_models.dart';

/// Stores paired PC credentials strictly inside Android Keystore (EncryptedSharedPreferences).
/// Never persists secrets into plaintext SharedPreferences or SQLite.
class SecureCredentialStore {
  static const _activeHostKey = 'coredeck_paired_host_v1';

  final FlutterSecureStorage _storage;

  SecureCredentialStore({FlutterSecureStorage? storage})
      : _storage = storage ??
            const FlutterSecureStorage(
              aOptions: AndroidOptions(
                encryptedSharedPreferences: true,
              ),
            );

  Future<void> saveCredentials(PairedHostCredentials creds) async {
    await _storage.write(
      key: _activeHostKey,
      value: jsonEncode(creds.toJson()),
    );
  }

  Future<PairedHostCredentials?> loadCredentials() async {
    final raw = await _storage.read(key: _activeHostKey);
    if (raw == null || raw.isEmpty) return null;
    try {
      final map = jsonDecode(raw) as Map<String, dynamic>;
      final creds = PairedHostCredentials.fromJson(map);
      return creds.isValid ? creds : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> clearCredentials() async {
    await _storage.delete(key: _activeHostKey);
  }
}
