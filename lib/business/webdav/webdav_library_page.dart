import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:audio_book/business/utils/log_utils.dart';
import 'package:audio_book/business/utils/sp_utils.dart';
import 'package:audio_book/business/utils/toast_utils.dart';
import 'package:audio_book/business/webdav/webdav_api.dart';
import 'package:audio_book/business/webdav/webdav_book_detail_page.dart';
import 'package:audio_book/business/webdav/webdav_cache_manager.dart';
import 'package:audio_book/business/webdav/webdav_config_page.dart';
import 'package:audio_book/business/webdav/webdav_folder_browse_page.dart';
import 'package:audio_book/business/webdav/webdav_metadata.dart';
import 'package:audio_book/business/webdav/webdav_models.dart';
import 'package:audio_book/business/webdav/webdav_network.dart';
import 'package:audio_book/business/webdav/webdav_network_ui.dart';
import 'package:audio_book/business/webdav/webdav_playback.dart';
import 'package:audio_book/business/webdav/webdav_store.dart';
import 'package:audio_book/business/webdav/webdav_ui.dart';
import 'package:audio_book/business/events/play_status_event.dart';
import 'package:audio_book/business/login/login.dart';
import 'package:audio_book/business/player/player.dart';
import 'package:audio_book/business/widgets/animated_play_button.dart';
import 'package:audio_book/main.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:easy_refresh/easy_refresh.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart' hide Trans;
import 'package:just_audio/just_audio.dart' show ProcessingState;

/// 书架上的一本书。
class ShelfBook {
  const ShelfBook({required this.path, required this.name, required this.section});

  /// 规范路径（已解码、以 / 开头、不带末尾斜杠）。
  final String path;
  final String name;

  /// 所属分类：一级文件夹名。书直接挂在根目录时就是书名。
  final String section;

  Map<String, dynamic> toJson() => {'p': path, 'n': name, 's': section};

  static ShelfBook? fromJson(Object? json) {
    if (json is! Map) return null;
    final path = json['p'];
    final name = json['n'];
    if (path is! String || name is! String || path.isEmpty || name.isEmpty) return null;
    return ShelfBook(path: path, name: name, section: json['s'] is String ? json['s'] as String : name);
  }
}

/// WebDAV 书架页（配置过服务器后就是 App 的首页）。
///
/// 「书架」：自动发现两级的书——一级目录里有音频就是一本书，否则它的子文件夹各是一本——
/// 按一级目录分组。扫描结果存在本地，下次打开先显示上次的，再后台增量刷新。
/// 「文件夹」：目录树逐级浏览。
class WebDavLibraryPage extends StatefulWidget {
  const WebDavLibraryPage({super.key});

  @override
  State<WebDavLibraryPage> createState() => _WebDavLibraryPageState();
}

class _WebDavLibraryPageState extends State<WebDavLibraryPage> {
  static const String _keyViewMode = 'webdav_view_mode';

  /// 一级目录超过这个数就不逐个下钻确认。每个目录都要单独发一次请求，经网盘代理一次
  /// 一两秒，几百个会扫上很久；这种结构直接把一级目录都当书，详情页发现没音频会提示
  /// 去文件夹视图。
  static const int _maxDrillDown = 40;
  static const int _scanConcurrency = 6;

  /// 书格下方两行标题 + 一行副标题 + 细进度条的高度。
  static const double _tileTextHeight = 74;
  static const double _tileGap = 14;

  WebDavConfig? _config;
  late bool _folderView;
  bool _loading = false;
  bool _searching = false;

  /// 书架是上次扫描的结果、而且这次没扫下来。只在扫描失败时才亮，
  /// 启动时「先显示上次的结果、后台重扫」不算。
  bool _stale = false;
  bool _restoredFromDisk = false;
  int _scanDone = 0;
  int _scanTotal = 0;

  /// 第一次扫描就失败、又没有可显示的书架时的原因。
  String? _error;
  List<ShelfBook> _books = const [];

  /// 一级目录 → `book` / `cat`。记住以后，书架每次刷新只需给分类目录发请求。
  final Map<String, String> _topKinds = {};
  String _filter = '';
  bool _sortByRecent = false;

  /// 上次在文件夹视图停到的目录，切到书架再切回来时还停在那儿。
  String _folderPath = '/';

  StreamSubscription<PlayStatusEvent>? _statusSub;
  StreamSubscription<WebDavCacheEvent>? _cacheSub;
  Timer? _playingTicker;
  DateTime _lastRefresh = DateTime.fromMillisecondsSinceEpoch(0);

  /// 正在列目录、还没进下载队列的书，防止重复点「缓存」。
  final Set<String> _pendingDownloads = {};

  /// 续听卡片正在备清单：列目录要等网络，这期间连点不要载入两次。
  bool _continuing = false;

  // 行数据缓存：build 里不重复读 SharedPreferences + 解析 JSON。
  final Map<String, WebDavProgress?> _progressCache = {};
  final Map<String, WebDavMeta?> _metaCache = {};
  final Map<String, int> _cacheCountMap = {};

