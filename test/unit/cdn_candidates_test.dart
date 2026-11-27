import 'package:bmsc/audio/lazy_audio_source.dart';
import 'package:test/test.dart';

/// CDN 候选排序回归测试（#19）：PCDN 节点必须排在正规 CDN 之后，
/// backup_url 才能作为真正可用的备援而不是首选连不上的节点。
void main() {
  group('orderCdnCandidates', () {
    test('PCDN 排在正规 CDN 之后，同类保持原顺序', () {
      final urls = [
        'https://xy1.mcdn.bilivideo.cn:8082/1.m4a',
        'https://upos-sz-mirrorali.bilivideo.com/1.m4a',
        'https://xy2.mcdn.bilivideo.cn:8082/1.m4a',
        'https://upos-sz-mirrorhw.bilivideo.com/1.m4a',
      ];
      final ordered = LazyAudioSource.orderCdnCandidates(urls);
      expect(
        ordered.map((u) => u.host).toList(),
        [
          'upos-sz-mirrorali.bilivideo.com',
          'upos-sz-mirrorhw.bilivideo.com',
          'xy1.mcdn.bilivideo.cn',
          'xy2.mcdn.bilivideo.cn',
        ],
      );
    });

    test('szbdyd.com 也视为 PCDN 后置', () {
      final ordered = LazyAudioSource.orderCdnCandidates([
        'https://a.szbdyd.com/1.m4a',
        'https://upos.bilivideo.com/1.m4a',
      ]);
      expect(
        ordered.map((u) => u.host).toList(),
        ['upos.bilivideo.com', 'a.szbdyd.com'],
      );
    });

    test('过滤无效 URL 与去重，保留首个出现顺序', () {
      final ordered = LazyAudioSource.orderCdnCandidates([
        'not a url',
        'https://upos.bilivideo.com/1.m4a',
        'https://upos.bilivideo.com/1.m4a',
        '',
        'https://upos2.bilivideo.com/1.m4a',
      ]);
      expect(
        ordered.map((u) => u.host).toList(),
        ['upos.bilivideo.com', 'upos2.bilivideo.com'],
      );
    });

    test('全是 PCDN 时保持原顺序（仍有可用备援链）', () {
      final ordered = LazyAudioSource.orderCdnCandidates([
        'https://xy2.mcdn.bilivideo.cn/1.m4a',
        'https://xy1.mcdn.bilivideo.cn/1.m4a',
      ]);
      expect(
        ordered.map((u) => u.host).toList(),
        ['xy2.mcdn.bilivideo.cn', 'xy1.mcdn.bilivideo.cn'],
      );
    });
  });
}
