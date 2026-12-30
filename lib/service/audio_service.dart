import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:audio_session/audio_session.dart';
import 'package:bmsc/audio/audio_recovery_policy.dart';
import 'package:bmsc/audio/lazy_audio_source.dart';
import 'package:bmsc/database_manager.dart';
import 'package:bmsc/model/local_track.dart';
// ✅ 已移除未使用的 meta.dart
import 'package:bmsc/model/track.dart';
import 'package:bmsc/service/bilibili_service.dart';
import 'package:bmsc/service/local_music_service.dart';
import 'package:bmsc/service/shared_preferences_service.dart';
import 'package:just_audio/just_audio.dart';
import 'package:audio_service/audio_service.dart' show MediaItem;
import 'package:bmsc/util/logger.dart';
import 'package:bmsc/util/silent_audio.dart';
import 'package:bmsc/util/weighted_shuffle.dart';
import 'package:rxdart/rxdart.dart';

final _logger = LoggerUtils.getLogger('AudioService');

class AnchoredShuffleOrder extends ShuffleOrder {
  @override
  final indices = <int>[];

  final Random _random;
  int? _anchorAfter;
  bool _anchorFirstOnly = false;

  AnchoredShuffleOrder({Random? random}) : _random = random ?? Random();

  int Function(int playlistIndex)? weightOfIndex;

  int _weightOf(int playlistIndex) => weightOfIndex?.call(playlistIndex) ?? 1;

  void anchorAfter(int playlistIndex) => _anchorAfter = playlistIndex;

  void anchorFirstAfter(int playlistIndex) {
    _anchorAfter = playlistIndex;
    _anchorFirstOnly = true;
  }

  @override
  void shuffle({int? initialIndex}) {
    if (indices.length <= 1) return;
    final shuffled = weightedPermutation(indices, _weightOf, _random,
        initialIndex: initialIndex);
    indices
      ..clear()
      ..addAll(shuffled);
  }

  @override
  void insert(int index, int count) {
    for (var i = 0; i < indices.length; i++) {
      if (indices[i] >= index) {
        indices[i] += count;
      }
    }
    final newIndices = List.generate(count, (i) => index + i);
    final anchor = _anchorAfter;
    final anchorFirst = _anchorFirstOnly;
    _anchorAfter = null;
    _anchorFirstOnly = false;
    if (anchor != null) {
      final pos = indices.indexOf(anchor);
      if (pos >= 0) {
        if (anchorFirst) {
          indices.insert(pos + 1, newIndices.first);
          for (final newIndex in newIndices.skip(1)) {
            indices.insert(
                weightedInsertionIndex(
                    indices, _weightOf(newIndex), _weightOf, _random),
                newIndex);
          }
        } else {
          indices.insertAll(pos + 1, newIndices);
        }
        return;
      }
    }
    for (final newIndex in newIndices) {
      indices.insert(
          weightedInsertionIndex(
              indices, _weightOf(newIndex), _weightOf, _random),
          newIndex);
    }
  }

  @override
  void removeRange(int start, int end) {
    final count = end - start;
    final oldIndices = List.generate(count, (i) => start + i).toSet();
    indices.removeWhere(oldIndices.contains);
    for (var i = 0; i < indices.length; i++) {
      if (indices[i] >= end) {
        indices[i] -= count;
      }
    }
  }

  @override
  void clear() {
    indices.clear();
    _anchorAfter = null;
    _anchorFirstOnly = false;
  }
}

class AudioQualityInfo {
  final int id;
  final String label;
  final int? sizeBytes;
  final bool isCurrent;

  const AudioQualityInfo({
    required this.id,
    required this.label,
    required this.sizeBytes,
    required this.isCurrent,
  });
}

/// 计算启动恢复的曲目序号与进度（纯函数，便于单测覆盖边界）。
///
/// 序号越界/负数视为无恢复态（避免恢复到不存在的曲目）。进度 0 也保留为
/// Duration.zero，使调用方 load() 时明确从该曲开头开始，而非回退到第 0 首。
({int index, Duration position})? resolveRestoreState(
  int? savedIndex,
  int playlistLength,
  int positionSeconds,
) {
  if (savedIndex == null || savedIndex < 0 || savedIndex >= playlistLength) {
    return null;
  }
  return (
    index: savedIndex,
    position: positionSeconds > 0
        ? Duration(seconds: positionSeconds)
        : Duration.zero,
  );
}

class AudioService {
  static final instance = _init();

  final AnchoredShuffleOrder _playlistShuffleOrder = AnchoredShuffleOrder();

  // ignore: deprecated_member_use
  late final ConcatenatingAudioSource playlist = ConcatenatingAudioSource(
    useLazyPreparation: true,
    children: [],
    shuffleOrder: _playlistShuffleOrder,
  );
  final player = AudioPlayer(
    handleInterruptions: false,
    audioLoadConfiguration: AudioLoadConfiguration(
      darwinLoadControl: DarwinLoadControl(
        automaticallyWaitsToMinimizeStalling: false,
        preferredForwardBufferDuration: const Duration(seconds: 3),
      ),
    ),
  );
  late AudioSession session;
  Timer? _playPositionTimer;
  Timer? _sleepTimer;
  Timer? _fadeTimer;
  final _sleepTimerSubject = BehaviorSubject<int?>.seeded(null);
  final _fadeOutDuration = 15;
  final _speedSubject = BehaviorSubject<double>.seeded(1.0);
  static const _historyUpdateInterval = 5;
  int _historyUpdateCnt = 0;

  StreamSubscription<AudioInterruptionEvent>? _interruptionEventSubscription;
  bool _playInterrupted = false;
  bool _hijacking = false;

  /// 启动恢复期间抑制一切「进度落盘」。just_audio 的 currentIndexStream /
  /// playerStateStream 都是 BehaviorSubject，hookEvents 注册监听时会立即重放
  /// 当前值；此刻 load() 尚未把恢复进度反映到所有重放事件（且部分平台仍为 0），
  /// 若照常落盘就会把刚从 SharedPreferences 读出的恢复进度覆盖掉。
  /// _init() 完成恢复与监听注册后置 false。
  bool _restoringPlaybackState = true;

  /// 恢复曲目首次成为 current 时不要落盘进度 0。
  /// load() 的 timeout 只放弃 Dart 侧等待，底层加载仍可能稍后完成并广播
  /// currentIndex 事件；若此时 _restoringPlaybackState 已置 false，
  /// 首次回调会把刚恢复的进度覆盖成 0（下次启动从开头播）。
  int? _restoreIndex;
  bool _restoreTrackSeen = false;

  /// 播放请求代号：每个「点歌」入口开始时自增。入口内的解析/查库可能
  /// 耗时数秒（慢网络），期间用户又点了别的曲目时，先发后至的旧请求
  /// 不得再改队列、跳转或开播——否则最终播放的是先点的那首（#8）。
  int _playGeneration = 0;
  bool _isStalePlay(int gen) => gen != _playGeneration;

  /// 用户发起新的播放/切歌：递增代际并使在途的音源恢复退避任务全部失效。
  int _bumpPlayGeneration() {
    _recoveryPolicy.invalidatePending();
    return ++_playGeneration;
  }
  double? _volumeBeforeDuck;
  double? _userVolumeBeforeFade;

