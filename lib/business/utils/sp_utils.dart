import 'dart:convert';
import 'dart:io';

import 'package:audio_book/business/audiobook_api/beans/all_library.dart';
import 'package:audio_book/business/audiobook_api/beans/library.dart';
import 'package:audio_book/business/audiobook_api/beans/library_items_bean.dart';
import 'package:audio_book/business/audiobook_api/beans/user_authorize.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

class SPUtils{
  static const String _keyUserName = "username";
  static const String _keyPassword = "password";
  static const String _keyRememberPassword = "remember_password";
  static const String _keyServerScheme = "server_scheme";
  static const String _keyServerAddress = "server_address";
  static const String _keySelectedMediaMatchProviderId = "selected_media_match_provider_id";
  static const String _keySecureUserAuthInfo = 'user_auth_info';
  static const String _keySecureWebDavPassword = 'webdav_password';
  static const MethodChannel _keychain = MethodChannel('com.justlisten/keychain');
  static final Map<String, String> _secureValues = {};

  static SharedPreferences? prefs;
  static UserAuthorize? userAuthInfoBean;

  /// iOS passwords and session tokens are kept in Keychain. Migrate legacy values
  /// before any synchronous getters are used by the app.
  static Future<void> initializeSecureStorage() async {
    if (Platform.isIOS) {
      for (final key in [_keyPassword, _keySecureUserAuthInfo, _keySecureWebDavPassword]) {
        final value = await _keychain.invokeMethod<String>('read', key);
        if (value != null) _secureValues[key] = value;
      }
    }

    final preferences = prefs;
    if (preferences == null) return;

    if (Platform.isIOS) {
      final legacyPassword = preferences.getString(_keyPassword);
      if (!_secureValues.containsKey(_keyPassword) &&
          legacyPassword != null &&
          legacyPassword.isNotEmpty &&
          (preferences.getBool(_keyRememberPassword) ?? false)) {
        await _writeKeychain(_keyPassword, legacyPassword);
      }
      await preferences.remove(_keyPassword);

      final legacyAuth = preferences.getString('userAuthInfo');
      if (!_secureValues.containsKey(_keySecureUserAuthInfo) &&
          legacyAuth != null &&
          legacyAuth.isNotEmpty) {
        await _writeKeychain(_keySecureUserAuthInfo, legacyAuth);
      }
      await preferences.remove('userAuthInfo');
    }

    final legacyConfig = preferences.getString('webdav_config');
    if (legacyConfig != null && legacyConfig.isNotEmpty) {
      try {
        final decoded = jsonDecode(legacyConfig);
        if (decoded is Map) {
          final config = Map<String, dynamic>.from(decoded);
          final password = config['password'];
          if (getWebDavPassword() == null &&
              config['rememberPassword'] == true &&
              password is String &&
              password.isNotEmpty) {
            await saveWebDavPassword(password);
          }
          config['password'] = '';
          await preferences.setString('webdav_config', jsonEncode(config));
        }
      } on FormatException catch (error, stackTrace) {
        await preferences.remove('webdav_config');
        FlutterError.reportError(FlutterErrorDetails(
          exception: error,
          stack: stackTrace,
          library: 'secure storage migration',
          context: ErrorDescription('migrating saved WebDAV settings'),
        ));
      }
    }
  }

  static Future<void> _writeKeychain(String key, String value) async {
    await _keychain.invokeMethod<void>('write', {'key': key, 'value': value});
    _secureValues[key] = value;
  }

  static Future<void> _deleteKeychain(String key) async {
    await _keychain.invokeMethod<void>('delete', key);
    _secureValues.remove(key);
  }

  static Future<void> saveWebDavPassword(String? password) async {
    if (Platform.isIOS) {
      if (password == null || password.isEmpty) {
        await _deleteKeychain(_keySecureWebDavPassword);
      } else {
        await _writeKeychain(_keySecureWebDavPassword, password);
      }
      return;
    }
    if (password == null || password.isEmpty) {
      await prefs?.remove(_keySecureWebDavPassword);
    } else {
      await prefs?.setString(_keySecureWebDavPassword, password);
    }
  }

  static String? getWebDavPassword() => Platform.isIOS
      ? _secureValues[_keySecureWebDavPassword]
      : prefs?.getString(_keySecureWebDavPassword);

  static void saveUserName(String userName){
    prefs?.setString(_keyUserName, userName);
  }
  static String? getUserName(){
    return prefs?.getString(_keyUserName);
  }
  static Future<void> savePassword(String password) async {
    if (Platform.isIOS) {
      if (password.isEmpty) {
        await _deleteKeychain(_keyPassword);
      } else {
        await _writeKeychain(_keyPassword, password);
      }
      await prefs?.remove(_keyPassword);
      return;
    }
    await prefs?.setString(_keyPassword, password);
  }
  static String? getPassword(){
    return Platform.isIOS ? _secureValues[_keyPassword] : prefs?.getString(_keyPassword);
  }
  static void saveRememberPassword(bool remember) {
    prefs?.setBool(_keyRememberPassword, remember);
  }
  static bool getRememberPassword() {
    return prefs?.getBool(_keyRememberPassword) ?? false;
  }

