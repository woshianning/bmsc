// ignore_for_file: deprecated_member_use
// 播放状态落盘回归测试：序号与进度必须成对一致、savePlaylist 必须真正 await。
//
// 背景（本地修复）：
// 1. 切歌时 setCurrentIndex / setPlayPosition 是两处独立 unawaited 写，
//    再加 currentIndexStream 监听第三次写序号，三者交错会留下
//    「新曲序号 + 上一首进度」的错配，恢复后新曲从接近结尾处开始。
//    现改为 setPlaybackState 一次原子写两键。
// 2. savePlaylist 原实现是 async 内 fire-and-forget 调 _savePlaylist，
//    调用方 await 后立即返回、队列可能尚未落盘；现改为 return 交回写入链。
library;

import 'package:bmsc/service/audio_service.dart' show resolveRestoreState;
import 'package:bmsc/service/shared_preferences_service.dart';
import 'package:flutter/widgets.dart';
import 'package:just_audio/just_audio.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:test/test.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('播放状态落盘', () {
    test('setPlaybackState 一次写入序号与进度，读回成对一致', () async {
      await SharedPreferencesService.setPlaybackState(7, 125);
      final prefs = await SharedPreferencesService.instance;
      expect(prefs.getInt('currentIndex'), 7);
      expect(prefs.getInt('play_position'), 125);
    });

    test('连续切歌后不残留旧进度（序号与进度同批更新）', () async {
      await SharedPreferencesService.setPlaybackState(2, 0);
      await SharedPreferencesService.setPlaybackState(9, 300);
      final prefs = await SharedPreferencesService.instance;
      expect(prefs.getInt('currentIndex'), 9, reason: '序号应为最后一次切歌值');
      expect(prefs.getInt('play_position'), 300,
          reason: '进度应为与序号同批写入的值，而非上一批残留');
    });

    test('savePlaylist await 返回后队列与序号已落盘', () async {
      final playlist = ConcatenatingAudioSource(children: const []);
      await SharedPreferencesService.savePlaylist(playlist, 3);
      final prefs = await SharedPreferencesService.instance;
      expect(prefs.getString('playlist'), isNotNull,
          reason: 'await savePlaylist 后队列应已写入，fire-and-forget 会失败');
      expect(prefs.getInt('currentIndex'), 3);
      expect(prefs.getString('playlist'), '[]');
    });
  });

  group('启动恢复参数（点播放前 UI 显示正确曲目/进度）', () {
    test('保存的曲目在范围内时按该曲目与进度恢复', () {
      final r = resolveRestoreState(4, 10, 125);
      expect(r, isNotNull);
      expect(r!.index, 4);
      expect(r.position, const Duration(seconds: 125));
    });

    test('进度为 0 时仍指向保存曲目，不回退到第 0 首', () {
      final r = resolveRestoreState(6, 10, 0);
      expect(r, isNotNull);
      expect(r!.index, 6, reason: '进度 0 不应导致恢复序号丢失');
      expect(r.position, Duration.zero);
    });

    test('序号越界或负数时不恢复（避免非法 index）', () {
      expect(resolveRestoreState(10, 10, 5), isNull);
      expect(resolveRestoreState(12, 10, 5), isNull);
      expect(resolveRestoreState(-1, 10, 5), isNull);
      expect(resolveRestoreState(null, 10, 5), isNull);
      expect(resolveRestoreState(0, 0, 5), isNull,
          reason: '空队列不应恢复任何曲目');
    });
  });
}