  final Set<AudioSource> _watchdogUnwedgedSources = {};
  // 在途的 dummy 解析（按实例身份去重）：兜底（当前项）与预解析（下一首）
  // 共享，避免同一占位源被重复 fetch/插入。
  final Map<IndexedAudioSource, Future<void>> _resolvingDummies = {};
  // 每个占位源成为当前项时独立记录「当时是否在播放」，解析替换后据此恢复，
  // 避免当前项兜底解析与下一首预解析并发时共用单个布尔互相覆盖。
  final Map<IndexedAudioSource, bool> _dummyResumeStates = {};
  // 已登记「下载完成后换文件源」的流源（按实例去重）。Apple 平台为避免
  // setAudioSource 超时会向播放器谎报截断长度（约前 45s），导致进度条时长
  // 偏短；流源下载完成后换入文件源，播放器读到真实 moov 时长即恢复。
  final Set<LazyAudioSource> _durationSwapWatched = {};
  bool _needsTrackResync = false;
  Timer? _trackResyncTimer;
  IndexedAudioSource? _lastHandledCurrentSource;
  int _watchdogStallTicks = 0;
  Duration _watchdogLastPosition = Duration.zero;
  AudioSource? _watchdogLastSource;
  // loading 卡死单独计数：正常流源建连+响应头+首包应在 20s 内完成，
  // 永久停在 loading 时普通停滞检测会被跳过，必须单独兜底。
  int _watchdogLoadingTicks = 0;
  AudioSource? _watchdogLoadingSource;
  Duration _watchdogLoadingPosition = Duration.zero;

  // Source error / 卡死自动恢复：带退避（1/2/4 秒）与代际失效的策略，
  // 避免 CDN 抖动时的重建风暴与网络持续故障时无限重建；切歌后丢弃在途
  // 恢复任务，稳定播放时清零计数。保留本地 watchdog 与 guarded seek。
  final _recoveryPolicy = AudioRecoveryPolicy();

  Stream<int?> get sleepTimerStream => _sleepTimerSubject.stream;
  Stream<double> get speedStream => _speedSubject.stream;
  double get currentSpeed => _speedSubject.value;

  static Future<AudioService> _init() async {
    final x = AudioService();
    x._playlistShuffleOrder.weightOfIndex = x._weightOfPlaylistIndex;
    try {
      final restored = await SharedPreferencesService.getPlaylist();
      if (restored != null) {
        await x.playlist.addAll(restored.$1);
      }
      // preload=false：恢复的播放列表可能含几十首真实 LazyAudioSource，
      // preload=true 会让 just_audio 立即加载全部子源，启动时瞬间下载整个
      // 队列（真机日志 47 秒内下载 10 首、缓存反复超限清理）。其余交给播放器
      // 按需预缓冲，保持「当前+下一首」的预取规模。
      //
      // 曲目与进度随 setAudioSource 一并交给原生端加载（#3）：原先先加载
      // 第 0 首、再 seek 到保存的曲目（2 秒超时）、再等就绪后 seek 进度——
      // just_audio 0.10.6 的 seek() 会先 resetInitialSeekValues()，慢网络下
      // 首个 seek 超时即整段跳过，进度丢失从 0 开始（日志 seek index failed,
      // skip restore），且白白下载第 0 首。initialIndex/initialPosition 属于
      // 加载请求本身，超时放行后仍在首次激活时生效。
      final position = await SharedPreferencesService.getPlayPosition();
      final restore = resolveRestoreState(
          restored?.$2, x.playlist.length, position);
      x._restoreIndex = restore?.index;
      final restoreIndex = restore?.index;
      final restorePosition = restore?.position;
      Future<void> loadRestored() => x.player
          .setAudioSource(x.playlist,
              preload: false,
              initialIndex: restoreIndex,
              initialPosition: restorePosition)
          .timeout(const Duration(seconds: 5));
      try {
        await loadRestored();
      } on UnimplementedError catch (e) {
        if (e.toString().contains('setAutomaticallyWaitsToMinimizeStalling')) {
          _logger.warning(
              'AudioService._init: Windows setAutomaticallyWaitsToMinimizeStalling '
              '未实现，忽略并重试加载');
          try {
            await loadRestored();
          } catch (e2) {
            _logger
                .severe('AudioService._init: retry setAudioSource failed: $e2');
          }
        } else {
          rethrow;
        }
      } catch (e) {
        _logger
            .warning('AudioService._init: setAudioSource failed/timeout: $e');
      }

      // 「点播放前曲目/进度显示错误」修复：preload:false 挂载只把
      // initialIndex/initialPosition 记进 just_audio 的内部 load request，
      // idle 平台不会广播 playbackEvent，Dart 层 currentIndex 仍为 null、
      // SequenceState.currentIndex 按 0 回退，position 为 0。于是迷你播放条
      // 与播放页在用户点播放前显示第 0 首 / 0 秒，点播放激活后才跳到正确
      // 曲目和进度。
      //
      // 这里显式 load()：激活平台并按 initialIndex/initialPosition 真正加载
      // 当前曲，原生广播事件后 currentIndex/positionStream 立即同步。只需
      // 加载恢复的那一首（useLazyPreparation:true + preload 队列不整体下载），
      // 不会引发启动预取风暴。不能用 seek() 代替——seek() 会先
      // resetInitialSeekValues() 抹掉 initialIndex，首次激活反而从第 0 首开始。
      // timeout 只放弃 Dart 侧等待，底层加载继续，激活仍按恢复参数进行。
      if (restore != null) {
        try {
          await x.player.load().timeout(const Duration(seconds: 5));
        } catch (e) {
          _logger.warning('AudioService._init: load restored item failed: $e');
        }
      }
      await x.restorePlayMode();

      final sleepTimerMinutes =
          await SharedPreferencesService.getSleepTimerMinutes();
      if (sleepTimerMinutes != null) {
        if (sleepTimerMinutes > 0) {
          await x.setSleepTimer(sleepTimerMinutes);
        }
      }

      final speed = await SharedPreferencesService.getPlaybackSpeed();
      if (speed != null) {
        await x.setPlaybackSpeed(speed);
      }
    } catch (e) {
      _logger.severe('Failed to restore playlist', e);
    }
    try {
      x.session = await AudioSession.instance;
      await x.session.configure(const AudioSessionConfiguration.music());
      await x.hookEvents();
    } catch (e) {
      _logger.severe('AudioService._init: session setup failed', e);
    }
    // 恢复 + 监听注册完成。BehaviorSubject 重放已在 hookEvents 内同步发生，
    // 此刻起切歌/暂停回调的落盘才是真实状态变化，可以正常写入。
    x._restoringPlaybackState = false;
    DatabaseManager.cacheFileGuard = () async {
      final source = x.player.sequenceState.currentSource;
      if (source is LazyAudioSource && source.isLocal) {
        return {(await source.localFile).path};
      }
      return <String>{};
    };
    return x;
  }

  Future<int?> _fetchExactSize(Uri url) async {
    final client = HttpClient();
    try {
      final headers = (await BilibiliService.instance).headers;
      final request = await client.getUrl(url);
      headers?.forEach(request.headers.set);
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
      final response =
          await request.close().timeout(const Duration(seconds: 5));
      int? total;
      if (response.statusCode == HttpStatus.partialContent) {
        final contentRange =
            response.headers.value(HttpHeaders.contentRangeHeader);
        if (contentRange != null && contentRange.contains('/')) {
          total = int.tryParse(contentRange.split('/').last);
        }
      } else if (response.statusCode == HttpStatus.ok &&
          response.contentLength > 0) {
        total = response.contentLength;
      }
      await response.drain();
      return total;
    } catch (e) {
      _logger.warning('fetch exact audio size failed: $e');
      return null;
    } finally {
      client.close();
    }
  }

