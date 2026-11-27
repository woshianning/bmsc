import 'package:just_audio/just_audio.dart';

extension AudioPlayerExt on AudioPlayer {
  /// 播放控制用的 seek 必须带超时兜底。
  ///
  /// just_audio 的 seek() 会等待目标音源完成加载；边下边播的 LazyAudioSource
  /// 一旦卡住它可能永久不返回，进而堵死播放器内部的串行命令队列——表现为
  /// 音频还在出声、但进度条冻结，且后续所有 player 命令（上一首/下一首/切歌
  /// 的 play()）全部排队无响应。超时只放弃等待（底层命令无法取消），但能让
  /// UI 按钮的 async 回调及时返回，用户重试与 watchdog 恢复都有机会生效。
  /// 与 audio_service._seekInCriticalSection 使用同一 5s 阈值。
  static const Duration _seekTimeout = Duration(seconds: 5);

  Future<void> _runGuarded(Future<void> Function() action) async {
    try {
      await action().timeout(_seekTimeout);
    } catch (_) {
      // 超时或异常都吞掉：播放器可能正在恢复，向上抛错只会让 UI 卡在错误态。
    }
  }

  /// UI 层（进度条拖动、歌词跳转、重播、列表点选等）统一走这个带超时的 seek。
  /// 签名与 AudioPlayer.seek 一致，便于直接替换 `onSeek: player.seekGuarded`。
  Future<void> seekGuarded(Duration position, {int? index}) =>
      _runGuarded(() => seek(position, index: index));

  Future<void> seekToNextRegardlessOfLoopMode() async {
    if (loopMode == LoopMode.one) {
      if (effectiveIndices.isEmpty) return;
      int targetIndex = ((currentIndex ?? 0) + 1) % effectiveIndices.length;
      await seekGuarded(Duration.zero, index: targetIndex);
    } else {
      await _runGuarded(() => seekToNext());
    }
  }

  Future<void> seekToPreviousRegardlessOfLoopMode() async {
    if (loopMode == LoopMode.one) {
      if (effectiveIndices.isEmpty) return;
      int targetIndex = ((currentIndex ?? 0) - 1 + effectiveIndices.length) %
          effectiveIndices.length;
      await seekGuarded(Duration.zero, index: targetIndex);
    } else {
      await _runGuarded(() => seekToPrevious());
    }
  }
}
