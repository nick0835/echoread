import 'dart:async';
import 'dart:math' as math;

import 'package:audio_book/business/audiobook_api/beans/provider_searched_meta_data.dart';
import 'package:audio_book/business/events/play_position_event.dart';
import 'package:audio_book/business/events/play_status_event.dart';
import 'package:audio_book/business/player/player.dart';
import 'package:audio_book/business/utils/dialog_utils.dart';
import 'package:audio_book/business/utils/toast_utils.dart';
import 'package:audio_book/business/webdav/webdav_api.dart';
import 'package:audio_book/business/webdav/webdav_book_files.dart';
import 'package:audio_book/business/webdav/webdav_cache_manager.dart';
import 'package:audio_book/business/webdav/webdav_metadata.dart';
import 'package:audio_book/business/webdav/webdav_models.dart';
import 'package:audio_book/business/webdav/webdav_network_ui.dart';
import 'package:audio_book/business/webdav/webdav_playback.dart';
import 'package:audio_book/business/webdav/webdav_store.dart';
import 'package:audio_book/business/webdav/webdav_ui.dart';
import 'package:audio_book/business/widgets/animated_play_button.dart';
import 'package:audio_book/main.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart' hide Trans;
import 'package:just_audio/just_audio.dart' show ProcessingState;

/// WebDAV 书详情页：封面、简介、章节列表、继续/从头播放、缓存全书、刮削元数据。
///
/// 多碟、上下册的书（音频放在子文件夹里）在这里连成一张列表，按文件夹分段显示，
/// 播放时从头连着听到尾，顺序和文件夹名字的先后一致。
///
/// 播放复用全局 [player]。播放中会变的东西（当前集、时间、进度、缓存数）各挂在
/// 一个 ValueNotifier 上，只重绘对应的小块——章节多的书整页跟着进度流重建会明显卡。
class WebDavBookDetailPage extends StatefulWidget {
  const WebDavBookDetailPage({
    super.key,
    required this.config,
    required this.bookPath,
    required this.bookName,
  });

  final WebDavConfig config;

  /// 规范路径（已解码、以 / 开头、不带末尾斜杠）。
  final String bookPath;
  final String bookName;

  @override
  State<WebDavBookDetailPage> createState() => _WebDavBookDetailPageState();
}

class _WebDavBookDetailPageState extends State<WebDavBookDetailPage> {
  /// 整本书的播放列表（多文件夹的书已经按顺序连起来）。
  List<WebDavEntry> _audioFiles = const [];

  /// 列表里的每一行：文件夹标题（[index] < 0）或一个文件。
  List<({String title, int index})> _rows = const [];
  List<WebDavEntry> _subfolders = const [];
  bool _loading = true;

  /// 断网兜底：只拿到了已缓存的那部分文件。
  bool _offline = false;

  /// 子文件夹太多，没有全部展开。
  bool _truncated = false;
  String? _error;
  WebDavMeta? _meta;
  bool _descExpanded = false;
  int _cacheDone = 0;
  int _cacheTotal = 0;

  final ValueNotifier<WebDavProgress?> _progress = ValueNotifier<WebDavProgress?>(null);

  /// 正在播的文件（相对书目录的路径）。按下标认不行：离线时播放器里只有一部分文件，
  /// 下标和这里的完整列表对不上。
  final ValueNotifier<String> _playingKey = ValueNotifier<String>('');
  final ValueNotifier<PlayButtonState> _playState = ValueNotifier<PlayButtonState>(PlayButtonState.none);
  final ValueNotifier<String> _playingTime = ValueNotifier<String>('');
  final ValueNotifier<bool> _downloading = ValueNotifier<bool>(false);