  Future<List<AudioQualityInfo>?> getCurrentTrackQualities() async {
    final source = player.sequenceState.currentSource;
    if (source == null) return null;
    final tag = source.tag as MediaItem?;
    final extras = tag?.extras;
    if (tag == null || extras == null) return null;
    final bvid = extras['bvid'];
    final cid = extras['cid'];
    if (bvid == null) return null;
    final audios = await (await BilibiliService.instance).getAudio(bvid, cid);
    if (audios == null || audios.isEmpty) return null;
    final currentId = source is LazyAudioSource
        ? source.qualityId
        : extras['qualityId'] as int?;
    final seen = <int>{};
    final uniqueAudios = [
      for (final Audio a in audios)
        if (seen.add(a.id)) a,
    ];
    final sizes = await Future.wait(uniqueAudios.map((a) => a.baseUrl.isNotEmpty
        ? _fetchExactSize(Uri.parse(a.baseUrl))
        : Future<int?>.value()));
    final infos = [
      for (var i = 0; i < uniqueAudios.length; i++)
        AudioQualityInfo(
          id: uniqueAudios[i].id,
          label:
              SharedPreferencesService.audioQualityLabels[uniqueAudios[i].id] ??
                  // durl 回退流沿用 playurl 的视频清晰度 id（16=流畅 360P），
                  // 不是 DASH 音频档位，不在设置选项表里
                  (uniqueAudios[i].id == 16
                      ? '流畅 360P'
                      : '未知音质 (${uniqueAudios[i].id})'),
          sizeBytes: sizes[i],
          isCurrent: uniqueAudios[i].id == currentId,
        ),
    ];
    infos.sort((a, b) => (b.sizeBytes ?? -1).compareTo(a.sizeBytes ?? -1));
    return infos;
  }

  Future<bool> switchCurrentTrackQuality(int qualityId) async {
    final index = player.currentIndex;
    final source = player.sequenceState.currentSource;
    if (source == null || index == null) return false;

    final tag = source.tag as MediaItem?;
    final extras = tag?.extras;
    if (tag == null || extras == null) return false;
    final bvid = extras['bvid'];
    final cid = extras['cid'];
    if (bvid == null || cid == null) return false;
    if (_hijacking) {
      _logger.warning('quality switch: playlist mutation in progress, reject');
      return false;
    }

    _hijacking = true;
    try {
      await SharedPreferencesService.setAudioQuality(qualityId);

      final position = player.position;
      final wasPlaying = player.playing;
      await player.pause();

      if (source is LazyAudioSource) {
        await source.cancelDownload();
      }
      await DatabaseManager.removeCacheEntry(bvid, cid, force: true);

      final curIdx = _indexOfInPlaylist(source);
      if (curIdx == null ||
          !identical(player.sequenceState.currentSource, source)) {
        _logger.warning('quality switch: source no longer current, abort');
        return false;
      }

      final newSource = LazyAudioSource(
        bvid,
        cid,
        localFile: null,
        tag: MediaItem(
          id: tag.id,
          title: tag.title,
          artist: tag.artist,
          artUri: tag.artUri,
          duration: tag.duration,
          extras: {...extras, 'cached': false},
        ),
      );

      _playlistShuffleOrder.anchorAfter(curIdx);
      await doAndSavePlaylist(() async {
        await playlist.insertAll(curIdx + 1, [newSource]);
      });
      final insertIdx = _indexOfInPlaylist(newSource);
      if (insertIdx != null) {
        try {
          await player
              .seek(position, index: insertIdx)
              .timeout(const Duration(seconds: 5));
        } catch (e) {
          _logger.warning('quality switch seek failed: $e');
        }
        if (wasPlaying) await player.play();
      } else {
        _logger.warning('quality switch: new source vanished from playlist');
      }

      await doAndSavePlaylist(() async {
        final oldIdx = _indexOfInPlaylist(source);
        if (oldIdx != null) {
          await playlist.removeAt(oldIdx);
        }
      });
    } finally {
      _hijacking = false;
    }
    _logger.info('Switched quality to $qualityId for $bvid:$cid');
    return true;
  }

  int _weightOfPlaylistIndex(int playlistIndex) {
    final children = playlist.children;
    if (playlistIndex < 0 || playlistIndex >= children.length) return 1;
    return 1;
  }

  Future<void> restorePlayMode() async {
    final mode = await SharedPreferencesService.getPlayMode();
    if (mode == 3) {
      await player.setLoopMode(LoopMode.all);
      await player.setShuffleModeEnabled(true);
    } else {
      await player.setLoopMode(LoopMode.values[mode]);
      await player.setShuffleModeEnabled(false);
    }
  }

  Future<void> setInterrupHandler(bool value) async {
    if (value) {
      await _interruptionEventSubscription?.cancel();
      _interruptionEventSubscription =
          session.interruptionEventStream.listen((event) {
        if (event.begin) {
          switch (event.type) {
            case AudioInterruptionType.duck:
              if (session.androidAudioAttributes?.usage ==
                  AndroidAudioUsage.game) {
                _volumeBeforeDuck ??= player.volume;
                player.setVolume(player.volume / 2);
              }
              _playInterrupted = false;
              break;
            case AudioInterruptionType.pause:
            case AudioInterruptionType.unknown:
              if (player.playing) {
                player.pause();
                _playInterrupted = true;
              }
              break;
          }
        } else {
          switch (event.type) {
            case AudioInterruptionType.duck:
              final volumeBeforeDuck = _volumeBeforeDuck;
              _volumeBeforeDuck = null;
              if (volumeBeforeDuck != null) {
                player.setVolume(min(1.0, volumeBeforeDuck));
              }
              _playInterrupted = false;
              break;
            case AudioInterruptionType.pause:
              if (_playInterrupted) player.play();
              _playInterrupted = false;
              break;
            case AudioInterruptionType.unknown:
              _playInterrupted = false;
              break;
          }
        }
      });
    } else {
      await _interruptionEventSubscription?.cancel();
    }
  }

