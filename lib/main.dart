import 'dart:async';

import 'package:audio_book/C.dart';
import 'package:audio_book/TAG.dart';
import 'package:audio_book/business/audiobook_api/AudiobookshelfApi.dart';
import 'package:audio_book/business/events/play_error_event.dart';
import 'package:audio_book/business/events/play_status_event.dart';
import 'package:audio_book/business/login/login.dart';
import 'package:audio_book/business/player/player.dart';
import 'package:audio_book/business/webdav/webdav_cache_manager.dart';
import 'package:audio_book/business/webdav/webdav_library_page.dart';
import 'package:audio_book/business/webdav/webdav_playback.dart';
import 'package:audio_book/business/webdav/webdav_network.dart';
import 'package:audio_book/business/webdav/webdav_prefs.dart';
import 'package:audio_book/business/webdav/webdav_sleep_timer.dart';
import 'package:audio_book/business/webdav/webdav_store.dart';
import 'package:audio_book/business/utils/cahce_utils.dart';
import 'package:audio_book/business/utils/log_utils.dart';
import 'package:audio_book/business/utils/player_utils.dart';
import 'package:audio_book/business/utils/app_locale.dart';
import 'package:audio_book/business/utils/app_theme.dart';
import 'package:audio_book/business/utils/sp_utils.dart';
import 'package:audio_book/business/widgets/foot_header/music_footer.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:easy_refresh/easy_refresh.dart';
import 'package:event_bus/event_bus.dart';
import 'package:flutter/material.dart';
import 'package:flutter_awesome_logger/flutter_awesome_logger.dart';
import 'package:audio_service/audio_service.dart';
import 'package:get/get.dart' hide Trans;
import 'package:just_audio_background/just_audio_background.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:just_audio/just_audio.dart';
import 'business/events/play_position_event.dart';
import 'business/widgets/animated_play_button.dart';
import 'business/widgets/foot_header/music_header.dart';

EventBus eventBus = EventBus();
final player = AudioPlayer();
var playStatus = PlayButtonState.none;
final navigatorKey = GlobalKey<NavigatorState>();

/// 睡前自动睡眠定时：开始播放时如果处在设定时段内（支持跨午夜），且没有别的
/// 定时器在跑，就自动开一个。
void _maybeAutoSleepTimer() {
  try {
    if (!WebDavPrefs.autoSleepTimer) return;
    if (WebDavSleepTimer.isActive) return;
    if (WebDavPrefs.isWithinAutoSleepWindow(DateTime.now())) {
      WebDavSleepTimer.start(Duration(minutes: WebDavPrefs.autoSleepMinutes));
      LogUtils.log(TAG.PLAYER, 'auto sleep timer armed: ${WebDavPrefs.autoSleepMinutes}min');
    }
  } catch (e) {
    LogUtils.loge(TAG.PLAYER, 'auto sleep timer check failed: $e');
  }
}

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await EasyLocalization.ensureInitialized();
  eventBus = EventBus();
  WebDavCacheManager.bindEventBus(eventBus);
  // 必须先于第一次访问 [player]。后台播放和锁屏控制是在 AudioPlayer 构造时挂上去的，
  // 顺序反了播放器就只剩前台播放。
  await JustAudioBackground.init(androidNotificationChannelId: 'com.justlisten.listener', androidNotificationChannelName: 'Audio playback', androidNotificationOngoing: true);

  SPUtils.prefs = await SharedPreferences.getInstance();
  CacheUtils.prefs = await SharedPreferences.getInstance();
  await SPUtils.initializeSecureStorage();
  SPUtils.userAuthInfoBean = SPUtils.getUserAuthInfo();
  final savedServerAddress = SPUtils.getServerAddress();
  if (savedServerAddress != null && savedServerAddress.isNotEmpty) {
    C.setHost(
      scheme: SPUtils.getServerScheme(),
      serverAddress: savedServerAddress,
    );
  }
  AppTheme.initFromPrefs();
  await WebDavNetwork.init();
  // 要在 prefs 就绪之后，否则读到的永远是默认倍速。
  player.setSpeed(SPUtils.getPlaySpeed());

  /**
   * 监听播放进度
   */
  player.positionStream.listen((position) {
    try {
      var map = PlayerUtils.getCurrentExtraMap();
      if (map != null) {
        // 跳过片头片尾：按每本书的设置自动跳（WebDAV 和 Audiobookshelf 都生效）。
        WebDavPlayback.maybeAutoSkip(map, position);
        // WebDAV 源：进度写本地（WebDavStore），不与 Audiobookshelf 同步
        if (WebDavPlayback.handlePositionTick(map, position)) {
          return;
        }
        var playItemLibraryID = map["playItemLibraryID"] ?? "";
        var playItemMediaID = map["playItemMediaID"] ?? "";
        var fileIno = map["fileIno"] ?? "";
        var chapterStartDuration = map["chapterStartDuration"] as double;
        var currentSyncDuration = chapterStartDuration + position.inSeconds.toDouble();
        eventBus.fire(PlayPositionEvent(playItemID: playItemMediaID, playItemLibraryID: playItemLibraryID, fileIno: fileIno, chapterStartDuration: chapterStartDuration, mediaItem: PlayerUtils.getCurrentMediaItem(), currentSyncDuration: currentSyncDuration));
        AudiobookshelfApi().syncLibraryItemPlayDuration(playItemMediaID, fileIno, currentSyncDuration);
      }
    } catch (e) {
      LogUtils.loge(TAG.PLAYER, 'position tick failed: $e');
    }
  });
  player.playerStateStream.listen((state) {
    LogUtils.log(TAG.PLAYER_STATUS, "播放状态变更为：${player.playerState}");
    // WebDAV 源：暂停即落盘、恢复播放时按需回退、整本播完记「听完」
    WebDavPlayback.trackState(state);
    if (state.playing) {
      playStatus = PlayButtonState.playing;
      _maybeAutoSleepTimer();
    } else {
      switch (state.processingState) {
        case ProcessingState.idle:
          playStatus = PlayButtonState.none;
          break;
        case ProcessingState.loading:
          playStatus = PlayButtonState.loading;
          break;
        case ProcessingState.buffering:
          playStatus = PlayButtonState.loading;
          break;
        case ProcessingState.ready:
          playStatus = PlayButtonState.paused;
          break;
        case ProcessingState.completed:
          playStatus = PlayButtonState.none;
          break;
      }
    }
    eventBus.fire(PlayStatusEvent(state: playStatus));
  });
  // 加载/播放出错（401、断网、格式不支持）不能只停在转圈，要让界面知道。
  player.errorStream.listen((error) {
    LogUtils.loge(TAG.PLAYER, '播放出错 code=${error.code} index=${error.index}: ${error.message}');
    // WebDAV 的书：先自动恢复（断网等网络回来、偶发出错重新载入）。能处理的就不弹提示。
    if (WebDavPlayback.handleError(error)) return;
    eventBus.fire(PlayErrorEvent(error.message ?? ''));
  });
  WebDavSleepTimer.init(player);

  EasyRefresh.defaultHeaderBuilder = () => MusicHeader();
  EasyRefresh.defaultFooterBuilder = () => MusicFooter();

  // 把上次在听的书载入播放器（播不播看设置），然后清掉已听完的缓存。
  // 顺序不能反：清缓存要等网络、要扫目录，先做的话续播会被拖慢；而清理本来就
  // 跳过当前这本，晚一点做没有影响。
  unawaited(Future.microtask(_prepareWebDavOnLaunch));

  runApp(
    EasyLocalization(
      supportedLocales: AppLocale.supported,
      path: 'assets/translations',
      fallbackLocale: AppLocale.enUS,
      startLocale: _resolveStartLocale(),
      saveLocale: true,
      child: const MyApp(),
    ),
  );
}