  StreamSubscription<PlayStatusEvent>? _statusSub;
  StreamSubscription<PlayPositionEvent>? _positionSub;
  StreamSubscription<WebDavCacheEvent>? _cacheSub;
  int _loadGeneration = 0;
  DateTime _lastProgressRefresh = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    _playState.value = playStatus;
    _downloading.value = WebDavCacheManager.isDownloading(widget.bookPath);
    _syncPlayingIndex();
    _statusSub = eventBus.on<PlayStatusEvent>().listen((event) {
      _playState.value = event.state;
      // 播放器里载入的可能已经是别的书了。
      _syncPlayingIndex();
    });
    _positionSub = eventBus.on<PlayPositionEvent>().listen((event) {
      if (event.playItemLibraryID != WebDavPlayback.sourceType || event.playItemID != widget.bookPath) return;
      final extras = event.mediaItem?.extras;
      _playingKey.value =
          extras?['webdavFilePath'] as String? ?? extras?['webdavFileName'] as String? ?? '';
      _playingTime.value =
          '${AppUi.formatSeconds(event.currentSyncDuration ?? 0)} / ${AppUi.formatSeconds(player.duration?.inMilliseconds.toDouble() ?? 0)}';
      // 头部的「已听到」不用跟着进度流走，每 5 秒对齐一次落盘的进度即可。
      final now = DateTime.now();
      if (now.difference(_lastProgressRefresh).inSeconds >= 5) {
        _lastProgressRefresh = now;
        _reloadProgress();
      }
    });
    _cacheSub = eventBus.on<WebDavCacheEvent>().listen((event) {
      if (event.bookPath != widget.bookPath) return;
      if (event.finished) {
        _downloading.value = WebDavCacheManager.isDownloading(widget.bookPath);
        unawaited(_refreshCacheCount());
      } else {
        _downloading.value = true;
        setState(() {
          _cacheDone = event.done;
          _cacheTotal = event.total;
        });
      }
    });
    unawaited(_load());
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    _positionSub?.cancel();
    _cacheSub?.cancel();
    _progress.dispose();
    _playingKey.dispose();
    _playState.dispose();
    _playingTime.dispose();
    _downloading.dispose();
    super.dispose();
  }

  bool get _isThisBookLoaded => WebDavPlayback.nowPlaying()?.bookPath == widget.bookPath;

  void _syncPlayingIndex() {
    final now = WebDavPlayback.nowPlaying();
    _playingKey.value = now == null || now.bookPath != widget.bookPath ? '' : now.filePath;
  }

  void _reloadProgress() {
    _progress.value = WebDavStore.loadProgress(widget.bookPath);
  }

  // ---------------------------------------------------------------- 加载

  Future<void> _load({bool force = false}) async {
    final generation = ++_loadGeneration;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final playlist = await WebDavPlayback.listBookPlaylist(widget.config, widget.bookPath, force: force);
      if (!mounted || generation != _loadGeneration) return;
      final top = await WebDavDirCache.list(WebDavApi(widget.config), widget.bookPath);
      if (!mounted || generation != _loadGeneration) return;
      final cover = WebDavPlayback.pickCoverEntry(top);
      if (cover != null) WebDavStore.saveCoverHref(widget.bookPath, cover.hrefPath);
      final subfolders = top.where((entry) => entry.isCollection).toList(growable: false);
      setState(() {
        _audioFiles = playlist.files;
        _rows = _buildRows(playlist.groups);
        _truncated = playlist.truncated;
        _subfolders = subfolders;
        _meta = WebDavMetadata.load(widget.bookPath);
        _cacheTotal = playlist.files.length;
        _offline = false;
        _loading = false;
        // 目录里全是 iOS 播不了的格式（ogg 等）和「里面没有音频」是两回事，分开提示。
        _error = playlist.isEmpty && subfolders.isEmpty
            ? (top.any(WebDavPlayback.isAudioEntry) ? 'webdav.unsupported_audio'.tr() : 'webdav.no_audio'.tr())
            : null;
      });
      _reloadProgress();
      await _refreshCacheCount();
    } catch (e) {
      // 列不出目录（多半是断网）：退回本地已缓存的文件，能听多少听多少。
      final offlineEntries = await WebDavCacheManager.loadCachedEntries(widget.bookPath);
      if (!mounted || generation != _loadGeneration) return;
      final audio = offlineEntries;
      if (audio.isNotEmpty) {
        final summary = await WebDavCacheManager.cacheSummaryOf(widget.bookPath);
        if (!mounted || generation != _loadGeneration) return;
        setState(() {
          _audioFiles = audio;
          _rows = [for (var i = 0; i < audio.length; i++) (title: '', index: i)];
          _truncated = false;
          _subfolders = const [];
          _cacheDone = summary?.cached ?? audio.length;
          // 清单里记过整本多少集的话，离线时也按它算「缓存到第几个」。
          _cacheTotal = summary?.total ?? audio.length;
          _meta = WebDavMetadata.load(widget.bookPath);
          _offline = true;
          _loading = false;
        });
        _reloadProgress();
        return;
      }
      setState(() {
        _error = e is WebDavException ? e.message : e.toString();
        _loading = false;
      });
    }
  }

  /// 只有一个分组（音频直接放在书目录里）时不插文件夹标题。
  static List<({String title, int index})> _buildRows(List<WebDavBookGroup> groups) {
    final multi = groups.length > 1 || groups.any((group) => group.title.isNotEmpty);
    final rows = <({String title, int index})>[];
    for (final group in groups) {
      if (multi) rows.add((title: group.title, index: -1));
      for (var i = 0; i < group.count; i++) {
        rows.add((title: '', index: group.startIndex + i));
      }
    }
    return rows;
  }

  Future<void> _refreshCacheCount() async {
    final summary = await WebDavCacheManager.cacheSummaryOf(widget.bookPath);
    if (!mounted) return;
    setState(() {
      _cacheDone = summary?.cached ?? 0;
      // 清单里记的总数比当前列表大（文件夹视图只缓存了一部分的那类）时以列表为准。
      if (_audioFiles.isNotEmpty) _cacheTotal = math.max(_audioFiles.length, summary?.total ?? 0);
    });
  }

  // ---------------------------------------------------------------- 播放

  Future<bool> _play({int? fromIndex, bool fromStart = false, bool resume = false}) async {
    final files = _audioFiles;
    if (files.isEmpty) return false;
    final index = fromIndex ?? 0;
    final now = WebDavPlayback.nowPlaying();
    // 同一本书、同一份清单已经在播放器里：直接跳到那一集。重新载入会黑一下，还丢掉已缓冲的数据。
    // 出错后的队列是空的（空闲态），seek 不起作用，要走下面重新载入。
    if (fromIndex != null &&
        now != null &&
        now.bookPath == widget.bookPath &&
        now.fileCount == files.length &&
        player.processingState != ProcessingState.idle) {
      await WebDavPlayback.seekTo(index);
      await player.play();
      _syncPlayingIndex();
      return true;
    }
    if (!_offline && !await _confirmCellularForPlayback() || !mounted) return false;
    final result = await WebDavPlayback.play(
      config: widget.config,
      bookPath: widget.bookPath,
      bookName: widget.bookName,
      audioFiles: files,
      startIndex: index,
      autoPlay: true,
      resume: resume && fromIndex == null && !fromStart,
      partialList: _offline,
    );
    if (!mounted) return result == WebDavPlayResult.ok;
    if (result == WebDavPlayResult.failed) {
      ToastUtils.showError(context, 'errors.play_failed'.tr());
      return false;
    }
    _syncPlayingIndex();
    _reloadProgress();
    return result == WebDavPlayResult.ok;
  }

  /// 移动网络下、这本书还有没缓存的集：播放之前问一句。
  Future<bool> _confirmCellularForPlayback() async {
    final summary = await WebDavCacheManager.cacheSummaryOf(widget.bookPath);
    final uncached = summary == null ? _audioFiles.length : math.max(0, _audioFiles.length - summary.cached);
    return confirmCellularPlayback(context, uncached: uncached);
  }

  /// 点某一集：已听完的书也照常从那一集开始。
  Future<void> _playEpisode(int index) async {
    await _play(fromIndex: index);
  }

  Future<void> _onMainAction() async {
    final state = _playState.value;
    if (state == PlayButtonState.loading) return;
    final finished = WebDavStore.loadProgress(widget.bookPath)?.isFinished == true;
    if (_isThisBookLoaded) {
      if (state == PlayButtonState.playing) {
        await _openPlayer();
      } else if (finished) {
        // 听完的书点「继续」是从头再来，不能停在末尾不动。
        await _play(fromStart: true);
      } else {
        unawaited(player.play());
      }
      return;
    }
    await _play(resume: true);
  }

  Future<void> _openPlayer() async {
    await Get.to<void>(() => const Player());
    if (!mounted) return;
    _syncPlayingIndex();
    _reloadProgress();
  }

  (String, IconData) _mainAction(PlayButtonState state, WebDavProgress? progress) {
    if (_isThisBookLoaded) {
      if (progress?.isFinished == true) return ('webdav.replay'.tr(), Icons.replay_rounded);
      if (state == PlayButtonState.playing) return ('webdav.now_playing'.tr(), Icons.graphic_eq_rounded);
      return ('webdav.continue_play'.tr(), Icons.play_arrow_rounded);
    }
    final hasProgress = progress != null &&
        !progress.isFinished &&
        (progress.positionInFile > 1 || progress.fileIndex > 0);
    return hasProgress
        ? ('webdav.continue_play'.tr(), Icons.play_arrow_rounded)
        : ('webdav.play_from_start'.tr(), Icons.play_arrow_rounded);
  }

  Future<void> _resetProgress() async {
    final confirmed = await DialogUtils.showConfirmDialog(
      context: context,
      content: Text('webdav.reset_progress_confirm'.tr()),
      cancelText: 'webdav.cancel'.tr(),
      confirmText: 'webdav.confirm'.tr(),
    );
    if (confirmed != true || !mounted) return;
    WebDavStore.clearProgress(widget.bookPath);
    _reloadProgress();
    ToastUtils.showSuccess(context, 'webdav.reset_progress_done'.tr());
  }

  // ---------------------------------------------------------------- 缓存

  /// 整本书的字节数；服务器没报大小时返回 null。
  int? get _bookBytes {
    var bytes = 0;
    for (final file in _audioFiles) {
      final length = file.contentLength;
      if (length == null || length <= 0) return null;
      bytes += length;
    }
    return _audioFiles.isEmpty ? null : bytes;
  }

  Future<void> _cacheWholeBook() async {
    final files = _audioFiles;
    if (files.isEmpty) return;
    // 移动网络下手动缓存：问一句要用多少流量。
    if (!await confirmCellularDownload(context, bytes: _bookBytes) || !mounted) return;
    // 正在听的那一集往后先下：听到下一集时多半已经就绪。
    final playingKey = _playingKey.value;
    final startIndex = playingKey.isEmpty ? 0 : files.indexWhere((file) => file.relPathUnder(widget.bookPath) == playingKey);
    WebDavCacheManager.downloadBook(
      config: widget.config,
      bookPath: widget.bookPath,
      bookName: widget.bookName,
      files: files,
      manual: true,
      priorityStartIndex: math.max(0, startIndex),
    );
    _downloading.value = true;
    if (!mounted) return;
    setState(() => _cacheTotal = files.length);
    ToastUtils.showSuccess(context, 'webdav.downloading'.tr());
  }

  /// 下载中再点一下 = 停止缓存。已经下好的那几集留着，下次接着下。
  Future<void> _cancelCaching() async {
    final confirmed = await DialogUtils.showConfirmDialog(
      context: context,
      content: Text('webdav.cancel_download_confirm'.tr()),
      cancelText: 'webdav.cancel'.tr(),
      confirmText: 'webdav.cancel_download'.tr(),
      confirmColor: AppUi.danger(context),
    );
    if (confirmed != true || !mounted) return;
    WebDavCacheManager.cancelDownload(widget.bookPath);
    _downloading.value = false;
    await _refreshCacheCount();
  }

  /// 整本都缓存好了，再点一下 = 清掉这本书的缓存。
  Future<void> _clearCache() async {
    final confirmed = await DialogUtils.showConfirmDialog(
      context: context,
      content: Text('webdav.clear_book_cache_confirm'.tr()),
      cancelText: 'webdav.cancel'.tr(),
      confirmText: 'webdav.confirm'.tr(),
      confirmColor: AppUi.danger(context),
    );
    if (confirmed != true || !mounted) return;
    if (WebDavPlayback.nowPlaying()?.bookPath == widget.bookPath) {
      await _showPlayingBookWarning();
      if (!mounted) return;
    }
    final ok = await WebDavCacheManager.deleteBook(widget.bookPath);
    if (!mounted) return;
    if (ok) {
      ToastUtils.showSuccess(context, 'webdav.deleted'.tr());
    } else {
      ToastUtils.showError(context, 'webdav.delete_failed'.tr());
    }
    _downloading.value = false;
    await _refreshCacheCount();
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

  // ---------------------------------------------------------------- 刮削

  void _openMatchSheet() {
    final future = WebDavMetadata.search(widget.bookName);
    unawaited(showAppSheet<void>(
      context,
      isScrollControlled: true,
      builder: (sheetContext) => _MatchSheet(
        future: future,
        hasMeta: _meta != null,
        onPicked: (candidate) {
          final chosen = WebDavMetadata.fromCandidate(candidate);
          if (chosen == null) return;
          WebDavMetadata.save(widget.bookPath, chosen);
          if (!mounted) return;
          setState(() => _meta = chosen);
          ToastUtils.showSuccess(context, 'webdav.match_saved'.tr());
        },
        onCleared: () {
          WebDavMetadata.clear(widget.bookPath);
          if (mounted) setState(() => _meta = null);
        },
      ),
    ));
  }

  // ---------------------------------------------------------------- 界面

  @override
  Widget build(BuildContext context) {
    final ready = !_loading && _error == null;
    return Scaffold(
      backgroundColor: AppUi.pageBackground(context),
      appBar: AppBar(
        backgroundColor: AppUi.pageBackground(context),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: Text(_displayTitle, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
            tooltip: 'webdav.match_title'.tr(),
            onPressed: ready ? _openMatchSheet : null,
            icon: const Icon(Icons.auto_awesome_outlined),
          ),
          PopupMenuButton<String>(
            tooltip: 'webdav.more'.tr(),
            onSelected: (value) {
              if (value == 'reset_progress') _resetProgress();
            },
            itemBuilder: (_) => [
              PopupMenuItem(
                value: 'reset_progress',
                child: Row(
                  children: [
                    const Icon(Icons.restart_alt_rounded, size: 20),
                    const SizedBox(width: 10),
                    Text('webdav.reset_progress'.tr()),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
      body: _buildBody(context),
      bottomNavigationBar: ready && _audioFiles.isNotEmpty ? _buildBottomBar(context) : null,
    );
  }

  String get _displayTitle {
    final title = _meta?.title ?? '';
    return title.isNotEmpty ? title : widget.bookName;
  }

  Widget _buildBody(BuildContext context) {
    if (_loading) return const Center(child: CircularProgressIndicator());
    final error = _error;
    if (error != null) {
      return AppStateView(
        icon: Icons.folder_off_outlined,
        message: error,
        actionLabel: 'webdav.retry'.tr(),
        onAction: () => _load(force: true),
      );
    }
    return RefreshIndicator(
      onRefresh: () => _load(force: true),
      child: CustomScrollView(
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverToBoxAdapter(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (_offline) _buildOfflineBanner(context),
                _buildHeader(context),
              ],
            ),
          ),
          if (_audioFiles.isNotEmpty) ..._buildChapterSlivers(context),
          if (_audioFiles.isEmpty && _subfolders.isNotEmpty) ..._buildSubfolderSlivers(context),
          const SliverToBoxAdapter(child: SizedBox(height: 32)),
        ],
      ),
    );
  }

  Widget _buildOfflineBanner(BuildContext context) {
    final color = AppUi.warning(context);
    return Material(
      color: AppUi.tint(context, color, 0.16),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 7),
        child: Row(
          children: [
            Icon(Icons.cloud_off_outlined, size: 15, color: color),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'webdav.offline_mode'.tr(),
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: color),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context) {
    final meta = _meta;
    final description = meta?.description ?? '';
    final author = meta?.author ?? '';
    final genres = meta?.genres ?? const <String>[];
    return Padding(
      padding: const EdgeInsets.fromLTRB(AppUi.gutter, 12, AppUi.gutter, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(14),
                        boxShadow: AppUi.isDark(context) ? null : [AppUi.softShadow()],
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(14),
                        child: SizedBox(
                          width: 112,
                          height: 150,
                          child: BookCover(
                            bookPath: widget.bookPath,
                            config: widget.config,
                            metaCoverUrl: meta?.coverUrl ?? '',
                            label: _displayTitle,
                            radius: 14,
                            iconSize: 40,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _displayTitle,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(fontSize: 18, height: 1.3, fontWeight: FontWeight.w700, color: AppUi.textPrimary(context)),
                          ),
                          if (author.isNotEmpty) ...[
                            const SizedBox(height: 5),
                            Text(
                              author,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context)),
                            ),
                          ],
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              AppChip(
                                'webdav.chapter_count'.tr(namedArgs: {'n': '${_audioFiles.length}'}),
                                color: Theme.of(context).colorScheme.primary,
                                icon: Icons.headphones_rounded,
                              ),
                              if (genres.isNotEmpty)
                                for (final genre in genres.take(3)) AppChip(genre, color: AppUi.textSecondary(context)),
                            ],
                          ),
                          ValueListenableBuilder<WebDavProgress?>(
                            valueListenable: _progress,
                            builder: (context, progress, _) => _buildProgressBlock(context, progress),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                if (_audioFiles.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  Row(
                    children: [
                      Expanded(child: _buildCacheButton(context)),
                      const SizedBox(width: 10),
                      OutlinedButton.icon(
                        style: AppUi.secondaryButton(context),
                        onPressed: _audioFiles.isEmpty ? null : _openPlayer,
                        icon: const Icon(Icons.queue_music_rounded, size: 18),
                        label: Text('player.playlist'.tr()),
                      ),
                    ],
                  ),
                ],
                if (description.isNotEmpty) ...[
                  const SizedBox(height: 16),
                  AppSectionTitle('webdav.description'.tr()),
                  GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: () => setState(() => _descExpanded = !_descExpanded),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          description,
                          maxLines: _descExpanded ? 200 : 4,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 13.5, height: 1.6, color: AppUi.textSecondary(context)),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          _descExpanded ? 'webdav.desc_collapse'.tr() : 'webdav.desc_expand'.tr(),
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                            color: Theme.of(context).colorScheme.primary,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildProgressBlock(BuildContext context, WebDavProgress? progress) {
    final primary = Theme.of(context).colorScheme.primary;
    if (progress == null || progress.fileCount == 0) {
      return Padding(
        padding: const EdgeInsets.only(top: 12),
        child: Text('webdav.not_started'.tr(), style: TextStyle(fontSize: 12.5, color: AppUi.textSecondary(context))),
      );
    }
    final finished = progress.isFinished;
    final index = _displayIndex(progress);
    final line = finished
        ? 'webdav.finished'.tr()
        : '${'webdav.listening_progress'.tr()} ${index + 1}/${progress.fileCount} · ${AppUi.formatSeconds(progress.positionInFile)}';
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(2),
            child: LinearProgressIndicator(
              value: finished ? 1 : progress.fraction,
              minHeight: 5,
              color: primary,
              backgroundColor: AppUi.fillColor(context),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            line,
            maxLines: 2,
            style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: finished ? AppUi.success(context) : primary),
          ),
        ],
      ),
    );
  }

  /// 进度里的下标是当时那个播放列表的；离线只拿到部分文件时可能越界。
  int _displayIndex(WebDavProgress progress) {
    final index = progress.fileIndex;
    if (index < 0) return 0;
    return index >= progress.fileCount ? progress.fileCount - 1 : index;
  }

  Widget _buildCacheButton(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: _downloading,
      builder: (context, downloading, _) {
        final fullyCached = !downloading && _cacheTotal > 0 && _cacheDone >= _cacheTotal;
        final String label;
        final String tooltip;
        if (fullyCached) {
          label = 'webdav.cache_done'.tr();
          tooltip = 'webdav.action_clear_cache'.tr();
        } else if (downloading) {
          label = '${'webdav.downloading'.tr()} $_cacheDone/$_cacheTotal';
          tooltip = 'webdav.cancel_download'.tr();
        } else {
          label = _cacheDone > 0 ? '${'webdav.cache_all'.tr()} $_cacheDone/$_cacheTotal' : 'webdav.cache_all'.tr();
          tooltip = 'webdav.cache_all'.tr();
        }
        final color = fullyCached
            ? AppUi.success(context)
            : downloading
                ? AppUi.warning(context)
                : Theme.of(context).colorScheme.primary;
        // 离线兜底时文件列表不全，没法缓存；其余状态下按一下分别对应 开始 / 取消 / 清除。
        final VoidCallback? onPressed = _offline
            ? null
            : fullyCached
                ? _clearCache
                : downloading
                    ? _cancelCaching
                    : _cacheWholeBook;
        return Tooltip(
          message: tooltip,
          child: OutlinedButton.icon(
            style: OutlinedButton.styleFrom(
              foregroundColor: color,
              side: BorderSide(color: color.withValues(alpha: 0.45)),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
            ),
            onPressed: onPressed,
            icon: downloading
                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                : Icon(fullyCached ? Icons.check_circle_rounded : Icons.download_rounded, size: 18),
            label: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        );
      },
    );
  }

  List<Widget> _buildChapterSlivers(BuildContext context) {
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(AppUi.gutter, 20, AppUi.gutter, 8),
          child: AppSectionTitle('webdav.chapter_list'.tr(), trailing: '${_audioFiles.length}'),
        ),
      ),
      SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: AppUi.gutter),
        sliver: SliverList.builder(
          itemCount: _rows.length,
          itemBuilder: (context, index) {
            final row = _rows[index];
            return row.index < 0 ? _buildGroupHeader(context, row.title) : _buildChapterRow(context, row.index);
          },
        ),
      ),
      if (_truncated)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(AppUi.gutter, 12, AppUi.gutter, 0),
            child: Text(
              'webdav.folders_truncated'.tr(),
              style: TextStyle(fontSize: 12.5, height: 1.5, color: AppUi.textSecondary(context)),
            ),
          ),
        ),
    ];
  }

  /// 子文件夹的标题行（多碟、上下册的书才有）。
  Widget _buildGroupHeader(BuildContext context, String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 16, 10, 6),
      child: Row(
        children: [
          Icon(Icons.folder_rounded, size: 17, color: AppUi.textSecondary(context)),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: AppUi.textSecondary(context)),
            ),
          ),
        ],
      ),
    );
  }

  /// 这个「书」其实是个分类：里面没有音频，只有下一层的文件夹。直接列出来让用户点进去，
  /// 不用退回去翻文件夹视图。
  List<Widget> _buildSubfolderSlivers(BuildContext context) {
    return [
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(AppUi.gutter, 20, AppUi.gutter, 10),
          child: AppSectionTitle('webdav.subfolders'.tr(), trailing: '${_subfolders.length}'),
        ),
      ),
      SliverToBoxAdapter(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppUi.gutter),
          child: AppCard(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Column(
              children: [
                for (final sub in _subfolders)
                  InkWell(
                    borderRadius: BorderRadius.circular(12),
                    onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                      builder: (_) => WebDavBookDetailPage(
                        config: widget.config,
                        bookPath: sub.hrefPath,
                        bookName: sub.name,
                      ),
                    )),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                      child: Row(
                        children: [
                          const AppIconBox(icon: Icons.folder_rounded, color: Color(0xFFE0A030), size: 38),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              sub.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(fontSize: 14.5, color: AppUi.textPrimary(context)),
                            ),
                          ),
                          Icon(Icons.chevron_right_rounded, color: AppUi.textTertiary(context)),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    ];
  }

  Widget _buildChapterRow(BuildContext context, int index) {
    final file = _audioFiles[index];
    final size = file.contentLength;
    final key = file.relPathUnder(widget.bookPath);
    return ValueListenableBuilder<String>(
      valueListenable: _playingKey,
      builder: (context, playingKey, _) {
        final isCurrent = playingKey == key;
        final primary = Theme.of(context).colorScheme.primary;
        return ValueListenableBuilder<PlayButtonState>(
          valueListenable: _playState,
          builder: (context, state, _) {
            final playing = state == PlayButtonState.playing;
            return ValueListenableBuilder<String>(
              valueListenable: _playingTime,
              builder: (context, timeText, _) => InkWell(
                borderRadius: BorderRadius.circular(14),
                onTap: () => _playEpisode(index),
                child: Container(
                  padding: const EdgeInsets.fromLTRB(10, 10, 10, 10),
                  decoration: BoxDecoration(
                    color: isCurrent ? AppUi.tint(context, primary, 0.09) : Colors.transparent,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Row(
                    children: [
                      SizedBox(
                        width: 30,
                        child: Center(
                          child: isCurrent
                              ? PlayingIndicator(playing: playing, color: primary)
                              : Text(
                                  '${index + 1}',
                                  style: TextStyle(fontSize: 12.5, color: AppUi.textTertiary(context)),
                                ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              WebDavPlayback.displayName(file.name),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w400,
                                color: isCurrent ? primary : AppUi.textPrimary(context),
                              ),
                            ),
                            if (isCurrent && timeText.isNotEmpty)
                              Text(timeText, style: TextStyle(fontSize: 11.5, color: primary))
                            else if (size != null)
                              Text(
                                AppUi.formatBytes(size),
                                style: TextStyle(fontSize: 11.5, color: AppUi.textTertiary(context)),
                              ),
                          ],
                        ),
                      ),
                      if (isCurrent) Icon(Icons.volume_up_rounded, size: 18, color: primary),
                    ],
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildBottomBar(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        color: AppUi.cardColor(context),
        boxShadow: AppUi.isDark(context)
            ? null
            : [BoxShadow(color: Colors.black.withValues(alpha: 0.05), blurRadius: 18, offset: const Offset(0, -4))],
      ),
      child: SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(AppUi.gutter, 12, AppUi.gutter, 12),
        child: Row(
          children: [
            Expanded(
              child: ValueListenableBuilder<WebDavProgress?>(
                valueListenable: _progress,
                builder: (context, progress, _) => ValueListenableBuilder<PlayButtonState>(
                  valueListenable: _playState,
                  builder: (context, state, _) {
                    final (label, icon) = _mainAction(state, progress);
                    return AppGradientButton(
                      label: label,
                      icon: icon,
                      onTap: state == PlayButtonState.loading ? null : _onMainAction,
                    );
                  },
                ),
              ),
            ),
            const SizedBox(width: 10),
            OutlinedButton(
              style: AppUi.secondaryButton(context),
              onPressed: () => _play(fromStart: true),
              child: Text('webdav.replay'.tr()),
            ),
          ],
        ),
      ),
    );
  }
}

/// 刮削面板：按书名搜喜马拉雅，用户挑一个最像的。
class _MatchSheet extends StatefulWidget {
  const _MatchSheet({
    required this.future,
    required this.hasMeta,
    required this.onPicked,
    required this.onCleared,
  });

  final Future<List<ProviderSearchedMetaData>> future;
  final bool hasMeta;
  final ValueChanged<ProviderSearchedMetaData> onPicked;
  final VoidCallback onCleared;

  @override
  State<_MatchSheet> createState() => _MatchSheetState();
}

class _MatchSheetState extends State<_MatchSheet> {
  @override
  Widget build(BuildContext context) {
    return SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AppSheetHeader(
            'webdav.match_title'.tr(),
            subtitle: 'webdav.match_hint'.tr(),
          ),
          Flexible(
            child: FutureBuilder<List<ProviderSearchedMetaData>>(
              future: widget.future,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const SizedBox(
                    height: 160,
                    child: Center(child: CircularProgressIndicator()),
                  );
                }
                final candidates = snapshot.data ?? const <ProviderSearchedMetaData>[];
                if (candidates.isEmpty) {
                  return SizedBox(
                    height: 140,
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 28),
                        child: Text(
                          'webdav.match_empty'.tr(),
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 14, color: AppUi.textSecondary(context)),
                        ),
                      ),
                    ),
                  );
                }
                return ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 440),
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: candidates.length + (widget.hasMeta ? 1 : 0),
                    itemBuilder: (context, index) => widget.hasMeta && index == candidates.length
                        ? _buildClearRow(context)
                        : _buildCandidateRow(context, candidates[index]),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }

  Widget _buildCandidateRow(BuildContext context, ProviderSearchedMetaData candidate) {
    final cover = (candidate.cover ?? '').trim();
    final subtitle = (candidate.subtitle ?? '').trim();
    final description = (candidate.description ?? '').trim();
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 20),
      leading: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: SizedBox(
          width: 48,
          height: 48,
          child: cover.isEmpty
              ? const CoverPlaceholder(iconSize: 20)
              : Image.network(
                  cover,
                  fit: BoxFit.cover,
                  errorBuilder: (_, _, _) => const CoverPlaceholder(iconSize: 20),
                ),
        ),
      ),
      title: Text(
        candidate.title ?? '',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w600, color: AppUi.textPrimary(context)),
      ),
      subtitle: Text(
        [subtitle, description].where((part) => part.isNotEmpty).join(' · '),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(fontSize: 12, color: AppUi.textSecondary(context)),
      ),
      onTap: () {
        widget.onPicked(candidate);
        Navigator.of(context).pop();
      },
    );
  }

  Widget _buildClearRow(BuildContext context) {
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 20),
      leading: const Icon(Icons.delete_outline_rounded, color: Color(0xFFE5484D)),
      title: Text(
        'webdav.match_clear'.tr(),
        style: const TextStyle(fontSize: 14.5, color: Color(0xFFE5484D)),
      ),
      onTap: () {
        widget.onCleared();
        Navigator.of(context).pop();
      },
    );
  }
}