  Future<void> hookEvents() async {
    try {
      setInterrupHandler(
          await SharedPreferencesService.getReactToInterruption());
      session.becomingNoisyEventStream.listen((_) {
        player.pause();
      });
    } catch (e) {
      _logger.warning('session events not bound: $e');
    }

    player.playbackEventStream.listen((event) {
      if (event.errorCode != null || event.errorMessage != null) {
        _logger.severe(
            'player error: code=${event.errorCode}, message=${event.errorMessage}');
        // 仅记录日志会让播放器永久停在错误态（Android 上必须重启 App）。
        // Source error 本身平台无关，这里统一触发一次带限流的音源重建续播。
        final source = player.sequenceState.currentSource;
        if (source is LazyAudioSource) {
          _recoverCurrentSource(source, reason: 'player error');
        }
      }
    });

    Rx.combineLatest2(player.loopModeStream, player.shuffleModeEnabledStream,
        (a, b) => (a, b)).listen((data) async {
      final (loopMode, shuffleModeEnabled) = data;

      if (shuffleModeEnabled) {
        await SharedPreferencesService.setPlayMode(3);
      } else {
        await SharedPreferencesService.setPlayMode(
            LoopMode.values.indexOf(loopMode));
      }
    });

    player.currentIndexStream.listen((index) {
      if (index == null) return;
      if (_hijacking) {
        _needsTrackResync = true;
        _scheduleTrackResync();
        return;
      }
      // 落盘统一交给 _onTrackIndexChanged 的 setPlaybackState 原子写。
      // 原先这里再单独写一次 currentIndex，与 _onTrackIndexChanged 的两处
      // 写交错，是「序号/进度错配」的第三个竞态来源。
      _onTrackIndexChanged(index);
    });

    // 暂停状态下拖动进度：定时保存不运行，不落盘的话进程被回收后
    // 恢复到拖动前的位置（#22 后台被回收恢复问题）。
    player.positionDiscontinuityStream.listen((d) {
      if (d.reason != PositionDiscontinuityReason.seek ||
          player.playing ||
          player.sequence.isEmpty) {
        return;
      }
      if (_restoringPlaybackState) return;
      unawaited(
          SharedPreferencesService.setPlayPosition(d.event.updatePosition.inSeconds));
    });

    player.playerStateStream.listen((state) async {
      if (state.playing) {
        _startPlayPositionSaving();
      } else {
        _stopPlayPositionSaving();
        // 暂停时也落盘：定时保存只在播放中每 5 秒一次，暂停后（前台服务
        // 随之退出，进程易被回收）重开会回退到最多 5 秒前。
        // 恢复期跳过：恢复后播放器处于暂停态，重放的 state 会写 0 覆盖
        // 刚读出的 initialPosition。
        if (!_restoringPlaybackState &&
            state.processingState != ProcessingState.idle &&
            player.sequence.isNotEmpty) {
          unawaited(
              SharedPreferencesService.setPlayPosition(player.position.inSeconds));
        }
      }
    });

    // 播放停滞 watchdog：所有平台通用。
    // 原实现仅 iOS 且只检测「卡在 0 秒」，但 Android 的 Source error 卡在任意进度、
    // 桌面端边下边播停滞同样会让播放器永久停在 ready/buffering 态。
    // 这里统一按「进度不前进」判定，覆盖所有位置；idle/completed 属正常停滞，
    // loading 则单独设超时兜底（见下方），避免永久卡在元数据加载阶段。
    Timer.periodic(const Duration(seconds: 5), (_) {
      if (_watchdogUnwedgedSources.isNotEmpty) {
        final seq = playlist.sequence;
        _watchdogUnwedgedSources
            .removeWhere((s) => !seq.any((e) => identical(e, s)));
      }
      final state = player.processingState;
      // idle/completed 分别是未加载、播放结束，这些阶段的进度停滞属正常。
      if (!player.playing ||
          state == ProcessingState.idle ||
          state == ProcessingState.completed) {
        _watchdogStallTicks = 0;
        _watchdogLoadingTicks = 0;
        _watchdogLoadingSource = null;
        return;
      }
      final source = player.sequenceState.currentSource;
      if (source is! LazyAudioSource ||
          (source.tag as MediaItem?)?.extras?['bvid'] == null) {
        _watchdogStallTicks = 0;
        _watchdogLoadingTicks = 0;
        _watchdogLoadingSource = null;
        return;
      }
      final position = player.position;

      // loading 卡死：同一音源持续 loading 且进度不动超过 20s 即视为异常。
      // 此前 loading 被当作「正常加载中」直接跳过，导致音源一直拿不到首包、
      // position 恒为 0、所有控制失效却永不恢复（真机日志多次复现）。
      if (state == ProcessingState.loading) {
        if (!identical(source, _watchdogLoadingSource) ||
            position.inSeconds != _watchdogLoadingPosition.inSeconds) {
          _watchdogLoadingSource = source;
          _watchdogLoadingPosition = position;
          _watchdogLoadingTicks = 0;
        } else {
          _watchdogLoadingTicks++;
        }
        if (_watchdogLoadingTicks >= 4 &&
            !_watchdogUnwedgedSources.contains(source)) {
          _watchdogLoadingTicks = 0;
          final idx = player.currentIndex;
          _logger.warning('watchdog: stuck in loading for 20s at '
              '${position.inSeconds}s, recovering source at index=$idx');
          if (idx != null) {
            _recoverCurrentSource(source, reason: 'watchdog loading stall');
          }
        }
        return;
      }
      _watchdogLoadingTicks = 0;
      _watchdogLoadingSource = null;
      if (!identical(source, _watchdogLastSource)) {
        // 刚切换到另一个音源：以新位置为基准重新计数，但不清除 unwedge 保护，
        // 否则 _replaceCurrentSource 刚插入的新音源会立刻被再次判定为卡死。
        _watchdogLastSource = source;
        _watchdogLastPosition = position;
        _watchdogStallTicks = 0;
        return;
      }
      // 按整秒比较：just_audio 的 position 在暂停/命令队列堵塞时仍可能有
      // 毫秒级抖动，直接比较 Duration 会误判为「进度在前进」而永不触发
      // watchdog（日志里表现为 integer 秒数恒定但 watchdog 沉默）。
      if (position.inSeconds != _watchdogLastPosition.inSeconds) {
        // 进度在前进，音源正常；恢复后稳定播放，清零该源的退避计数。
        _watchdogLastPosition = position;
        _watchdogStallTicks = 0;
        _watchdogUnwedgedSources.remove(source);
        _recoveryPolicy.reset(source);
        return;
      }
      _watchdogStallTicks++;
      if (_watchdogStallTicks >= 4 &&
          !_watchdogUnwedgedSources.contains(source)) {
        _watchdogStallTicks = 0;
        final idx = player.currentIndex;
        _logger.warning('watchdog: stalled at ${position.inSeconds}s for 20s, '
            'recovering source at index=$idx');
        if (idx != null) {
          // 走与 Source error 相同的限流恢复，避免两条路径叠加超额重建。
          _recoverCurrentSource(source, reason: 'watchdog stall');
        }
      }
    });
  }

  void _scheduleTrackResync() {
    if (_trackResyncTimer?.isActive ?? false) return;
    _trackResyncTimer = Timer(const Duration(milliseconds: 200), () {
      _trackResyncTimer = null;
      if (_hijacking) {
        _scheduleTrackResync();
        return;
      }
      if (!_needsTrackResync) return;
      _needsTrackResync = false;
      final index = player.currentIndex;
      if (index == null) return;
      _logger.info('track resync after playlist mutation: index=$index');
      _onTrackIndexChanged(index);
      // resync 是同一首歌的源被替换（如换源恢复），并非切歌，进度应保留。
      // 用原子写同步序号与当前进度，避免只写序号留下错配。
      if (!_restoringPlaybackState) {
        unawaited(SharedPreferencesService.setPlaybackState(
            index, player.position.inSeconds));
      }
    });
  }

  /// 播放器进入错误态（如 Source error）后，按退避策略重建当前音源并从原进度续播。
  ///
  /// 重建逻辑本身平台无关（仅操作 playlist 与 player），因此对所有平台开放：
  /// Android 上补上了此前完全缺失的自动恢复；iOS / 桌面端遇到同类错误同样会卡死，
  /// 这层恢复对它们同样有益。进度停滞 watchdog 也复用本方法并共享同一恢复策略，
  /// 避免 Source error 与停滞两条恢复路径叠加导致超额重建。
  /// [AudioRecoveryPolicy] 负责重试上限、1/2/4 秒退避与切歌后的代际失效；
  /// 重建仍走本地 [_replaceCurrentSource]（已验证的 guarded seek 与原子落盘）。
  void _recoverCurrentSource(AudioSource source, {required String reason}) {
    if (source is! LazyAudioSource) return;
    if (_hijacking) return;
    final extras = (source.tag as MediaItem?)?.extras;
    if (extras == null || extras['bvid'] == null) return;

    final task = _recoveryPolicy.schedule(source);
    if (task == null) return; // 已有待执行恢复，或已达到重试上限

    final key = '${extras['bvid']}:${extras['cid']}';
    _logger.warning(
        'auto-recover: $reason, rebuilding $key in ${task.delay.inSeconds}s '
        '(attempt ${task.attempt}/${AudioRecoveryPolicy.maxAttempts})');
    Timer(task.delay, () {
      if (!_recoveryPolicy.consume(task)) return;
      if (_hijacking || !identical(player.sequenceState.currentSource, source)) {
        return;
      }
      // Source error 时 player.playing 已为 false，必须强制续播，否则只是
      // 把「卡死」变成「停在暂停态」，用户仍需手动干预。
      unawaited(_replaceCurrentSource(source, forcePlay: true));
    });
  }