  /// 整本都缓存好了的书。
  final Set<String> _cacheComplete = {};
  Map<String, String>? _lastPlaying;
  WebDavProgress? _lastProgress;

  @override
  void initState() {
    super.initState();
    _folderView = SPUtils.prefs?.getString(_keyViewMode) == 'folders';
    _config = WebDavStore.loadConfig();
    final needsHttpConfirmation = _config?.scheme == WebDavConfig.schemeHttp &&
        _config?.insecureHttpConfirmed != true;
    if (_config == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _openConfigFirstTime());
    } else if (needsHttpConfirmation) {
      _restoreShelf();
      WidgetsBinding.instance.addPostFrameCallback((_) => _openSettings());
    } else {
      _restoreShelf();
      unawaited(_refreshCacheCounts());
      unawaited(_scanBooks());
    }
    _syncPlayingTicker(player.playing);
    _statusSub = eventBus.on<PlayStatusEvent>().listen((event) {
      final playing = event.state == PlayButtonState.playing;
      _syncPlayingTicker(playing);
      if (!playing) _refreshSoon();
    });
    _cacheSub = eventBus.on<WebDavCacheEvent>().listen((event) {
      if (!mounted) return;
      if (event.finished) {
        unawaited(_refreshCacheCounts());
      } else {
        setState(() => _cacheCountMap[event.bookPath] = event.done);
      }
    });
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    _cacheSub?.cancel();
    _playingTicker?.cancel();
    super.dispose();
  }

  Future<void> _openConfigFirstTime() async {
    if (!mounted) return;
    ToastUtils.showError(context, 'webdav.config_missing'.tr());
    await Get.to<bool>(() => const WebDavConfigPage());
    if (!mounted) return;
    _config = WebDavStore.loadConfig();
    if (_config != null) {
      unawaited(_scanBooks(force: true));
    } else {
      Get.back();
    }
  }

  // ---------------------------------------------------------- 行数据刷新

  /// 播放中每 5 秒、以及每次回到这一页时刷新进度/封面。两秒内不重复刷新。
  void _syncPlayingTicker(bool playing) {
    if (playing) {
      _playingTicker ??= Timer.periodic(const Duration(seconds: 5), (_) => _refreshSoon());
    } else {
      _playingTicker?.cancel();
      _playingTicker = null;
    }
  }

  void _refreshSoon() {
    if (!mounted) return;
    if (DateTime.now().difference(_lastRefresh).inSeconds < 2) return;
    _refreshRowCaches();
  }

  void _refreshRowCaches() {
    if (!mounted) return;
    _lastRefresh = DateTime.now();
    _progressCache
      ..clear()
      ..addAll({for (final book in _books) book.path: WebDavStore.loadProgress(book.path)});
    _metaCache
      ..clear()
      ..addAll({for (final book in _books) book.path: WebDavMetadata.load(book.path)});
    final last = WebDavStore.loadLastPlaying();
    final bookPath = last?['bookPath'];
    _lastPlaying = last;
    _lastProgress = bookPath == null ? null : WebDavStore.loadProgress(bookPath);
    setState(() {});
  }

  Future<void> _refreshCacheCounts() async {
    final cached = await WebDavCacheManager.listCachedBooks();
    if (!mounted) return;
    setState(() {
      _cacheCountMap
        ..clear()
        ..addAll({for (final book in cached) book.bookPath: book.fileCount});
      _cacheComplete
        ..clear()
        ..addAll({for (final book in cached) if (book.isComplete) book.bookPath});
    });
  }

  // ---------------------------------------------------------- 书架扫描

  void _restoreShelf() {
    final json = WebDavStore.loadShelf();
    if (json == null || json.isEmpty) return;
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return;
      final books = decoded['books'];
      if (books is! List) return;
      final restored = <ShelfBook>[];
      for (final item in books) {
        final book = ShelfBook.fromJson(item);
        if (book != null) restored.add(book);
      }
      final tops = decoded['top'];
      if (tops is Map) {
        tops.forEach((key, value) {
          if (key is String && value is String) _topKinds[key] = value;
        });
      }
      _books = restored;
      _restoredFromDisk = restored.isNotEmpty;
      _refreshRowCaches();
    } catch (e) {
      LogUtils.loge('WEBDAV', 'restore shelf failed: $e');
    }
  }

  Future<void> _scanBooks({bool force = false}) async {
    final config = _config;
    if (config == null || _loading) return;
    setState(() {
      _loading = true;
      _error = null;
      _scanDone = 0;
      _scanTotal = 0;
    });
    try {
      final api = WebDavApi(config);
      final root = await WebDavDirCache.list(api, '/', force: force);
      final topDirs = root.where((entry) => entry.isCollection).toList(growable: false);
      if (!mounted) return;
      setState(() => _scanTotal = topDirs.length);
      final books = <ShelfBook>[];
      final kinds = <String, String>{};

      if (topDirs.length > _maxDrillDown) {
        for (final top in topDirs) {
          books.add(ShelfBook(path: top.hrefPath, name: top.name, section: top.name));
        }
      } else {
        var next = 0;
        Future<void> worker() async {
          while (true) {
            final index = next++;
            if (index >= topDirs.length) break;
            final top = topDirs[index];
            final resolved = await _resolveTop(api, top, force: force);
            books.addAll(resolved.$1);
            kinds[top.hrefPath] = resolved.$2;
            if (mounted) setState(() => _scanDone++);
          }
        }

        await Future.wait([for (var i = 0; i < _scanConcurrency; i++) worker()]);
      }
      books.sort(_compareBooks);
      if (!mounted) return;
      setState(() {
        _books = books;
        _topKinds
          ..clear()
          ..addAll(kinds);
        _loading = false;
        _stale = false;
        _restoredFromDisk = false;
      });
      _refreshRowCaches();
      BookCover.resetFailures();
      WebDavStore.saveShelf(jsonEncode({
        'at': DateTime.now().toIso8601String(),
        'top': kinds,
        'books': books.map((book) => book.toJson()).toList(),
      }));
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _stale = _restoredFromDisk && _books.isNotEmpty;
        if (_books.isEmpty) _error = e is WebDavException ? e.message : e.toString();
      });
    }
  }

  /// 弄清一个一级目录是「书」还是「分类」，返回（它下面的书, 类型）。
  Future<(List<ShelfBook>, String)> _resolveTop(
    WebDavApi api,
    WebDavEntry top, {
    required bool force,
  }) async {
    final known = _topKinds[top.hrefPath];
    // 上次确认是书的不再列目录：书架每次刷新只给分类目录发请求。
    if (known == 'book' && !force) return (_booksOf(top, [top]), 'book');
    try {
      final children = await WebDavDirCache.list(api, top.hrefPath, force: force);
      if (children.any(WebDavPlayback.isAudioEntry)) return (_booksOf(top, [top]), 'book');
      return (_booksOf(top, children.where((child) => child.isCollection)), 'cat');
    } on WebDavException {
      // 这个目录这次列不出来：沿用上次的判定和上次扫到的书，不让一个分类拖垮整个书架。
      final previous = [
        for (final book in _books)
          if (book.section == top.name && book.path != top.hrefPath) book,
      ];
      if (known == 'cat' || (known == null && previous.isNotEmpty)) return (previous, 'cat');
      return (_booksOf(top, [top]), 'book');
    }
  }

  static List<ShelfBook> _booksOf(WebDavEntry top, Iterable<WebDavEntry> entries) {
    return [
      for (final entry in entries) ShelfBook(path: entry.hrefPath, name: entry.name, section: top.name),
    ];
  }

  static int _compareBooks(ShelfBook a, ShelfBook b) {
    final bySection = WebDavApi.compareNatural(a.section, b.section);
    return bySection != 0 ? bySection : WebDavApi.compareNatural(a.name, b.name);
  }

  // ---------------------------------------------------------- 过滤 / 排序

  bool get _isFiltering => _filter.trim().isNotEmpty || _sortByRecent;

  String _titleOf(ShelfBook book) {
    final title = _metaCache[book.path]?.title ?? '';
    return title.isNotEmpty ? title : book.name;
  }

  List<ShelfBook> _filtered() {
    final keyword = _filter.trim().toLowerCase();
    var list = _books;
    if (keyword.isNotEmpty) {
      list = [
        for (final book in _books)
          if (_matches(book, keyword)) book,
      ];
    }
    if (_sortByRecent) {
      list = [...list]..sort((a, b) => _lastPlayedTs(b) - _lastPlayedTs(a));
    }
    return list;
  }

  bool _matches(ShelfBook book, String keyword) {
    if (book.name.toLowerCase().contains(keyword)) return true;
    final meta = _metaCache[book.path];
    return (meta?.title ?? '').toLowerCase().contains(keyword) ||
        (meta?.author ?? '').toLowerCase().contains(keyword);
  }

  int _lastPlayedTs(ShelfBook book) {
    return DateTime.tryParse(_progressCache[book.path]?.updatedAt ?? '')?.millisecondsSinceEpoch ?? 0;
  }

  // ---------------------------------------------------------- 操作

  Future<void> _push(Widget page) async {
    await Get.to<void>(() => page);
    _refreshRowCaches();
    unawaited(_refreshCacheCounts());
  }

  Future<void> _openSettings() async {
    final previousBaseUrl = _config?.baseUrl;
    await Get.to<void>(() => const WebDavConfigPage());
    if (!mounted) return;
    _config = WebDavStore.loadConfig();
    if (_config == null) {
      // 解除了 WebDAV 配置：这一页是首页就整栈换成登录页，否则退回上一个页面。
      if (ModalRoute.of(context)?.isFirst == true) {
        await Get.offAll<void>(() => const Login());
      } else {
        Navigator.of(context).popUntil((route) => route.isFirst);
      }
      return;
    }
    if (_config!.scheme == WebDavConfig.schemeHttp &&
        !_config!.insecureHttpConfirmed) {
      return;
    }
    if (previousBaseUrl != _config!.baseUrl) {
      // 换了服务器：目录缓存和旧书架都不能用了。
      WebDavDirCache.clear();
      _topKinds.clear();
      _folderPath = '/';
      setState(() {
        _books = const [];
        _stale = false;
        _restoredFromDisk = false;
      });
    }
    unawaited(_scanBooks(force: true));
  }

  Future<void> _openBook(ShelfBook book) async {
    final config = _config;
    if (config == null) return;
    await _push(WebDavBookDetailPage(config: config, bookPath: book.path, bookName: book.name));
  }

  /// 继续上次在听的书：已经在播放器里就直接播，否则备好清单重新载入。
  Future<void> _continueLastPlaying() async {
    final config = _config;
    final bookPath = _lastPlaying?['bookPath'];
    if (config == null || bookPath == null || _continuing) return;
    final loaded = WebDavPlayback.nowPlaying();
    // 出错后的队列是空的（空闲态），不能直接 play，要走下面重新载入。
    if (loaded != null && loaded.bookPath == bookPath && player.processingState != ProcessingState.idle) {
      if (WebDavStore.loadProgress(bookPath)?.isFinished == true) {
        await WebDavPlayback.seekTo(0);
      }
      unawaited(player.play());
      await _push(const Player());
      return;
    }
    _continuing = true;
    try {
      final prepared = await WebDavPlayback.prepareResume(config, bookPath);
      if (!mounted) return;
      if (prepared.files.isEmpty) {
        ToastUtils.showError(context, 'webdav.no_audio'.tr());
        return;
      }
      // 移动网络下、这本书还有没缓存的集：先问一句再放。
      if (!await confirmCellularPlayback(context, uncached: prepared.files.length - prepared.cachedCount)) return;
      final result = await WebDavPlayback.play(
        config: config,
        bookPath: bookPath,
        bookName: _lastPlaying?['bookName'] ?? WebDavHref.nameOf(bookPath),
        audioFiles: prepared.files,
        resume: true,
        partialList: prepared.partial,
      );
      if (result != WebDavPlayResult.ok || !mounted) return;
      _refreshRowCaches();
      await _push(const Player());
    } catch (e) {
      if (!mounted) return;
      ToastUtils.showError(context, e is WebDavException ? e.message : 'webdav.play_failed'.tr());
    } finally {
      _continuing = false;
    }
  }

  /// 睡眠定时停下来的那一次：回到定时开始的地方重听。
  Future<void> _backToSleepStart() async {
    final ok = await WebDavPlayback.restartFromSleepStop();
    if (!ok) {
      if (mounted) ToastUtils.showError(context, 'webdav.play_failed'.tr());
      return;
    }
    if (!mounted) return;
    _refreshRowCaches();
    await _push(const Player());
  }

  Future<void> _downloadBook(ShelfBook book) async {
    final config = _config;
    if (config == null || _pendingDownloads.contains(book.path)) return;
    if (WebDavCacheManager.isDownloading(book.path)) return;
    setState(() => _pendingDownloads.add(book.path));
    try {
      // 整本书的清单（多碟、上下册的书会把子文件夹连起来），不是只看第一层。
      final playlist = await WebDavPlayback.listBookPlaylist(config, book.path).timeout(const Duration(seconds: 15));
      if (!mounted) return;
      if (playlist.isEmpty) {
        ToastUtils.showError(context, 'webdav.no_audio'.tr());
        return;
      }
      var bytes = 0;
      var known = true;
      for (final file in playlist.files) {
        final length = file.contentLength;
        if (length == null || length <= 0) {
          known = false;
        } else {
          bytes += length;
        }
      }
      // 移动网络下手动缓存：问一句要用多少流量。
      if (!await confirmCellularDownload(context, bytes: known ? bytes : null)) return;
      WebDavCacheManager.downloadBook(
        config: config,
        bookPath: book.path,
        bookName: book.name,
        files: playlist.files,
        manual: true,
      );
      if (!mounted) return;
      ToastUtils.showSuccess(context, 'webdav.downloading'.tr());
    } catch (e) {
      if (!mounted) return;
      ToastUtils.showError(context, e is WebDavException ? e.message : 'webdav.play_failed'.tr());
    } finally {
      if (mounted) setState(() => _pendingDownloads.remove(book.path));
    }
  }

  Future<void> _clearBookCache(ShelfBook book) async {
    final playingPath = WebDavPlayback.nowPlaying()?.bookPath;
    if (playingPath == book.path) {
      await _showPlayingBookWarning();
      if (!mounted) return;
    }
    final ok = await WebDavCacheManager.deleteBook(book.path);
    if (!mounted) return;
    if (ok) {
      ToastUtils.showSuccess(context, 'webdav.deleted'.tr());
    } else {
      ToastUtils.showError(context, 'webdav.delete_failed'.tr());
    }
    await _refreshCacheCounts();
  }

  /// 正在播放的书清了缓存，之后切到没缓存的集会失败，先说一声。
  Future<void> _showPlayingBookWarning() => showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          content: Text('webdav.delete_playing_warning'.tr()),
          actions: [
            TextButton(onPressed: () => Navigator.of(dialogContext).pop(), child: Text('webdav.confirm'.tr())),
          ],
        ),
      );

  Future<void> _showBookActions(ShelfBook book) async {
    final config = _config;
    if (config == null) return;
    final downloading = _pendingDownloads.contains(book.path) || WebDavCacheManager.isDownloading(book.path);
    await showAppActionSheet(
      context,
      title: _titleOf(book),
      actions: [
        AppSheetAction(icon: Icons.menu_book_outlined, label: 'webdav.open_detail'.tr(), onTap: () => _openBook(book)),
        if (downloading)
          AppSheetAction(
            icon: Icons.close_rounded,
            label: 'webdav.cancel_download'.tr(),
            color: AppUi.danger(context),
            onTap: () {
              WebDavCacheManager.cancelDownload(book.path);
              _refreshRowCaches();
            },
          )
        else
          AppSheetAction(icon: Icons.download_rounded, label: 'webdav.cache_all'.tr(), onTap: () => _downloadBook(book)),
        if ((_cacheCountMap[book.path] ?? 0) > 0)
          AppSheetAction(
            icon: Icons.delete_outline_rounded,
            label: 'webdav.action_clear_cache'.tr(),
            color: AppUi.danger(context),
            onTap: () => _clearBookCache(book),
          ),
      ],
    );
  }

  void _setFolderView(bool folderView) {
    setState(() {
      _folderView = folderView;
      _searching = false;
      _filter = '';
    });
    SPUtils.prefs?.setString(_keyViewMode, folderView ? 'folders' : 'books');
  }

  // ---------------------------------------------------------- 界面

  @override
  Widget build(BuildContext context) {
    final config = _config;
    return Scaffold(
      backgroundColor: AppUi.pageBackground(context),
      appBar: _buildAppBar(context),
      body: config == null
          ? const SizedBox.shrink()
          : Column(
              children: [
                // 没网时网络状态条已经说明了情况，不再叠一条「上次扫描结果」。
                if (_stale && !WebDavNetwork.isOffline) _buildStaleBanner(context),
                WebDavNetworkBanner(onRetry: () => _scanBooks(force: true)),
                Expanded(
                  child: _folderView
                      ? WebDavFolderBrowsePage(
                          // 换了服务器就把旧页面整个换掉，不然它还停在上一台服务器的目录上。
                          key: ValueKey<String>(config.baseUrl),
                          config: config,
                          embedded: true,
                          initialPath: _folderPath,
                          onPathChanged: (path) => _folderPath = path,
                        )
                      : _buildShelf(context),
                ),
              ],
            ),
      bottomNavigationBar: const WebDavMiniPlayer(),
    );
  }

  PreferredSizeWidget _buildAppBar(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return AppBar(
      backgroundColor: AppUi.pageBackground(context),
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      titleSpacing: AppUi.gutter,
      title: _searching
          ? TextField(
              autofocus: true,
              textInputAction: TextInputAction.search,
              onChanged: (value) => setState(() => _filter = value),
              cursorColor: primary,
              style: TextStyle(fontSize: 15, color: AppUi.textPrimary(context)),
              decoration: InputDecoration(
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(vertical: 10),
                hintText: 'webdav.search_hint'.tr(),
                hintStyle: TextStyle(color: AppUi.textTertiary(context)),
                border: InputBorder.none,
              ),
            )
          : Text(
              'webdav.title'.tr(),
              style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700, color: AppUi.textPrimary(context)),
            ),
      actions: [
        if (_searching)
          IconButton(
            tooltip: 'webdav.cancel'.tr(),
            icon: Icon(Icons.close_rounded, color: AppUi.textSecondary(context)),
            onPressed: () => setState(() {
              _searching = false;
              _filter = '';
            }),
          )
        else ...[
          IconButton(
            tooltip: 'webdav.search_hint'.tr(),
            style: IconButton.styleFrom(backgroundColor: AppUi.tint(context, primary)),
            icon: Icon(Icons.search_rounded, color: AppUi.textPrimary(context)),
            onPressed: () => setState(() => _searching = true),
          ),
          if (!_folderView)
            IconButton(
              tooltip: _sortByRecent ? 'webdav.sort_recent'.tr() : 'webdav.sort_name'.tr(),
              style: IconButton.styleFrom(backgroundColor: _sortByRecent ? AppUi.tint(context, primary) : Colors.transparent),
              icon: Icon(_sortByRecent ? Icons.schedule_rounded : Icons.sort_by_alpha_rounded, color: AppUi.textPrimary(context)),
              onPressed: () => setState(() => _sortByRecent = !_sortByRecent),
            ),
          IconButton(
            tooltip: 'webdav.config_title'.tr(),
            style: IconButton.styleFrom(backgroundColor: Colors.transparent),
            icon: Icon(Icons.settings_rounded, color: AppUi.textPrimary(context)),
            onPressed: _openSettings,
          ),
        ],
        const SizedBox(width: 6),
      ],
      bottom: _loading
          ? const PreferredSize(
              preferredSize: Size.fromHeight(2),
              child: LinearProgressIndicator(minHeight: 2, backgroundColor: Colors.transparent),
            )
          : null,
    );
  }

  Widget _buildStaleBanner(BuildContext context) {
    final color = AppUi.warning(context);
    return Material(
      color: AppUi.tint(context, color, 0.16),
      child: Padding(
        padding: const EdgeInsets.only(left: 16),
        child: Row(
          children: [
            Icon(Icons.cloud_off_outlined, size: 16, color: color),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'webdav.offline_stale'.tr(),
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: color),
              ),
            ),
            TextButton(
              onPressed: () => _scanBooks(force: true),
              child: Text('webdav.retry'.tr(), style: TextStyle(fontWeight: FontWeight.w600, color: color)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildShelf(BuildContext context) {
    if (_books.isEmpty) {
      return _loading
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const SizedBox(
                    width: 120,
                    child: ClipRRect(
                      borderRadius: BorderRadius.all(Radius.circular(3)),
                      child: LinearProgressIndicator(minHeight: 5),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Text(
                    _scanTotal > 0
                        ? '${'webdav.scanning'.tr()} $_scanDone/$_scanTotal'
                        : 'webdav.scanning'.tr(),
                    style: TextStyle(fontSize: 13, color: AppUi.textSecondary(context)),
                  ),
                ],
              ),
            )
          : AppStateView(
              icon: Icons.cloud_off_outlined,
              message: _error ?? 'webdav.empty_books'.tr(),
              actionLabel: 'webdav.retry'.tr(),
              onAction: () => _scanBooks(force: true),
            );
    }
    return EasyRefresh(
      onRefresh: () => _scanBooks(force: true),
      child: CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: _isFiltering ? _buildResultSlivers(context) : _buildShelfSlivers(context),
      ),
    );
  }

  List<Widget> _buildShelfSlivers(BuildContext context) {
    final sections = <String, List<ShelfBook>>{};
    for (final book in _books) {
      sections.putIfAbsent(book.section, () => <ShelfBook>[]).add(book);
    }
    final slivers = <Widget>[
      SliverToBoxAdapter(child: _buildContinueCard(context)),
      SliverToBoxAdapter(child: _buildViewSwitch(context)),
    ];
    sections.forEach((section, books) {
      slivers.add(
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(AppUi.gutter, 20, AppUi.gutter, 10),
            child: AppSectionTitle(section, trailing: '${books.length}'),
          ),
        ),
      );
      slivers.add(SliverToBoxAdapter(child: _buildSectionGrid(context, books)));
    });
    slivers.add(const SliverToBoxAdapter(child: SizedBox(height: 24)));
    return slivers;
  }

  /// 一个分类：横向滚动的两行书格，一屏大约 6 本，左右滑看这个分类的其它书。
  Widget _buildSectionGrid(BuildContext context, List<ShelfBook> books) {
    const tileWidth = 116.0;
    final rows = books.length == 1 ? 1 : 2;
    final cellHeight = tileWidth * 4 / 3 + _tileTextHeight;
    return SizedBox(
      height: cellHeight * rows + _tileGap * (rows - 1),
      child: GridView.builder(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: AppUi.gutter),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: rows,
          mainAxisExtent: tileWidth,
          mainAxisSpacing: _tileGap,
          crossAxisSpacing: _tileGap,
          childAspectRatio: tileWidth / cellHeight,
        ),
        itemCount: books.length,
        itemBuilder: (context, index) => _buildTile(context, books[index]),
      ),
    );
  }

  /// 搜索或按最近收听时：所有结果排成纵向网格。
  List<Widget> _buildResultSlivers(BuildContext context) {
    final results = _filtered();
    final tileWidth = (MediaQuery.sizeOf(context).width - AppUi.gutter * 2 - _tileGap * 2) / 3;
    return [
      SliverToBoxAdapter(child: _buildContinueCard(context)),
      SliverToBoxAdapter(child: _buildViewSwitch(context)),
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(AppUi.gutter, 20, AppUi.gutter, 12),
          child: AppSectionTitle(
            _filter.trim().isEmpty ? 'webdav.sort_recent'.tr() : 'webdav.search_result_count'.tr(namedArgs: {'n': '${results.length}'}),
          ),
        ),
      ),
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: AppUi.gutter),
        sliver: SliverGrid.builder(
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: 3,
            mainAxisSpacing: _tileGap,
            crossAxisSpacing: _tileGap,
            mainAxisExtent: tileWidth * 4 / 3 + _tileTextHeight,
          ),
          itemCount: results.length,
          itemBuilder: (context, index) => _buildTile(context, results[index]),
        ),
      ),
      if (results.isEmpty)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 56),
            child: Center(
              child: Text('webdav.search_empty'.tr(), style: TextStyle(fontSize: 14, color: AppUi.textSecondary(context))),
            ),
          ),
        ),
      const SliverToBoxAdapter(child: SizedBox(height: 24)),
    ];
  }

  Widget _buildTile(BuildContext context, ShelfBook book) {
    final config = _config;
    final meta = _metaCache[book.path];
    final progress = _progressCache[book.path];
    final cachedCount = _cacheCountMap[book.path] ?? 0;
    final pending = _pendingDownloads.contains(book.path);
    final downloading = pending || WebDavCacheManager.isDownloading(book.path);
    final author = meta?.author ?? '';

    final Widget? status;
    if (downloading) {
      status = AppChip(
        pending ? 'webdav.downloading'.tr() : '${'webdav.cached_count'.tr()} $cachedCount',
        color: AppUi.warning(context),
        icon: Icons.downloading_rounded,
      );
    } else if (cachedCount > 0) {
      status = AppChip(
        _cacheComplete.contains(book.path)
            ? 'webdav.cache_done'.tr()
            : '${'webdav.cached_count'.tr()} $cachedCount',
        color: AppUi.success(context),
      );
    } else {
      status = null;
    }

    final String subtitle;
    final double? fraction;
    if (progress == null) {
      subtitle = author;
      fraction = null;
    } else if (progress.isFinished) {
      subtitle = 'webdav.finished'.tr();
      fraction = 1;
    } else {
      subtitle = '${'webdav.file_short'.tr()} ${_currentIndex(progress) + 1}/${progress.fileCount} · ${AppUi.formatSeconds(progress.positionInFile)}';
      fraction = progress.fraction;
    }

    return _BookTile(
      title: _titleOf(book),
      subtitle: subtitle,
      fraction: fraction,
      status: status,
      playing: WebDavPlayback.nowPlaying()?.bookPath == book.path && player.playing,
      cover: BookCover(
        bookPath: book.path,
        config: config,
        metaCoverUrl: meta?.coverUrl ?? '',
        label: _titleOf(book),
        radius: 12,
      ),
      onTap: () => _openBook(book),
      onLongPress: () => _showBookActions(book),
    );
  }

  /// 进度里的下标是当时播放列表的下标；离线子集列表会越界，显示时夹一下。
  int _currentIndex(WebDavProgress progress) {
    final index = progress.fileIndex;
    if (index < 0) return 0;
    return index >= progress.fileCount ? math.max(0, progress.fileCount - 1) : index;
  }

  Widget _buildContinueCard(BuildContext context) {
    final last = _lastPlaying;
    final bookPath = last?['bookPath'];
    if (last == null || bookPath == null || bookPath.isEmpty) return const SizedBox.shrink();
    final config = _config;
    if (config == null) return const SizedBox.shrink();

    final bookName = last['bookName'] ?? WebDavHref.nameOf(bookPath);
    final meta = WebDavMetadata.load(bookPath);
    final title = meta != null && meta.title.isNotEmpty ? meta.title : bookName;
    final progress = _lastProgress;
    final finished = progress?.isFinished == true;
    // 睡眠定时停在半夜里、还没接着听过：卡片上说明停在了几点，并给一个「回到定时开始处」。
    final sleepStop = finished ? null : WebDavPlayback.sleepStopOf(bookPath);
    final stoppedAt = sleepStop?.stoppedTime;
    final now = DateTime.now();
    final stoppedToday = stoppedAt != null &&
        stoppedAt.year == now.year &&
        stoppedAt.month == now.month &&
        stoppedAt.day == now.day;
    final sleepLine = stoppedAt == null
        ? 'webdav.sleep_stopped_at'.tr(namedArgs: {'time': ''})
        : stoppedToday
            ? 'webdav.sleep_stopped_at'.tr(namedArgs: {
                'time': '${stoppedAt.hour.toString().padLeft(2, '0')}:${stoppedAt.minute.toString().padLeft(2, '0')}',
              })
            : 'webdav.sleep_stopped_on'.tr(namedArgs: {
                'time': '${stoppedAt.month.toString().padLeft(2, '0')}-${stoppedAt.day.toString().padLeft(2, '0')} '
                    '${stoppedAt.hour.toString().padLeft(2, '0')}:${stoppedAt.minute.toString().padLeft(2, '0')}',
              });
    final line = finished
        ? 'webdav.finished'.tr()
        : (progress == null || progress.fileCount == 0)
            ? 'webdav.not_started'.tr()
            : '${'webdav.listening_progress'.tr()} ${_currentIndex(progress) + 1}/${progress.fileCount} · ${AppUi.formatSeconds(progress.positionInFile)}';

    return Padding(
      padding: const EdgeInsets.fromLTRB(AppUi.gutter, 12, AppUi.gutter, 4),
      child: AppCard(
        onTap: () => _push(WebDavBookDetailPage(config: config, bookPath: bookPath, bookName: bookName)),
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Row(
          children: [
            SizedBox(
              width: 64,
              height: 88,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: BookCover(bookPath: bookPath, config: config, metaCoverUrl: meta?.coverUrl ?? '', label: title, radius: 10),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'webdav.continue_title'.tr(),
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.6,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: AppUi.textPrimary(context)),
                  ),
                  const SizedBox(height: 8),
                  ClipRRect(
                    borderRadius: BorderRadius.circular(2),
                    child: LinearProgressIndicator(
                      value: finished ? 1 : (progress?.fraction ?? 0),
                      minHeight: 4,
                      color: Theme.of(context).colorScheme.primary,
                      backgroundColor: AppUi.fillColor(context),
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(line, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: AppUi.textSecondary(context))),
                  if (sleepStop != null) ...[
                    const SizedBox(height: 7),
                    Row(
                      children: [
                        Icon(Icons.nights_stay_rounded, size: 15, color: AppUi.textSecondary(context)),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            sleepLine,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 12, color: AppUi.textSecondary(context)),
                          ),
                        ),
                        InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: _backToSleepStart,
                          child: Padding(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                            child: Text(
                              'webdav.back_to_sleep_start'.tr(),
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: Theme.of(context).colorScheme.primary,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 10),
            GestureDetector(
              onTap: _continueLastPlaying,
              child: Container(
                width: 48,
                height: 48,
                decoration: BoxDecoration(
                  gradient: AppUi.primaryGradient(context),
                  shape: BoxShape.circle,
                  boxShadow: AppUi.isDark(context) ? null : [AppUi.softShadow()],
                ),
                child: Icon(Icons.play_arrow_rounded, size: 30, color: Theme.of(context).colorScheme.onPrimary),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildViewSwitch(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppUi.gutter, 14, AppUi.gutter, 2),
      child: Container(
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(color: AppUi.fillColor(context), borderRadius: BorderRadius.circular(15)),
        child: Row(
          children: [
            _buildSegment(
              context,
              icon: Icons.auto_stories_outlined,
              label: 'webdav.view_books'.tr(),
              selected: !_folderView,
              onTap: () => _setFolderView(false),
            ),
            _buildSegment(
              context,
              icon: Icons.folder_rounded,
              label: 'webdav.view_folders'.tr(),
              selected: _folderView,
              onTap: () => _setFolderView(true),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSegment(
    BuildContext context, {
    required IconData icon,
    required String label,
    required bool selected,
    required VoidCallback onTap,
  }) {
    final primary = Theme.of(context).colorScheme.primary;
    return Expanded(
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          padding: const EdgeInsets.symmetric(vertical: 9),
          decoration: BoxDecoration(
            color: selected ? AppUi.cardColor(context) : Colors.transparent,
            borderRadius: BorderRadius.circular(11),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 17, color: selected ? primary : AppUi.textTertiary(context)),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: selected ? AppUi.textPrimary(context) : AppUi.textTertiary(context),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 书架/搜索结果里的一个书格：封面（带状态角标）+ 标题 + 进度。
class _BookTile extends StatelessWidget {
  const _BookTile({
    required this.title,
    required this.subtitle,
    required this.fraction,
    required this.status,
    required this.playing,
    required this.cover,
    required this.onTap,
    required this.onLongPress,
  });

  final String title;
  final String subtitle;
  final double? fraction;
  final Widget? status;
  final bool playing;
  final Widget cover;
  final VoidCallback onTap;
  final VoidCallback onLongPress;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(12);
    return GestureDetector(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Container(
              decoration: BoxDecoration(
                borderRadius: radius,
                boxShadow: AppUi.isDark(context) ? null : [AppUi.softShadow()],
              ),
              child: ClipRRect(
                borderRadius: radius,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    cover,
                    if (playing)
                      Positioned(
                        top: 6,
                        right: 6,
                        child: Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                          decoration: BoxDecoration(
                            color: Colors.black.withValues(alpha: 0.45),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: const PlayingIndicator(playing: true, color: Colors.white),
                        ),
                      ),
                    ?status,
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Text(
            title,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 13, height: 1.25, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
          ),
          const SizedBox(height: 3),
          Text(
            subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11.5, color: AppUi.textSecondary(context)),
          ),
          if (fraction != null) ...[
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(2),
              child: LinearProgressIndicator(
                value: fraction,
                minHeight: 3,
                color: Theme.of(context).colorScheme.primary,
                backgroundColor: AppUi.fillColor(context),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
