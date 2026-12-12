import 'dart:convert';

import 'package:audio_book/business/utils/sp_utils.dart';
import 'package:audio_book/business/webdav/webdav_api.dart';
import 'package:audio_book/business/webdav/webdav_models.dart';
import 'package:audio_book/business/webdav/webdav_skip.dart';

/// WebDAV 的本地持久化：服务器配置、收听进度、最近播放、封面位置、书架扫描结果。
/// 全部走全局 SharedPreferences。
class WebDavStore {
  WebDavStore._();

  static const String _keyConfig = 'webdav_config';
  static const String _progressPrefix = 'webdav_progress_';
  static const String _keyLastPlaying = 'webdav_last_playing';
  static const String _keyShelf = 'webdav_shelf';
  static const String _coverPrefix = 'webdav_cover_';
  static const String _keySleepStop = 'webdav_sleep_stop';

  /// 没勾「记住密码」时密码不落盘，但流媒体每次请求都要用它，所以本次运行期留在内存里。
  static String _sessionPassword = '';

  // ------------------------------------------------------------ 服务器配置

  static Future<void> saveConfig(WebDavConfig config) async {
    final previous = loadConfig();
    final sameAccount = previous != null &&
        previous.scheme == config.scheme &&
        previous.displayHost == config.displayHost &&
        previous.rootPath == config.rootPath &&
        previous.username == config.username;
    final password = config.password.isNotEmpty
        ? config.password
        : sameAccount
            ? previous.password
            : '';
    _sessionPassword = password;
    await SPUtils.saveWebDavPassword(
      config.rememberPassword ? password : null,
    );
    final storedConfig = config.toJson()..['password'] = '';
    await SPUtils.prefs?.setString(_keyConfig, jsonEncode(storedConfig));
  }

  static WebDavConfig? loadConfig() {
    final json = SPUtils.prefs?.getString(_keyConfig);
    if (json == null || json.isEmpty) return null;
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return null;
      var config = WebDavConfig.fromJson(Map<String, dynamic>.from(decoded));
      if (config.host.trim().isEmpty) return null;
      final password = config.rememberPassword
          ? SPUtils.getWebDavPassword() ?? ''
          : _sessionPassword;
      if (config.password != password) {
        config = WebDavConfig(
          scheme: config.scheme,
          host: config.host,
          port: config.port,
          rootPath: config.rootPath,
          username: config.username,
          password: password,
          rememberPassword: config.rememberPassword,
          insecureHttpConfirmed: config.insecureHttpConfirmed,
        );
      }
      return config;
    } catch (_) {
      return null;
    }
  }

  static Future<void> clearConfig() async {
    _sessionPassword = '';
    await SPUtils.saveWebDavPassword(null);
    await SPUtils.prefs?.remove(_keyConfig);
  }

  // ---------------------------------------------------------------- 进度

  static void saveProgress(WebDavProgress progress) {
    SPUtils.prefs?.setString(
      '$_progressPrefix${progress.bookPath}',
      jsonEncode(progress.toJson()),
    );
  }

  static WebDavProgress? loadProgress(String bookPath) {
    final json = SPUtils.prefs?.getString('$_progressPrefix$bookPath');
    if (json == null || json.isEmpty) return null;
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return null;
      return WebDavProgress.fromJson(Map<String, dynamic>.from(decoded));
    } catch (_) {
      return null;
    }
  }

  static void clearProgress(String bookPath) {
    SPUtils.prefs?.remove('$_progressPrefix$bookPath');
  }

  // ------------------------------------------------------------ 最近播放

  static void saveLastPlaying({required String bookPath, required String bookName}) {
    SPUtils.prefs?.setString(
      _keyLastPlaying,
      jsonEncode({
        'bookPath': bookPath,
        'bookName': bookName,
        'updatedAt': DateTime.now().toIso8601String(),
      }),
    );
  }

  /// 返回 `{bookPath, bookName}`；没有记录时为 null。
  static Map<String, String>? loadLastPlaying() {
    final json = SPUtils.prefs?.getString(_keyLastPlaying);
    if (json == null || json.isEmpty) return null;
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return null;
      final bookPath = (decoded['bookPath'] ?? '') as String;
      if (bookPath.isEmpty) return null;
      return {
        'bookPath': bookPath,
        'bookName': (decoded['bookName'] ?? '') as String,
      };
    } catch (_) {
      return null;
    }
  }

  static void clearLastPlaying() {
    SPUtils.prefs?.remove(_keyLastPlaying);
  }

  // ------------------------------------------------------ 睡眠定时停止

  /// 睡眠定时停下时记一笔：停在哪儿、定时是从哪儿开始的。只有最近这一次。
  static void saveSleepStop(WebDavSleepStop stop) {
    SPUtils.prefs?.setString(_keySleepStop, jsonEncode(stop.toJson()));
  }

  static WebDavSleepStop? loadSleepStop() {
    final json = SPUtils.prefs?.getString(_keySleepStop);
    if (json == null || json.isEmpty) return null;
    try {
      return WebDavSleepStop.fromJson(jsonDecode(json));
    } catch (_) {
      return null;
    }
  }

  static void clearSleepStop() {
    SPUtils.prefs?.remove(_keySleepStop);
  }

  // ---------------------------------------------------------- 跳过片头片尾

  static const String _skipPrefix = 'webdav_skip_';

  /// 某本书的「跳过片头片尾」设置；没设置过返回 null。
  static WebDavSkipSettings? loadSkip(String bookKey) {
    final json = SPUtils.prefs?.getString('$_skipPrefix$bookKey');
    if (json == null || json.isEmpty) return null;
    try {
      return WebDavSkipSettings.fromJson(jsonDecode(json));
    } catch (_) {
      return null;
    }
  }

  /// 两个开关都关着时直接清掉这条记录，不留死数据。
  static void saveSkip(String bookKey, WebDavSkipSettings settings) {
    if (settings.isEmpty) {
      clearSkip(bookKey);
      return;
    }
    SPUtils.prefs?.setString('$_skipPrefix$bookKey', jsonEncode(settings.toJson()));
  }

  static void clearSkip(String bookKey) => SPUtils.prefs?.remove('$_skipPrefix$bookKey');

  // ---------------------------------------------------------- 封面位置

  /// 记住某本书目录里封面文件的路径，之后书架直接取图，不用再列一次目录。
  /// 已确认书目录里没有封面图时存这个值，免得每次都去列目录。
  static const String noCover = '-';

  static void saveCoverHref(String bookPath, String hrefPath) {
    SPUtils.prefs?.setString('$_coverPrefix${WebDavApi.djb2Hex(bookPath)}', hrefPath);
  }

  static String? loadCoverHref(String bookPath) {
    final href = SPUtils.prefs?.getString('$_coverPrefix${WebDavApi.djb2Hex(bookPath)}');
    return href == null || href.isEmpty ? null : href;
  }

  static void clearCoverHref(String bookPath) {
    SPUtils.prefs?.remove('$_coverPrefix${WebDavApi.djb2Hex(bookPath)}');
  }

  // -------------------------------------------------------- 书架扫描结果

  static void saveShelf(String json) {
    SPUtils.prefs?.setString(_keyShelf, json);
  }

  static String? loadShelf() {
    final json = SPUtils.prefs?.getString(_keyShelf);
    return json == null || json.isEmpty ? null : json;
  }

  static void clearShelf() {
    SPUtils.prefs?.remove(_keyShelf);
  }
}
