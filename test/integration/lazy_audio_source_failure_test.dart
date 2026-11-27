// 失败收尾回归测试：验证 playurl 解析失败后 LazyAudioSource.request() 以
// error 结束，而不是让等待者永久挂起（卡死根因）。
//
// 背景：上游 #1 定向移植只搬了「失败收尾」(_failDownload) 而保留本地
// ReplaySubject 缓冲层。request() 里 _fetch() 若在 listen 挂接前失败
// （playurl 风控/DNS/TLS/5xx），流内 onError 不会运行，必须靠 catchError
// 调 _failDownload 结束所有 _requests，否则等待同曲下载的实例永久挂死。
//
// 用非法 cid 令 getAudio 返回 null → uri getter 抛异常 → 走上述失败路径。
// 依赖 BMSC_LIVE=1（真实网络），无需登录态（非法 cid 匿名即返回 null）。
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:io';

import 'package:bmsc/audio/lazy_audio_source.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:test/test.dart';

import '../helpers/live_env.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  group('失败收尾：playurl 解析失败不得挂死等待者', () {
    test('非法 cid → request() 在 15s 内结束（不永久 pending）', () async {
      final temp = File(
          '${Directory.systemTemp.path}/bmsc_failure_test_${DateTime.now().microsecondsSinceEpoch}.m4a');
      final source = LazyAudioSource(
        'BV1GJ411x7h7',
        99999999, // 非法 cid，getAudio 返回 null
        localFile: temp,
      );

      // request() 内部 _response = _fetch().catchError(...) 返回 error future
      // 从未被消费，会作为 unhandled error 冒泡；用独立 zone 兜住，避免在
      // test zone 判失败（该行为是既有的，与本测试要验证的「不挂死」无关）。
      final unhandled = <Object>[];
      final done = Completer<Object?>();
      runZonedGuarded(() async {
        Object? outcome;
        try {
          await source.request(0, 1024).timeout(const Duration(seconds: 15));
        } on TimeoutException {
          outcome = 'TIMEOUT-挂死';
        } catch (e) {
          outcome = e; // 预期的失败：uri getter 抛「无法解析音频地址」
        }
        done.complete(outcome);
      }, (Object error, StackTrace stack) {
        unhandled.add(error);
      });

      final outcome = await done.future.timeout(const Duration(seconds: 20));

      // 核心断言：失败后请求必须在 15s 内结束，并且是 error 而非成功产出流。
      // 若 _failDownload 未 fail _requests，等待者会永久 pending 直到 15s 超时。
      expect(outcome, isNot('TIMEOUT-挂死'),
          reason: '失败后 15s 未结束：_failDownload 未 fail _requests，等待者永久挂起');
      expect(outcome, isA<Exception>(),
          reason: '非法 cid 应以 error 结束（而非成功产出音频流），实际: $outcome');

      if (temp.existsSync()) temp.deleteSync();
    }, skip: isLive ? null : 'BMSC_LIVE=1 时启用（需真实 playurl 接口）');
  });
}