Locale _resolveStartLocale() {
  final tag = SPUtils.getAppLanguage();
  if (tag == null || tag.isEmpty) {
    return AppLocale.fromPlatform();
  }
  final parsed = AppLocale.fromTag(tag);
  if (parsed != null && AppLocale.isSupportedLocale(parsed)) {
    return parsed;
  }
  return AppLocale.fromPlatform();
}

Future<void> _prepareWebDavOnLaunch() async {
  try {
    final lastBookPath = WebDavStore.loadLastPlaying()?['bookPath'];
    await WebDavPlayback.resumeLastOnLaunch(autoPlay: WebDavPrefs.resumeOnLaunch);
    await WebDavCacheManager.cleanupFinishedIfEnabled(exceptBookPath: lastBookPath);
  } catch (e) {
    LogUtils.loge(TAG.PLAYER, 'prepare on launch failed: $e');
  }
}

/// 主界面：配置过 WebDAV 就直接进书架，否则进 Audiobookshelf 登录页。
Widget _resolveHome() {
  if (WebDavStore.loadConfig() != null) {
    return const WebDavLibraryPage();
  }
  return const Login();
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> with WidgetsBindingObserver {
  StreamSubscription<bool>? _notificationClickSub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _notificationClickSub = AudioService.notificationClicked.listen((clicked) {
      if (!clicked) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        Get.to(() => const Player());
      });
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _notificationClickSub?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 退到后台、被系统回收之前把没落盘的进度补上：进度平时 5 秒存一次，
    // 被杀掉时最多丢 5 秒；这里补一下，就只丢最后一瞬间。
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      WebDavPlayback.flush();
    }
  }

  @override
  Widget build(BuildContext context) {
    // Keep a single stable [GetMaterialApp] / Navigator: wrapping the whole app in
    // [ValueListenableBuilder] and rebuilding [GetMaterialApp] on theme changes can
    // duplicate overlay GlobalKeys ([_OverlayEntryWidgetState]). Apply seed color
    // updates via [builder] + nested [Theme] instead. 深色模式走同一条路：只换嵌套的
    // Theme，不重建 GetMaterialApp。
    return FlutterAwesomeLogger(
      enabled: false,
      child: GetMaterialApp(
        title: 'Just Listen',
        navigatorKey: navigatorKey,
        localizationsDelegates: context.localizationDelegates,
        supportedLocales: context.supportedLocales,
        locale: context.locale,
        theme: AppTheme.buildTheme(AppTheme.currentColor.value),
        builder: (context, child) {
          return ValueListenableBuilder<Color>(
            valueListenable: AppTheme.currentColor,
            builder: (context, seedColor, _) {
              return ValueListenableBuilder<bool>(
                valueListenable: AppTheme.isDarkMode,
                builder: (context, dark, _) {
                  return Theme(
                    data: dark ? AppTheme.buildDarkTheme(seedColor) : AppTheme.buildTheme(seedColor),
                    child: child ?? const SizedBox.shrink(),
                  );
                },
              );
            },
          );
        },
        home: _resolveHome(),
      ),
    );
  }
}
