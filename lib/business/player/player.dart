import 'dart:async';
import 'dart:math' as math;

import 'package:audio_book/business/events/play_error_event.dart';
import 'package:audio_book/business/player/player_controls_section.dart';
import 'package:audio_book/business/player/player_cover_info_section.dart';
import 'package:audio_book/business/player/player_progress_section.dart';
import 'package:audio_book/business/player/player_queue_sheet.dart';
import 'package:audio_book/business/player/player_skip_sheet.dart';
import 'package:audio_book/business/utils/player_utils.dart';
import 'package:audio_book/business/widgets/animated_play_button.dart';
import 'package:audio_book/business/utils/sp_utils.dart';
import 'package:audio_book/business/utils/toast_utils.dart';
import 'package:audio_book/business/webdav/webdav_playback.dart';
import 'package:audio_book/business/webdav/webdav_store.dart';
import 'package:audio_book/business/webdav/webdav_sleep_sheet.dart';
import 'package:audio_book/business/webdav/webdav_sleep_timer.dart';
import 'package:audio_book/business/webdav/webdav_ui.dart';
import 'package:audio_book/main.dart';
import 'package:audio_service/audio_service.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:just_audio/just_audio.dart';

/// 播放页：深色沉浸式背景（主色渐变 + 顶部光晕），不跟随浅色主题。
class Player extends StatefulWidget {
  const Player({super.key});

  @override
  State<Player> createState() => _PlayerState();
}

class _PlayerState extends State<Player> {
  static const List<double> _speedSteps = [1.0, 1.5, 2.0, 2.5, 2.75, 3.0];
  static const List<LoopMode> _loopModes = [LoopMode.off, LoopMode.all, LoopMode.one];

  /// 封面下面的歌名 + 书名那一块的高度（歌名最多两行）。
  static const double _infoHeight = 116;

  /// 进度条 + 两排控件 + 底部留白的高度。
  static const double _bottomHeight = 309;

  /// 竖屏时正文最少要这么高（封面已经缩到最小的 120）；再矮（横屏、老款小屏）
  /// 就换成「封面在左、控件在右」的紧凑排法，免得挤出一屏。
  static const double _minPortraitHeight = 120 + _infoHeight + _bottomHeight;

  /// 这两个在 build 里跟着流更新，只给「次要操作」那一排用。
  double _speed = 1.0;
  LoopMode _loopMode = LoopMode.off;

  StreamSubscription<PlayErrorEvent>? _errorSub;

  @override
  void initState() {
    super.initState();
    _speed = SPUtils.getPlaySpeed();
    _loopMode = player.loopMode;
    // 加载/播放出错不能只停在转圈，要让人看见原因。
    _errorSub = eventBus.on<PlayErrorEvent>().listen((event) {
      if (!mounted) return;
      final message = event.message.trim();
      ToastUtils.showError(context, message.isEmpty ? 'errors.play_failed'.tr() : message);
    });
  }

  @override
  void dispose() {
    _errorSub?.cancel();
    super.dispose();
  }

  void _onPlayPauseTap() {
    if (player.playing) {
      player.pause();
      return;
    }
    if (player.processingState == ProcessingState.completed) {
      // 整个队列播完了：从第一集重新开始，而不是把最后一集再放一遍。
      unawaited(player.seek(Duration.zero, index: 0));
    }
    unawaited(player.play());
  }

  void _onSeek(Duration target) {
    unawaited(player.seek(target));
  }

  void _rewind15() {
    final target = player.position - const Duration(seconds: 15);
    unawaited(player.seek(target < Duration.zero ? Duration.zero : target));
  }

  void _forward15() {
    final duration = player.duration;
    final target = player.position + const Duration(seconds: 15);
    unawaited(player.seek(duration != null && target > duration ? duration : target));
  }

  void _toggleLoopMode() {
    final next = _loopModes[(_loopModes.indexOf(_loopMode) + 1) % _loopModes.length];
    unawaited(player.setLoopMode(next));
    setState(() => _loopMode = next);
  }