  static void saveServerScheme(String scheme) {
    final normalized = scheme.toLowerCase() == 'https' ? 'https' : 'http';
    prefs?.setString(_keyServerScheme, normalized);
  }
  static String getServerScheme() {
    final s = prefs?.getString(_keyServerScheme);
    return s?.toLowerCase() == 'http' ? 'http' : 'https';
  }

  static void saveServerAddress(String address) {
    final normalized = address
        .trim()
        .replaceFirst(RegExp(r'^https?://', caseSensitive: false), '')
        .replaceAll(RegExp(r'/*$'), '');
    prefs?.setString(_keyServerAddress, normalized);
  }
  static String? getServerAddress() {
    final s = prefs?.getString(_keyServerAddress);
    if (s == null || s.trim().isEmpty) return null;
    return s.trim();
  }
  static void saveSelectedLibrary(Library? librasyBean){
    prefs?.setString("selectedLibrary", jsonEncode(librasyBean));
  }
  static Library? getSelectedLibrary(){
    var json = prefs?.getString("selectedLibrary");
    if(json==null||json.isEmpty) {
      return null;
    }
    var bean = jsonDecode(json);
    if(bean==null){
      return null;
    }else{
      return Library.fromJson(bean);
    }
  }

  static void saveLastAllLibraries(LibraryItemsBean? libraryItemsBean){
    prefs?.setString("lastAllLibraryCached", jsonEncode(libraryItemsBean));
  }
  static AllLibrary? getLastAllLibraries(){
    var json = prefs?.getString("lastAllLibraryCached");
    if(json==null||json.isEmpty) {
      return null;
    }
    var bean = jsonDecode(json);
    if(bean==null){
      return null;
    }else{
      return AllLibrary.fromJson(bean);
    }
  }

  static Future<void> saveUserAuthInfo(String jsonEncode) async {
    if (Platform.isIOS) {
      if (jsonEncode.isEmpty) {
        await _deleteKeychain(_keySecureUserAuthInfo);
      } else {
        await _writeKeychain(_keySecureUserAuthInfo, jsonEncode);
      }
      await prefs?.remove('userAuthInfo');
    } else {
      await prefs?.setString("userAuthInfo", jsonEncode);
    }
    userAuthInfoBean = getUserAuthInfo();
  }

  static UserAuthorize? getUserAuthInfo() {
    if (userAuthInfoBean != null) {
      return userAuthInfoBean;
    }
    var json = Platform.isIOS
        ? _secureValues[_keySecureUserAuthInfo]
        : prefs?.getString("userAuthInfo");
    if (json == null || json.isEmpty) {
      return null;
    }
    var jmap = jsonDecode(json);
    if (jmap == null) {
      return null;
    } else {
      userAuthInfoBean = UserAuthorize.fromJson(Map<String, Object?>.from(jmap));
      return userAuthInfoBean;
    }
  }

  static Future<void> clearUserLoginInfo() async {
    userAuthInfoBean = null;
    if (Platform.isIOS) {
      await _deleteKeychain(_keySecureUserAuthInfo);
      await _deleteKeychain(_keyPassword);
    }
    await prefs?.remove("userAuthInfo");
    await prefs?.remove(_keyPassword);
    await prefs?.remove("selectedLibrary");
    await prefs?.remove("lastAllLibraryCached");
    // 保留最近用户名与服务器配置，方便下次登录；清空密码与记住密码状态。
    await prefs?.remove(_keyRememberPassword);
  }


  static void savePlaySpeed(double playSpeed){
    prefs?.setDouble("playSpeed", playSpeed);
  }
  static double getPlaySpeed(){
    return prefs?.getDouble("playSpeed")??1.0;
  }

  static const String _keyAppLanguage = 'app_language';

  /// 保存用户选择的界面语言标签（如 `zh_CN` / `en_US`）。
  /// 传入 `null` 或空字符串表示清除，启动时将跟随系统语言。
  static void saveAppLanguage(String? languageTag) {
    if (languageTag == null || languageTag.isEmpty) {
      prefs?.remove(_keyAppLanguage);
    } else {
      prefs?.setString(_keyAppLanguage, languageTag);
    }
  }

  /// 已保存的语言标签；未设置或已清除时为 `null`，启动时应使用系统语言逻辑。
  static String? getAppLanguage() {
    final s = prefs?.getString(_keyAppLanguage);
    if (s == null || s.isEmpty) return null;
    return s;
  }

  static const String _keyAppThemeColor = 'app_theme_color';

  static void saveAppThemeColor(int colorValue) {
    prefs?.setInt(_keyAppThemeColor, colorValue);
  }

  static int? getAppThemeColor() {
    return prefs?.getInt(_keyAppThemeColor);
  }

  static const String _keyAppDarkMode = 'app_dark_mode';

  static void saveAppDarkMode(bool dark) {
    prefs?.setBool(_keyAppDarkMode, dark);
  }

  static bool getDarkMode() {
    return prefs?.getBool(_keyAppDarkMode) ?? false;
  }

  static void saveSelectedMediaMatchProviderId(String? providerId) {
    if (providerId == null || providerId.trim().isEmpty) {
      prefs?.remove(_keySelectedMediaMatchProviderId);
      return;
    }
    prefs?.setString(_keySelectedMediaMatchProviderId, providerId.trim());
  }

  static String? getSelectedMediaMatchProviderId() {
    final id = prefs?.getString(_keySelectedMediaMatchProviderId);
    if (id == null || id.trim().isEmpty) return null;
    return id.trim();
  }

}