  Future<void> _replaceCurrentSource(AudioSource source,
      {bool forcePlay = false}) async {
    if (source is! LazyAudioSource) return;
    if (_hijacking) return;
    _hijacking = true;
    try {
      final tag = source.tag as MediaItem?;
      if (tag == null) return;
      final extras = tag.extras;
      final bvid = extras?['bvid'];
      final cid = extras?['cid'];
      if (bvid == null) return;
      final position = player.position;
      final wasPlaying = player.playing;
      await source.cancelDownload();
      final file = await source.localFile;
      final curIdx = _indexOfInPlaylist(source);
      if (curIdx == null ||
          !identical(player.sequenceState.currentSource, source)) {
        _logger
            .warning('auto-recover: source no longer current, abort rebuild');
        return;
      }
      _watchdogUnwedgedSources.add(source);
      final fresh = LazyAudioSource(
        bvid,
        cid ?? 0,
        localFile: file.existsSync() ? file : null,
        tag: tag,
      );
      // 重建出的新源继承旧源已尝试次数，避免每次换源都重新获得完整重试配额。
      _recoveryPolicy.inheritAttempt(source, fresh);
      _watchdogUnwedgedSources.add(fresh);
      try {
        _playlistShuffleOrder.anchorAfter(curIdx);
        await doAndSavePlaylist(() async {
          await playlist.insertAll(curIdx + 1, [fresh]);
        });
        final insertIdx = _indexOfInPlaylist(fresh);
        if (insertIdx != null) {
          try {
            await player
                .seek(position, index: insertIdx)
                .timeout(const Duration(seconds: 5));
          } catch (e) {
            _logger.warning('watchdog unwedge seek failed: $e');
          }
          if (wasPlaying || forcePlay) await player.play();
        } else {
          _logger.warning('watchdog: fresh source vanished from playlist');
        }
        await doAndSavePlaylist(() async {
          final oldIdx = _indexOfInPlaylist(source);
          if (oldIdx != null) await playlist.removeAt(oldIdx);
        });
      } catch (e) {
        _logger.warning('auto-recover: playlist rebuild failed: $e');
      }
    } catch (e) {
      // 恢复路径必须吞掉异常，否则 fire-and-forget 调用会产生未捕获的 zone error。
      _logger.warning('auto-recover: rebuild aborted: $e');
    } finally {
      _hijacking = false;
    }
  }

  void _startPlayPositionSaving() {
    _playPositionTimer?.cancel();
    _playPositionTimer = Timer.periodic(
        const Duration(seconds: _historyUpdateInterval), (timer) async {
      final currentSource = player.sequenceState.currentSource;
      if (currentSource == null || !player.playing) {
        return;
      }

      final extras = (currentSource.tag as MediaItem?)?.extras;
      if (extras == null) {
        return;
      }
      if (extras['local'] == true) {
        _historyUpdateCnt++;
        unawaited(DatabaseManager.updatePlayStat(currentSource.tag.id,
            _historyUpdateCnt == 1 ? 1 : 0, _historyUpdateInterval));
        await SharedPreferencesService.setPlayPosition(
            player.position.inSeconds);
        return;
      }
      if (extras['aid'] == null || extras['cid'] == null) {
        return;
      }

      _logger.info('saving play position: ${player.position.inSeconds}');

      _historyUpdateCnt++;
      DatabaseManager.updatePlayStat(extras['bvid'],
          _historyUpdateCnt == 1 ? 1 : 0, _historyUpdateInterval,
          cid: extras['cid'] as int?);
      await SharedPreferencesService.setPlayPosition(player.position.inSeconds);
    });
  }

  void _stopPlayPositionSaving() {
    _playPositionTimer?.cancel();
    _playPositionTimer = null;
  }

