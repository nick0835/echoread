import 'dart:convert';

import 'package:audio_book/business/utils/sp_utils.dart';
import 'package:audio_book/business/webdav/webdav_models.dart';
import 'package:audio_book/business/webdav/webdav_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
    await WebDavStore.clearConfig();
  });

  test('remembered WebDAV password is stored separately from server settings', () async {
    await WebDavStore.saveConfig(const WebDavConfig(
      scheme: WebDavConfig.schemeHttps,
      host: 'books.example.test',
      port: 0,
      rootPath: '/dav',
      username: 'reader',
      password: 'secret',
      rememberPassword: true,
    ));

    final stored = jsonDecode(SPUtils.prefs!.getString('webdav_config')!) as Map;
    expect(stored['password'], isEmpty);
    expect(SPUtils.prefs!.getString('webdav_password'), 'secret');
    expect(WebDavStore.loadConfig()!.password, 'secret');
  });

  test('HTTP consent survives config persistence and legacy password is migrated', () async {
    final config = const WebDavConfig(
      scheme: WebDavConfig.schemeHttp,
      host: '192.0.2.1',
      port: 8080,
      rootPath: '/dav',
      username: 'reader',
      password: 'legacy-secret',
      rememberPassword: true,
      insecureHttpConfirmed: true,
    );
    SPUtils.prefs!.setString('webdav_config', jsonEncode(config.toJson()));

    await SPUtils.initializeSecureStorage();
    final stored = jsonDecode(SPUtils.prefs!.getString('webdav_config')!) as Map;
    final restored = WebDavStore.loadConfig()!;
    expect(stored['password'], isEmpty);
    expect(restored.password, 'legacy-secret');
    expect(restored.insecureHttpConfirmed, isTrue);
  });

  test('unremembered password is kept only for the current process', () async {
    await WebDavStore.saveConfig(const WebDavConfig(
      scheme: WebDavConfig.schemeHttps,
      host: 'books.example.test',
      port: 0,
      rootPath: '/dav',
      username: 'reader',
      password: 'session-secret',
      rememberPassword: false,
    ));

    expect(SPUtils.prefs!.getString('webdav_password'), isNull);
    expect(WebDavStore.loadConfig()!.password, 'session-secret');
  });
}
