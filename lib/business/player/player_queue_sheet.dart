import 'package:audio_book/business/webdav/webdav_playback.dart';
import 'package:audio_book/business/webdav/webdav_ui.dart';
import 'package:audio_book/main.dart';
import 'package:audio_service/audio_service.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:just_audio/just_audio.dart';

/// 播放列表：点一条跳过去。点正在播的那条只切换播放/暂停，不从头放。
///
/// 打开时自动滚到正在播的那一集附近——几百集的书，不滚的话当前那一集在很下面，
/// 每次都要自己找。
class PlayerQueueSheet extends StatefulWidget {
  const PlayerQueueSheet({super.key});

  /// 一行大约多高（两行字加上下留白），只用来估打开时的滚动位置。
  static const double _rowHeight = 58;

  @override
  State<PlayerQueueSheet> createState() => _PlayerQueueSheetState();
}

class _PlayerQueueSheetState extends State<PlayerQueueSheet> {
  late final ScrollController _scroll = ScrollController(
    initialScrollOffset: (player.currentIndex ?? 0) <= 0 ? 0 : ((player.currentIndex! - 2) * PlayerQueueSheet._rowHeight),
  );

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _onTap(int index, {required bool isCurrent}) {
    if (isCurrent) {
      player.playing ? player.pause() : player.play();
      return;
    }
    if (WebDavPlayback.isCurrentSource) {
      // WebDAV 的书：出错后的队列是空的，直接 seek 不起作用，交给它判断要不要重新载入。
      WebDavPlayback.seekTo(index).then((_) {
        if (!player.playing) player.play();
      });
      return;
    }
    player.seek(Duration.zero, index: index);
    if (!player.playing) player.play();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * 0.72,
      child: Column(
        children: [
          const SizedBox(height: 10),
          Container(
            width: 40,
            height: 4,
            decoration: BoxDecoration(color: AppUi.divider(context), borderRadius: BorderRadius.circular(2)),
          ),
          AppSheetHeader('player.playlist'.tr()),
          Expanded(
            child: StreamBuilder<int?>(
              stream: player.currentIndexStream,
              initialData: player.currentIndex,
              builder: (context, indexSnapshot) {
                final currentIndex = indexSnapshot.data ?? -1;
                final sequence = player.sequence;
                if (sequence.isEmpty) {
                  return Center(
                    child: Text('player.queue_empty'.tr(), style: TextStyle(fontSize: 14, color: AppUi.textSecondary(context))),
                  );
                }
                // 播放/暂停只改 playerState，不改当前下标：跳条要另外跟着它走，
                // 不然暂停之后还一直在跳。
                return StreamBuilder<PlayerState>(
                  stream: player.playerStateStream,
                  initialData: player.playerState,
                  builder: (context, stateSnapshot) {
                    final playing = stateSnapshot.data?.playing ?? false;
                    return ListView.builder(
                      controller: _scroll,
                      padding: const EdgeInsets.only(bottom: 16),
                      itemCount: sequence.length,
                      itemBuilder: (context, index) => _buildRow(
                        context,
                        sequence[index].tag as MediaItem?,
                        index: index,
                        isCurrent: index == currentIndex,
                        playing: playing,
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildRow(BuildContext context, MediaItem? item, {required int index, required bool isCurrent, required bool playing}) {
    final primary = Theme.of(context).colorScheme.primary;
    return InkWell(
      onTap: () => _onTap(index, isCurrent: isCurrent),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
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
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    item?.title ?? 'chapter.unknown'.tr(),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: isCurrent ? FontWeight.w600 : FontWeight.w400,
                      color: isCurrent ? primary : AppUi.textPrimary(context),
                    ),
                  ),
                  if (item?.album?.isNotEmpty ?? false)
                    Text(
                      item!.album!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: AppUi.textSecondary(context)),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