  Future<void> setSleepTimer(int? minutes, {DateTime? specificTime}) async {
    _sleepTimer?.cancel();
    _sleepTimer = null;
    _fadeTimer?.cancel();
    _fadeTimer = null;

    final userVolume = _userVolumeBeforeFade;
    _userVolumeBeforeFade = null;
    if (userVolume != null) {
      await player.setVolume(userVolume);
    }

    await SharedPreferencesService.setSleepTimerMinutes(minutes);

    if (minutes == null && specificTime == null) {
      _sleepTimerSubject.add(null);
      return;
    }

    int durationInSeconds;

    if (specificTime != null) {
      final now = DateTime.now();
      final difference = specificTime.difference(now);

      if (difference.isNegative) {
        _sleepTimerSubject.add(null);
        return;
      }

      durationInSeconds = difference.inSeconds;
      await SharedPreferencesService.setSleepTimerMinutes(
          durationInSeconds ~/ 60);
    } else {
      durationInSeconds = minutes! * 60;
    }

    _sleepTimerSubject.add(durationInSeconds);
    _userVolumeBeforeFade = player.volume;
    final deadline = DateTime.now().add(Duration(seconds: durationInSeconds));

    _sleepTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      final remainingSeconds = deadline.difference(DateTime.now()).inSeconds;

      if (remainingSeconds <= 0) {
        player.pause();
        _sleepTimer?.cancel();
        _sleepTimer = null;
        _fadeTimer?.cancel();
        _fadeTimer = null;
        _sleepTimerSubject.add(null);
        SharedPreferencesService.setSleepTimerMinutes(null);
        final userVolume = _userVolumeBeforeFade;
        _userVolumeBeforeFade = null;
        player.setVolume(userVolume ?? 1.0);
      } else if (remainingSeconds <= _fadeOutDuration && _fadeTimer == null) {
        _startFadeOut(remainingSeconds);
      } else {
        _sleepTimerSubject.add(remainingSeconds);
      }
    });
  }

  void _startFadeOut(int remainingSeconds) {
    final startVolume = player.volume;
    final volumeStep = startVolume / remainingSeconds;

    _fadeTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (timer.tick >= remainingSeconds) {
        _fadeTimer?.cancel();
        _fadeTimer = null;
        return;
      }
      final newVolume = startVolume - (volumeStep * timer.tick);
      player.setVolume(newVolume.clamp(0.0, 1.0));
    });
  }

  int? get sleepTimerRemainingSeconds => _sleepTimerSubject.valueOrNull;

  int? _indexOfInPlaylist(Object? source) {
    if (source == null) return null;
    final seq = playlist.sequence;
    for (var i = 0; i < seq.length; i++) {
      if (identical(seq[i], source)) return i;
    }
    return null;
  }

  void _onTrackIndexChanged(int index) {
    final seq = playlist.sequence;
    if (index >= seq.length) return;
    final source = seq[index];
    final extras = (source.tag as MediaItem?)?.extras;
    if (extras == null) return;
    final isCurrentChanged = !identical(source, _lastHandledCurrentSource);

    // Apple 平台流源为快速就绪谎报了截断长度，下载完成后换成文件源
    // 才能让播放器读到真实总时长。仅登记非本地流源，避免重复换源。
    // 放在这里而非 playStats 分支内：批量点歌的源 extras 常无 cid。
    if ((Platform.isIOS || Platform.isMacOS) &&
        source is LazyAudioSource &&
        !source.isLocal) {
      _watchDurationSwap(source);
    }

    if (extras['dummy'] == true) {
      // 占位源成为当前项：立即暂停，避免 1 秒短静音自动切歌引发级联解析。
      // 解析完成后按此刻是否正在播放决定是否续播。
      if (isCurrentChanged) {
        _lastHandledCurrentSource = source;
        _dummyResumeStates[source] = player.playing;
        if (player.playing) player.pause();
      }
      unawaited(_resolveDummySource(source));
    } else if (extras['bvid'] != null) {
      if (isCurrentChanged) {
        _lastHandledCurrentSource = source;
        // dummy 解析出的源 cid=0（懒解析），用 0 更新统计匹配不到任何
        // 数据库行，只是噪音。等真正拿到 cid 的源成为当前项时再统计。
        final cid = extras['cid'];
        if (cid is int && cid > 0) {
          unawaited(DatabaseManager.updatePlayStats(extras['bvid'], cid));
          _logger.info('update play stats for bvid: ${extras['bvid']} cid: $cid');
        }
      }
    }
    if (isCurrentChanged) {
      // 自然切歌时同步落盘序号与进度：下一首通常已被预解析为真实源，
      // 自然切歌不经过 doAndSavePlaylist，进程在后台被杀后会恢复成
      // 「上一首 + 新曲目的进度」。
      //
      // 序号与进度必须一次原子写：原先分两处 unawaited 写，再加
      // currentIndexStream 监听里第三次写序号，三者交错会留下
      // 「新曲序号 + 上一首进度」或「旧序号 + 新进度」的错配。
      // 切歌瞬间 player.position 很可能是上一首结尾（或新曲尚未就绪的 0），
      // 不能当新曲进度落盘——统一写 0，新曲从头；真实进度由定时保存、
      // 暂停落盘与 seek discontinuity 回调维护。
      // 启动恢复期跳过：BehaviorSubject 重放触发的首次回调会覆盖 initialPosition。
      // 另外 load() 超时后底层仍可能延迟广播恢复曲目的 index，那时
      // _restoringPlaybackState 已置 false，首次见到恢复曲目时同样不能
      // 写 0；否则下次启动从开头播（点播放前显示正确但进度被抹掉）。
      final isDeferredRestore =
          index == _restoreIndex && !_restoreTrackSeen;
      if (isDeferredRestore) _restoreTrackSeen = true;
      if (!_restoringPlaybackState && !isDeferredRestore) {
        unawaited(SharedPreferencesService.setPlaybackState(index, 0));
      }
      _historyUpdateCnt = 0;
      // 预解析只由真实切歌驱动：每次只解析「播放序下一首」一首。
      // 绝不在解析完成回调里链式预解析——那会在数秒内把整个队列全部解析，
      // 又变回批量下载风暴（真机历史教训）。
      _schedulePreResolveAhead();
    }
  }

  /// Apple 平台的流源为规避 setAudioSource 超时会向播放器谎报截断长度
  /// （约前 45s 数据），进度条因此把 3 分钟的歌显示成 2 分多。下载完成后
  /// 该源仍是当前项时，换成指向缓存文件的同源重建，播放器重新读到 moov
  /// 里的真实时长即可恢复。只换一次（实例去重），失败不影响继续播放。
  void _watchDurationSwap(LazyAudioSource source) {
    if (!_durationSwapWatched.add(source)) return;
    source.downloadComplete.then((_) async {
      _durationSwapWatched.remove(source);
      // 只有被截断长度的超大音源才需要换源恢复真实时长。普通歌曲本就
      // 通告完整长度，跳过换源可避免下载完成后一次无谓的 seek 抖动。
      if (!source.advertisedLengthWasCapped) return;
      if (_hijacking) return;
      if (!identical(player.sequenceState.currentSource, source)) return;
      final file = await source.localFile;
      // 下载完成回调里 .part 已改名为主文件；复核时效性与文件存在性。
      if (!file.existsSync()) return;
      if (_hijacking ||
          !identical(player.sequenceState.currentSource, source)) {
        return;
      }
      _logger.info('duration swap: ${source.bvid} downloaded, '
          'replace with file source to restore real duration');
      await _replaceCurrentSource(source);
    }, onError: (_) {
      _durationSwapWatched.remove(source);
    });
  }

  /// 提前把播放序下一首的占位源替换为真实源，使自然切歌无需等待网络。
  /// nextIndex 已含 shuffle/loop 语义；单曲循环与队尾时无事可做。
  void _schedulePreResolveAhead() {
    final current = player.currentIndex;
    final next = player.nextIndex;
    if (current == null || next == null || next == current) return;
    final seq = playlist.sequence;
    if (next >= seq.length) return;
    final source = seq[next];
    final extras = (source.tag as MediaItem?)?.extras;
    if (extras == null || extras['dummy'] != true) return;
    unawaited(_resolveDummySource(source));
  }

  Future<void> _resolveDummySource(IndexedAudioSource dummy) {
    final inflight = _resolvingDummies[dummy];
    if (inflight != null) return inflight;
    final f = _doResolveDummy(dummy);
    _resolvingDummies[dummy] = f;
    unawaited(f.catchError((Object e) {
      _logger.warning('resolve dummy failed: $e');
    }).whenComplete(() {
      if (identical(_resolvingDummies[dummy], f)) {
        _resolvingDummies.remove(dummy);
      }
    }));
    return f;
  }

  Future<void> _doResolveDummy(IndexedAudioSource dummy) async {
    // 无论解析成功与否都要消费这次的播放状态：失败时若播放器被暂停过，
    // 必须恢复，否则用户会停在暂停态。
    final shouldResume = _dummyResumeStates.remove(dummy) ?? false;
    var handedOff = false;
    if (_hijacking && !await _waitMutationFree()) {
      if (shouldResume) await player.play();
      return;
    }
    final dummyIdx = _indexOfInPlaylist(dummy);
    if (dummyIdx == null) {
      if (shouldResume) await player.play();
      return;
    }
    _hijacking = true;
    try {
      final tag = dummy.tag as MediaItem?;
      if (tag == null) return;
      final bvid = tag.id;
      // 等待锁期间占位源可能已被移除，重新确认后再插入。
      if (_indexOfInPlaylist(dummy) == null) return;
      final isCurrent = identical(player.sequenceState.currentSource, dummy);
      // 把 meta 里的 aid 补进 tag：评论/收藏/字幕都依赖 extras['aid']，
      // dummy 源原本只有 bvid，恢复播放列表后 aid 会存成 0，评论失效。
      // meta 在 playByBvids 前已由 getMetas 缓存，这里是本地查询。
      final meta = await DatabaseManager.getMeta(bvid);
      // 再确认一次：await 期间占位源可能已被移除。
      if (_indexOfInPlaylist(dummy) == null) return;
      // 用与 playByBvids 未缓存项一致的方式重建（cid=0 懒解析首个分P），
      // 去掉 dummy 标记，避免解析后的真实源再被当作占位源处理。
      final fresh = LazyAudioSource(
        bvid,
        0,
        localFile: null,
        tag: MediaItem(
          id: tag.id,
          title: tag.title,
          artUri: tag.artUri,
          artist: tag.artist,
          duration: tag.duration,
          extras: {
            'bvid': bvid,
            if (meta != null && meta.aid > 0) 'aid': meta.aid,
          },
        ),
      );
      _playlistShuffleOrder.anchorAfter(dummyIdx);
      await doAndSavePlaylist(() async {
        await playlist.insertAll(dummyIdx + 1, [fresh]);
      });
      final freshIdx = _indexOfInPlaylist(fresh);
      if (freshIdx == null) {
        _logger.warning('resolve dummy: fresh source vanished');
        return;
      }
      if (isCurrent && identical(player.sequenceState.currentSource, dummy)) {
        try {
          await player
              .seek(Duration.zero, index: freshIdx)
              .timeout(const Duration(seconds: 5));
        } catch (e) {
          _logger.warning('resolve dummy seek failed: $e');
        }
        if (shouldResume) await player.play();
        // 播放焦点已交给 fresh（无论 seek 成败），finally 不再重复 play。
        handedOff = true;
      }
      await doAndSavePlaylist(() async {
        final oldIdx = _indexOfInPlaylist(dummy);
        if (oldIdx != null) await playlist.removeAt(oldIdx);
      });
      _logger.info('resolved dummy: $bvid (wasCurrent=$isCurrent)');
    } catch (e) {
      _logger.warning('resolve dummy aborted: $e');
    } finally {
      _hijacking = false;
      // 当前项占位源解析失败时播放器可能停在暂停态，恢复播放让静音自然
      // 播完并切到下一首（降级），绝不把用户留在暂停中。预解析下一首时
      // shouldResume 为 false，不受影响。
      if (shouldResume && !handedOff) await player.play();
    }
  }

  Future<bool> _waitMutationFree(
      {Duration timeout = const Duration(seconds: 30)}) async {
    final deadline = DateTime.now().add(timeout);
    while (_hijacking) {
      if (DateTime.now().isAfter(deadline)) {
        _logger.warning('wait for playlist mutation lock timed out');
        return false;
      }
      await Future.delayed(const Duration(milliseconds: 100));
    }
    return true;
  }

  /// 在持锁临界区内定位到指定音源。
  ///
  /// seek 会等待目标音源完成加载；当音源卡在边下边播时它可能无法返回，
  /// 一旦在持锁期间挂起，_hijacking 将永久为 true，后续所有播放列表变更
  /// 都会排队超时（日志中的 "wait for playlist mutation lock timed out" 风暴）。
  /// 因此这里加超时兜底，确保 finally 一定能释放锁。
  Future<void> _seekInCriticalSection(Duration position, {int? index}) async {
    const timeout = Duration(seconds: 5);
    final sw = Stopwatch()..start();
    try {
      // just_audio 在 loading 态调 seek() 会静默忽略（不抛错也不执行），
      // 若不等待就当作成功，会停留在旧曲目/索引（点 A 播 B）。
      while (player.processingState == ProcessingState.loading) {
        final remaining = timeout - sw.elapsed;
        if (remaining <= Duration.zero) return;
        await player.processingStateStream
            .firstWhere((s) => s != ProcessingState.loading)
            .timeout(remaining);
      }
      final remaining = timeout - sw.elapsed;
      if (remaining <= Duration.zero) return;
      await player.seek(position, index: index).timeout(remaining);
    } catch (e) {
      _logger.warning('critical-section seek failed (index=$index): $e');
    }
  }

  Future<void> playByBvid(String bvid, {int? preferCid}) async {
    _logger.info('Playing by BVID: $bvid (preferCid: $preferCid)');
    final gen = _bumpPlayGeneration();
    // 不在这里预先 pause：一旦后续加载/等锁失败并提前 return，播放器会被
    // 永久留在暂停态（用户看到「点歌后停住、不跳转」）。seek 到目标音源后
    // 末尾的 play() 足以开始播放，无需预先暂停。
    List<IndexedAudioSource>? srcs;
    try {
      srcs = await (await BilibiliService.instance).getAudios(bvid);
    } catch (e) {
      _logger.warning('Failed to get audio sources: $e');
      srcs = await DatabaseManager.getLocalAudioList(bvid);
    }
    if (srcs == null) {
      _logger.warning('No audio sources found for BVID: $bvid');
      return;
    }
    final excludedCids = await DatabaseManager.getExcludedParts(bvid);
    for (var cid in excludedCids) {
      srcs.removeWhere((src) => src.tag.extras?['cid'] == cid);
    }
    if (_isStalePlay(gen)) return;

    final idx = await _addUniqueSourcesToPlaylist(srcs,
        insertIndex: (player.currentIndex ?? playlist.length - 1) + 1);
    if (idx != null) {
      if (!await _waitMutationFree() || _isStalePlay(gen)) return;
      _hijacking = true;
      try {
        int target = idx;
        if (preferCid != null) {
          final i = playlist.children.indexWhere((c) =>
              c is IndexedAudioSource &&
              c.tag is MediaItem &&
              (c.tag as MediaItem).extras?['bvid'] == bvid &&
              (c.tag as MediaItem).extras?['cid'] == preferCid);
          if (i >= 0) {
            target = i;
            _logger.info('Located to part cid=$preferCid at index $i');
          }
        }
        await _seekToIndex(target);
      } finally {
        _hijacking = false;
      }
      if (_isStalePlay(gen)) return;
    }
    await player.play();
  }

  /// 定位到队列第 [index] 项（播放入口专用，#7 冷启动首播索引）。
  ///
  /// just_audio 0.10.6 缺陷：_init 对空队列以 preload:false 挂载时播放器
  /// 本就未激活，_setPlatformActive(false) 直接返回，残留的
  /// _PluginLoadRequest 永不清除；idle 期间 seek 只把它的 initialIndex
  /// 置 null，而首次激活取 `request?.initialSeekValues ?? currentIndex`
  /// ——getter 恒返回非空 record，回退不生效，从索引 0 开始加载。表现为
  /// 全新安装/启动时队列为空，首次点歌「点第 N 首播第 1 首」。
  /// idle 态改为带 initialIndex 重新挂载并加载，此后即为正常激活态。
  ///
  /// 注意：本地恢复的播放列表是真实 LazyAudioSource（非上游的 dummy 静音源），
  /// 这里显式 preload:false，避免重新挂载时把整个队列全部下载。
  Future<void> _seekToIndex(int index,
      {Duration position = Duration.zero}) async {
    if (player.processingState != ProcessingState.idle) {
      await _seekInCriticalSection(position, index: index);
      return;
    }
    try {
      await player
          .setAudioSource(playlist,
              preload: false, initialIndex: index, initialPosition: position)
          .timeout(const Duration(seconds: 5));
    } catch (e) {
      // 超时则底层加载继续，激活仍按 initialIndex 进行
      _logger.warning('_seekToIndex: setAudioSource failed/timeout: $e');
    }
  }

  Future<void> playByBvids(List<String> bvids, {int index = 0}) async {
    if (bvids.isEmpty) return;
    final gen = _bumpPlayGeneration();

    // getMetas 会跳过缺元数据的 bvid，srcs 可能短于 bvids 且其后条目
    // 整体前移：按 bvid 而非下标定位点击曲目（原实现直接用下标，越界
    // 钳制到 0），避免收藏夹首次同步中点击播放错位（#10）。
    final targetBvid =
        index >= 0 && index < bvids.length ? bvids[index] : null;
    var metas = await DatabaseManager.getMetas(bvids);
    if (targetBvid != null && !metas.any((m) => m.bvid == targetBvid)) {
      // 点击曲目本身缺元数据：补拉后重查（getVidDetail 会落库）。
      await (await BilibiliService.instance).getVidDetail(bvid: targetBvid);
      metas = await DatabaseManager.getMetas(bvids);
    }
    if (metas.isEmpty) return;

    // 同样不在开头 pause，避免等锁失败时把播放器留在暂停态。
    if (!await _waitMutationFree() || _isStalePlay(gen)) return;
    _hijacking = true;

    var targetIndex = 0;
    try {
      final srcs = <IndexedAudioSource>[];
      // 按 bvid 定位点击曲目：metas 跳过缺元数据项时会整体前移，用原始
      // 下标 i==index 会点 A 播 B（收藏夹首次同步中尤其明显，#10）。
      final targetMetaIdx = targetBvid == null
          ? 0
          : metas.indexWhere((m) => m.bvid == targetBvid);
      final effectiveIdx = targetMetaIdx < 0 ? 0 : targetMetaIdx;
      // 静音占位源：只给未被选中、且无本地缓存的远项使用。它们不触发任何
      // 网络请求，播放滚动到时再解析为真实音源（见 _onTrackIndexChanged）。
      // 这样一次点 18 首只有「当前 + 下一首」两路下载，而不是 18 路并发。
      final dummyUri = await resolveSilentAudioUri();

      for (var i = 0; i < metas.length; i++) {
        if (i == effectiveIdx) targetIndex = srcs.length;
        final meta = metas[i];

        final cachedSrcs = await DatabaseManager.getLocalAudioList(meta.bvid);
        if (cachedSrcs != null && cachedSrcs.isNotEmpty) {
          // 已缓存的本地源读取不产生下载，可全部直接加入。
          srcs.addAll(cachedSrcs);
        } else if (i == effectiveIdx || i == effectiveIdx + 1) {
          // 当前项与下一首立即解析，保证点播即响、切歌无缝。
          srcs.add(LazyAudioSource(
            meta.bvid,
            0,
            localFile: null,
            tag: MediaItem(
              id: meta.bvid,
              title: meta.title,
              artUri: Uri.tryParse(meta.artUri),
              artist: meta.artist,
              duration: Duration(seconds: meta.duration),
              // 补上 aid：评论/收藏/字幕依赖 extras['aid']，只写 bvid 会让
              // 这些歌恢复后 aid=0，评论数为空且点击无反应。
              extras: {'bvid': meta.bvid, 'aid': meta.aid},
            ),
          ));
        } else {
          srcs.add(AudioSource.uri(
            dummyUri,
            tag: MediaItem(
              id: meta.bvid,
              title: meta.title,
              artUri: Uri.tryParse(meta.artUri),
              artist: meta.artist,
              duration: Duration(seconds: meta.duration),
              extras: {
                'bvid': meta.bvid,
                'dummy': true,
                if (meta.parts != null && meta.parts! > 1) 'parts': meta.parts,
              },
            ),
          ));
        }
      }

      if (targetIndex >= srcs.length) targetIndex = 0;

      await doAndSavePlaylist(() async {
        await playlist.clear();
        await playlist.addAll(srcs);
      });

      await _seekToIndex(targetIndex);
    } finally {
      _hijacking = false;
    }
    if (_isStalePlay(gen)) return;

    await player.play();
  }

  Future<void> playLocalAudio(String bvid, int cid) async {
    final gen = _bumpPlayGeneration();
    final cachedSource = await DatabaseManager.getLocalAudio(bvid, cid);
    if (cachedSource == null || _isStalePlay(gen)) {
      return;
    }
    final idx = await _addUniqueSourcesToPlaylist([cachedSource],
        insertIndex: (player.currentIndex ?? playlist.length - 1) + 1);

    if (idx != null) {
      if (!await _waitMutationFree() || _isStalePlay(gen)) return;
      _hijacking = true;
      try {
        await _seekToIndex(idx);
      } finally {
        _hijacking = false;
      }
    }
    if (_isStalePlay(gen)) return;
    await player.play();
  }

  Future<void> addToPlaylistCachedAudio(String bvid, int cid) async {
    final cachedSource = await DatabaseManager.getLocalAudio(bvid, cid);
    if (cachedSource == null) {
      return;
    }
    await _addUniqueSourcesToPlaylist([cachedSource],
        insertIndex: (player.currentIndex ?? playlist.length - 1) + 1);
  }

  Future<void> playLocalTracks(List<LocalTrack> tracks,
      {int index = 0, bool shuffle = false}) async {
    if (tracks.isEmpty) return;
    if (shuffle) {
      index = Random().nextInt(tracks.length);
    }
    _logger.info(
        'Playing ${tracks.length} local tracks from index $index (shuffle=$shuffle)');
    final srcs = tracks.map(LocalMusicService.buildSource).toList();
    final gen = _bumpPlayGeneration();
    if (!await _waitMutationFree() || _isStalePlay(gen)) return;
    _hijacking = true;
    try {
      await doAndSavePlaylist(() async {
        await playlist.clear();
        await playlist.addAll(srcs);
      });
      if (index >= srcs.length) index = 0;
      await _seekToIndex(index);
      if (index < srcs.length &&
          !identical(player.sequenceState.currentSource, srcs[index])) {
        try {
          await player.processingStateStream
              .firstWhere((s) => s == ProcessingState.ready)
              .timeout(const Duration(seconds: 5));
          await _seekToIndex(index);
        } catch (e) {
          _logger.warning('playLocalTracks retry seek failed: $e');
        }
      }
    } finally {
      _hijacking = false;
    }
    if (_isStalePlay(gen)) return;
    if (shuffle) {
      await player.setLoopMode(LoopMode.all);
      await player.setShuffleModeEnabled(true);
    }
    await player.play();
  }

  Future<void> playLocalTrackById(int localId) async {
    final track = await DatabaseManager.getLocalTrackById(localId);
    if (track == null) {
      _logger.warning('local track $localId missing, prune its play stat');
      await DatabaseManager.removePlayStat('local_$localId');
      return;
    }
    await playLocalTracks([track]);
  }

  Future<void> appendLocalTracks(List<LocalTrack> tracks) async {
    if (tracks.isEmpty) return;
    final srcs = tracks.map(LocalMusicService.buildSource).toList();
    await _addUniqueSourcesToPlaylist(srcs,
        insertIndex: (player.currentIndex ?? playlist.length - 1) + 1);
  }

  Future<void> appendPlaylist(String bvid,
      {int? insertIndex, Map<String, dynamic>? extraExtras}) async {
    final srcs = await (await BilibiliService.instance).getAudios(bvid);
    final excludedCids = await DatabaseManager.getExcludedParts(bvid);
    for (var cid in excludedCids) {
      srcs?.removeWhere((src) => src.tag.extras?['cid'] == cid);
    }
    if (srcs == null) {
      return;
    }
    await _addUniqueSourcesToPlaylist(srcs,
        insertIndex: insertIndex, extraExtras: extraExtras);
  }

  Future<void> appendCachedPlaylist(String bvid,
      {int? insertIndex, Map<String, dynamic>? extraExtras}) async {
    final srcs = await DatabaseManager.getLocalAudioList(bvid);
    final excludedCids = await DatabaseManager.getExcludedParts(bvid);
    for (var cid in excludedCids) {
      srcs?.removeWhere((src) => src.tag.extras?['cid'] == cid);
    }
    if (srcs == null) {
      return;
    }
    await _addUniqueSourcesToPlaylist(srcs,
        insertIndex: insertIndex, extraExtras: extraExtras);
  }

  Future<void> doAndSavePlaylist(Future<void> Function() func) async {
    await func();
    await SharedPreferencesService.savePlaylist(
        playlist, player.currentIndex ?? 0);
  }

  Future<bool> mutatePlaylist(Future<void> Function() func) async {
    final lockAcquired = await _waitMutationFree();
    if (!lockAcquired) {
      _logger.warning('mutation timeout, aborting playlist mutation');
      return false;
    }
    _hijacking = true;
    try {
      await doAndSavePlaylist(func);
      return true;
    } finally {
      _hijacking = false;
    }
  }

  static bool _isSameMedia(MediaItem a, MediaItem b) {
    final aLocal = a.extras?['local'] == true;
    final bLocal = b.extras?['local'] == true;
    if (aLocal || bLocal) {
      return aLocal &&
          bLocal &&
          a.extras?['filePath'] != null &&
          a.extras?['filePath'] == b.extras?['filePath'];
    }
    return a.extras?['bvid'] != null &&
        a.extras?['bvid'] == b.extras?['bvid'] &&
        a.extras?['cid'] == b.extras?['cid'];
  }

  Future<int?> _addUniqueSourcesToPlaylist(List<IndexedAudioSource> sources,
      {int? insertIndex, Map<String, dynamic>? extraExtras}) async {
    int? ret;
    final uniqueSources = <IndexedAudioSource>[];
    if (!await _waitMutationFree()) {
      _logger.warning('mutation timeout, aborting addUniqueSources');
      return null;
    }
    _hijacking = true;
    try {
      for (var source in sources) {
        if (source.tag is! MediaItem) {
          continue;
        }
        final mediaItem = source.tag as MediaItem;
        final duplicatePos = playlist.children.indexWhere((child) =>
            child is IndexedAudioSource &&
            child.tag is MediaItem &&
            _isSameMedia(child.tag as MediaItem, mediaItem));
        final pendingPos = uniqueSources.indexWhere((child) =>
            child.tag is MediaItem &&
            _isSameMedia(child.tag as MediaItem, mediaItem));

        if (duplicatePos == -1 && pendingPos == -1) {
          if (extraExtras != null) {
            mediaItem.extras?.addAll(extraExtras);
          }
          uniqueSources.add(source);
          ret ??= insertIndex != null
              ? insertIndex + uniqueSources.length - 1
              : playlist.length + uniqueSources.length - 1;
        } else if (duplicatePos != -1) {
          ret = duplicatePos;
        } else {
          ret ??= insertIndex != null
              ? insertIndex + pendingPos
              : playlist.length + pendingPos;
        }
      }
      if (uniqueSources.isNotEmpty) {
        final index = insertIndex;
        await doAndSavePlaylist(() async {
          if (index != null) {
            await playlist.insertAll(index, uniqueSources);
          } else {
            await playlist.addAll(uniqueSources);
          }
        });
      }
    } finally {
      _hijacking = false;
    }
    return ret;
  }

  Future<void> setPlaybackSpeed(double speed) async {
    if (speed < 0.25 || speed > 3.0) {
      return;
    }

    await player.setSpeed(speed);
    _speedSubject.add(speed);
    await SharedPreferencesService.setPlaybackSpeed(speed);
    _logger.info('Playback speed set to: $speed');
  }
}