  /// 倍速列表。原来是一下一下循环点，想回到 1× 要点五下。
  Future<void> _openSpeedSheet() async {
    final picked = await showAppSheet<double>(
      context,
      // 小屏上六行加标题会超过普通弹层的高度上限，让它按内容自己撑。
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AppSheetHeader('player.speed'.tr()),
            Flexible(
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (final step in _speedSteps)
                      ListTile(
                        contentPadding: const EdgeInsets.symmetric(horizontal: 20),
                        title: Text(
                          AppUi.formatSpeed(step),
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: step == _speed ? FontWeight.w700 : FontWeight.w400,
                            color: AppUi.textPrimary(sheetContext),
                          ),
                        ),
                        trailing: step == _speed
                            ? Icon(Icons.check_circle_rounded, color: Theme.of(sheetContext).colorScheme.primary)
                            : null,
                        onTap: () => Navigator.of(sheetContext).pop(step),
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    SPUtils.savePlaySpeed(picked);
    await player.setSpeed(picked);
    if (mounted) setState(() => _speed = picked);
  }

  void _openQueue() {
    showAppSheet<void>(
      context,
      isScrollControlled: true,
      builder: (_) => const PlayerQueueSheet(),
    );
  }

  Widget _buildSleepButton(BuildContext context) {
    return ValueListenableBuilder<Duration?>(
      valueListenable: WebDavSleepTimer.remaining,
      builder: (context, left, _) => ValueListenableBuilder<bool>(
        valueListenable: WebDavSleepTimer.chapterEndArmed,
        builder: (context, chapterArmed, _) {
          final active = WebDavSleepTimer.isActive;
          return PlayerSecondaryButton(
            icon: active ? Icons.nights_stay_rounded : Icons.nights_stay_outlined,
            text: chapterArmed
                ? 'webdav.sleep_chapter_short'.tr()
                : (left != null ? AppUi.formatDuration(left) : ''),
            tooltip: 'webdav.sleep_title'.tr(),
            selected: active,
            onTap: () => WebDavSleepSheet.show(context),
          );
        },
      ),
    );
  }

  /// 「跳过片头片尾」入口。这本书设置过就点亮，一眼看出它是开着的。
  Widget _buildSkipButton(BuildContext context) {
    final extras = PlayerUtils.getCurrentExtraMap() ?? const <String, dynamic>{};
    final key = WebDavPlayback.skipBookKey(extras);
    final settings = key == null ? null : WebDavStore.loadSkip(key);
    final active = settings != null &&
        ((settings.introEnabled && settings.introSeconds > 0) ||
            (settings.outroEnabled && settings.outroSeconds > 0));
    return PlayerSecondaryButton(
      icon: Icons.content_cut_rounded,
      tooltip: 'player.skip_title'.tr(),
      selected: active,
      onTap: () => PlayerSkipSheet.show(context),
    );
  }

  PlayButtonState _playStateOf(PlayerState state) {
    if (state.playing) return PlayButtonState.playing;
    switch (state.processingState) {
      case ProcessingState.loading:
      case ProcessingState.buffering:
        return PlayButtonState.loading;
      case ProcessingState.idle:
      case ProcessingState.completed:
        return PlayButtonState.none;
      case ProcessingState.ready:
        return PlayButtonState.paused;
    }
  }

  @override
  Widget build(BuildContext context) {
    final accent = Theme.of(context).colorScheme.primary;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: const Color(0xFF0A0B0E),
        extendBodyBehindAppBar: true,
        appBar: AppBar(
          backgroundColor: Colors.transparent,
          foregroundColor: Colors.white,
          systemOverlayStyle: SystemUiOverlayStyle.light,
          leading: IconButton(
            tooltip: MaterialLocalizations.of(context).closeButtonLabel,
            icon: const Icon(Icons.keyboard_arrow_down_rounded, size: 32),
            onPressed: () => Navigator.of(context).maybePop(),
          ),
          centerTitle: true,
          title: StreamBuilder<SequenceState?>(
            stream: player.sequenceStateStream,
            initialData: player.sequenceState,
            builder: (context, snapshot) {
              final tag = snapshot.data?.currentSource?.tag;
              final album = tag is MediaItem ? (tag.album?.trim() ?? '') : '';
              return Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'player.now_playing'.tr(),
                    style: TextStyle(fontSize: 11, letterSpacing: 1.2, color: Colors.white.withValues(alpha: 0.55)),
                  ),
                  if (album.isNotEmpty)
                    Text(
                      album,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Colors.white),
                    ),
                ],
              );
            },
          ),
          actions: [
            IconButton(
              tooltip: 'player.playlist'.tr(),
              iconSize: 26,
              icon: const Icon(Icons.queue_music_rounded),
              onPressed: _openQueue,
            ),
            const SizedBox(width: 4),
          ],
        ),
        body: Stack(
          children: [
            Positioned.fill(child: _PlayerBackground(accent: accent)),
            // 页面延伸到透明的 AppBar 下面，Scaffold 已经把「状态栏 + 工具栏」的高度
            // 算进了这一块的顶部安全区，SafeArea 自己就会让出来；再多加一层内边距的话
            // 工具栏就被算了两次，封面白白被挤小。
            SafeArea(
              bottom: false,
              child: StreamBuilder<SequenceState?>(
                stream: player.sequenceStateStream,
                initialData: player.sequenceState,
                builder: (context, sequenceSnapshot) {
                  final tag = sequenceSnapshot.data?.currentSource?.tag;
                  final item = tag is MediaItem ? tag : PlayerUtils.getCurrentMediaItem();
                  return StreamBuilder<PlayerState>(
                    stream: player.playerStateStream,
                    initialData: player.playerState,
                    builder: (context, stateSnapshot) {
                      final state = stateSnapshot.data ?? player.playerState;
                      return StreamBuilder<double>(
                        stream: player.speedStream,
                        initialData: player.speed,
                        builder: (context, speedSnapshot) {
                          _speed = speedSnapshot.data ?? _speed;
                          return StreamBuilder<LoopMode>(
                            stream: player.loopModeStream,
                            initialData: player.loopMode,
                            builder: (context, loopSnapshot) {
                              _loopMode = loopSnapshot.data ?? _loopMode;
                              return LayoutBuilder(
                                builder: (context, constraints) => _buildContent(
                                  context,
                                  item: item,
                                  playing: state.playing,
                                  playState: _playStateOf(state),
                                  maxHeight: constraints.maxHeight,
                                  maxWidth: constraints.maxWidth,
                                ),
                              );
                            },
                          );
                        },
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  PlayerControlsSection _controls(PlayButtonState playState) {
    return PlayerControlsSection(
      playState: playState,
      hasPrevious: player.hasPrevious,
      hasNext: player.hasNext,
      speed: _speed,
      loopMode: _loopMode,
      sleepButton: _buildSleepButton(context),
      skipButton: _buildSkipButton(context),
      onPreviousTap: player.seekToPrevious,
      onNextTap: player.seekToNext,
      onPlayPauseTap: _onPlayPauseTap,
      onQueueTap: _openQueue,
      onSpeedTap: _openSpeedSheet,
      onLoopTap: _toggleLoopMode,
      onRewind15Tap: _rewind15,
      onForward15Tap: _forward15,
    );
  }

  Widget _buildContent(
    BuildContext context, {
    required MediaItem? item,
    required bool playing,
    required PlayButtonState playState,
    required double maxHeight,
    required double maxWidth,
  }) {
    final landscape = maxWidth > maxHeight;
    if (landscape || maxHeight < _minPortraitHeight) {
      return _buildCompact(context, item: item, playing: playing, playState: playState, maxHeight: maxHeight, maxWidth: maxWidth);
    }
    // 封面以外还要放标题、进度条、两排控件；小屏（SE 这类 667pt 高的）放不下大封面，
    // 按剩下的高度缩。
    final coverSide = math.min((maxWidth - 72).clamp(120.0, 300.0), (maxHeight - _infoHeight - _bottomHeight).clamp(120.0, 300.0));
    return Padding(
      padding: const EdgeInsets.fromLTRB(28, 0, 28, 0),
      child: Column(
        children: [
          Expanded(
            child: Center(
              child: PlayerCoverInfoSection(mediaItem: item, playing: playing, coverSide: coverSide),
            ),
          ),
          const SizedBox(height: 22),
          PlayerProgressSection(onSeek: _onSeek),
          const SizedBox(height: 6),
          _controls(playState),
          SizedBox(height: 24 + MediaQuery.paddingOf(context).bottom),
        ],
      ),
    );
  }

  /// 横屏、或者屏幕矮到竖排放不下：封面在左，歌名和控件在右。
  Widget _buildCompact(
    BuildContext context, {
    required MediaItem? item,
    required bool playing,
    required PlayButtonState playState,
    required double maxHeight,
    required double maxWidth,
  }) {
    final bottom = MediaQuery.paddingOf(context).bottom;
    final coverSide = (maxHeight - 16 - bottom).clamp(96.0, 220.0);
    final secondary = Colors.white.withValues(alpha: 0.55);
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 8, 20, 8 + bottom),
      child: Row(
        children: [
          SizedBox(
            width: coverSide,
            height: coverSide,
            child: PlayerCoverInfoSection(mediaItem: item, playing: playing, coverSide: coverSide, showInfo: false),
          ),
          const SizedBox(width: 20),
          Expanded(
            // 系统字号调大时右边这一列会变高，放不下就让它能滚，别溢出。
            child: SingleChildScrollView(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    playerTrackName(item),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 17, height: 1.3, fontWeight: FontWeight.w700, color: Colors.white),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    playerAlbumLine(item),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12.5, color: secondary),
                  ),
                  const SizedBox(height: 12),
                  PlayerProgressSection(onSeek: _onSeek),
                  const SizedBox(height: 8),
                  _controls(playState),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 背景：主色压暗后的渐变，加顶部一团主色光晕。
class _PlayerBackground extends StatelessWidget {
  const _PlayerBackground({required this.accent});

  final Color accent;

  @override
  Widget build(BuildContext context) {
    final top = Color.lerp(accent, const Color(0xFF0D0F14), 0.7)!;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [top, const Color(0xFF12141A), const Color(0xFF0A0B0E)],
          stops: const [0, 0.52, 1],
        ),
      ),
      child: Stack(
        children: [
          Positioned(
            top: -140,
            left: -70,
            right: -70,
            height: 440,
            child: DecoratedBox(
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: RadialGradient(
                  colors: [accent.withValues(alpha: 0.3), accent.withValues(alpha: 0)],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
