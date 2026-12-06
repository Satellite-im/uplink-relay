import 'dart:convert';
import 'dart:io';

import 'package:ghost_relay/circle_link.dart';
import 'package:ghost_relay/federation.dart';
import 'package:test/test.dart';

import 'fed_support.dart';

/// A circle relay's link to the official relays (lib/circle_link.dart, lib/federation.dart; docs/CIRCLE_RELAYS.md in
/// the app, section 3): a relay with no address shows its circles' grants as it dials, and an official relay with
/// circles on keeps it linked while one is good, drops it when the last runs out or is withdrawn, and links so many
/// for one circle and in all.
///
/// Grants here are checked for their shape, relay and time alone ([shapeOnlyGrants]); their signatures are stage 2's
/// verifier's, tested with it.
void main() {
  late FakeNet net;
  late Directory dir;

  setUp(() {
    net = FakeNet();
    dir = Directory.systemTemp.createTempSync('circle_link_test');
  });
  tearDown(() => dir.deleteSync(recursive: true));

  /// A room's hash, from one letter.
  String room(String c) => c * 64;

  /// A grant for [relay] in [roomHash], good for [days] from the test's clock.
  Map<String, Object?> grant(String relay, String roomHash, {num days = 90}) => {
        't': 'relay-grant',
        'v': 1,
        'relay': relay,
        'room': roomHash,
        'owner': 'a' * 32,
        'disk': 1 << 30,
        'up': 0,
        'down': 0,
        'until': net.clock.add(Duration(minutes: (days * 24 * 60).round())).millisecondsSinceEpoch,
        'by': 'a' * 32,
        'key': '02${'b' * 64}',
        'roster': '',
        'addr': 'ghost-relay://$relay?via=${Uri.encodeQueryComponent('wss://o.test/hub')}',
        'sig': 'c2ln',
      };

  /// A circle relay with no address, linked through [official] and keeping [keep], with its grants file at [name]
  /// (written once its name is known, by [write]).
  TestRelay circleRelay(String host, TestRelay official, {int seed = 7, List<String> keep = const []}) =>
      TestRelay(net, host, seed: seed, public: false, via: official.url, keep: keep, grantsFile: '${dir.path}/$host.json');
  void write(TestRelay c, List<Map<String, Object?>> grants) => File('${dir.path}/${c.host}.json').writeAsStringSync(jsonEncode({'grants': grants}));

  /// The official relay's answer to [c]'s hello, as [c] heard it.
  Map answerTo(TestRelay c, TestRelay official) => net.made[official.url]!.last.heard.whereType<Map>().firstWhere((m) => m.containsKey('ok'));
  Map helloOf(TestRelay c, TestRelay official) => net.made[official.url]!.last.other.heard.whereType<Map>().firstWhere((m) => m['fed'] == 1);

  TestRelay official(String host, {int seed = 1, CircleLimits limits = const CircleLimits(), GrantCheck? check = shapeOnlyGrants}) =>
      TestRelay(net, host, seed: seed, circles: true, circleLimits: limits, grantCheck: check, withdrawCheck: shapeOnlyWithdraws);

  /// Makes [c]'s grants file hold [grants] (it reads it at start), then starts it dialling.
  Future<void> start(TestRelay c, List<Map<String, Object?>> grants) async {
    write(c, grants);
    // The file is read as the relay is made; a relay made before its name was known reads it again on its next look.
    await net.pass(const Duration(seconds: 11));
    await net.settle();
  }

  group('the link', () {
    test('a circle relay\'s hello shows its grants, and the official relay keeps it as a circle relay', () async {
      final o = official('o.test');
      final c = circleRelay('c.test', o);
      // Its first link was made before the file held anything: it dials again, now as a circle relay.
      await start(c, [grant(c.id, room('1'))]);
      await net.pass(const Duration(seconds: 10));
      final hello = helloOf(c, o);
      expect(hello['stay'], true);
      expect((hello['grants'] as List).single, containsPair('room', room('1')));
      expect(answerTo(c, o), allOf(containsPair('stay', true), containsPair('standing', 'circle')));
      expect([o.fed.linkedWith(c.id), c.fed.linkedWith(o.id)], [true, true]);
      // Kept, though nothing crosses it.
      await net.pass(const Duration(hours: 3));
      expect(o.fed.linkedWith(c.id), isTrue);
    });

    test('with circles off, a circle relay\'s grants change nothing: it is linked as any relay with no address is', () async {
      final o = TestRelay(net, 'o.test', seed: 1);
      final c = circleRelay('c.test', o);
      await start(c, [grant(c.id, room('1'))]);
      await net.pass(const Duration(seconds: 10));
      final answer = answerTo(c, o);
      expect([answer['ok'], answer.containsKey('stay'), answer.containsKey('standing')], [true, false, false]);
    });

    test('until the real verifier is wired in, circles on links no circle relay at all', () async {
      final o = official('o.test', check: null);
      final c = circleRelay('c.test', o);
      await start(c, [grant(c.id, room('1'))]);
      await net.pass(const Duration(seconds: 10));
      expect(answerTo(c, o).containsKey('standing'), isFalse);
    });

    test('a grant for another relay, or one run out, is no grant', () async {
      final o = official('o.test');
      final c = circleRelay('c.test', o);
      await start(c, [grant('f' * 32, room('1')), grant(c.id, room('2'), days: -1)]);
      await net.pass(const Duration(seconds: 10));
      expect(answerTo(c, o).containsKey('standing'), isFalse);
    });

    test('dropped when its last grant runs out, and not kept as a circle relay again', () async {
      final o = official('o.test');
      final c = circleRelay('c.test', o);
      await start(c, [grant(c.id, room('1'), days: 1)]);
      await net.pass(const Duration(seconds: 10));
      expect(answerTo(c, o)['standing'], 'circle');
      final first = net.made[o.url]!.last;
      await net.pass(const Duration(days: 1));
      expect(first.isOpen, isFalse);
      expect(first.other.code, 4403, reason: 'the official relay closed it: no grant');
      await net.pass(const Duration(minutes: 1));
      expect(answerTo(c, o).containsKey('standing'), isFalse);
    });

    test('a grant withdrawn by an app drops the link where it was the last, and the circle relay stops showing it', () async {
      final o = official('o.test');
      final c = circleRelay('c.test', o);
      await start(c, [grant(c.id, room('1')), grant(c.id, room('2'))]);
      await net.pass(const Duration(seconds: 10));
      final link = net.made[o.url]!.last;
      final ana = Install();
      await ana.signIn(o);
      ana.say({'dir': 'relay-withdraw', 'w': {'t': 'relay-withdraw', 'v': 1, 'relay': c.id, 'room': room('1'), 'by': 'a' * 32, 'key': '02${'b' * 64}', 'at': 1, 'sig': 'c2ln'}});
      await net.settle();
      expect(ana.said.last, {'dir': 'relay-withdraw', 'ok': true});
      expect(link.heard.whereType<Map>().where((m) => m['t'] == 'withdrawn').single['room'], room('1'));
      expect(link.isOpen, isTrue, reason: 'it still has the other circle\'s');
      // The circle relay shows the rest everywhere it stays.
      final shown = link.other.heard.whereType<Map>().where((m) => m['t'] == 'grants').last['grants'] as List;
      expect(shown.map((g) => (g as Map)['room']), [room('2')]);
      ana.say({'dir': 'relay-withdraw', 'w': {'t': 'relay-withdraw', 'v': 1, 'relay': c.id, 'room': room('2'), 'by': 'a' * 32, 'key': '02${'b' * 64}', 'at': 1, 'sig': 'c2ln'}});
      await net.settle();
      expect(link.isOpen, isFalse);
    });

    test('a withdraw on a relay with circles off is not taken', () async {
      final o = TestRelay(net, 'o.test', seed: 1);
      final ana = Install();
      await ana.signIn(o);
      ana.say({'dir': 'relay-withdraw', 'w': {'t': 'relay-withdraw', 'v': 1, 'relay': 'c' * 32, 'room': room('1'), 'by': 'a' * 32, 'key': '02${'b' * 64}', 'at': 1, 'sig': 'c2ln'}});
      await net.settle();
      expect(ana.said.where((m) => m['dir'] == 'relay-withdraw'), isEmpty);
    });

    test('grants written later are shown over the link, and taking them all away drops it', () async {
      final o = official('o.test');
      final c = circleRelay('c.test', o);
      await start(c, [grant(c.id, room('1'))]);
      await net.pass(const Duration(seconds: 10));
      final link = net.made[o.url]!.last;
      write(c, [grant(c.id, room('1')), grant(c.id, room('3'))]);
      // A file's time is kept to the second on some disks: written a second apart.
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      write(c, [grant(c.id, room('1')), grant(c.id, room('3'))]);
      await net.pass(const Duration(seconds: 11));
      expect((link.other.heard.whereType<Map>().where((m) => m['t'] == 'grants').last['grants'] as List).length, 2);
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      write(c, []);
      await net.pass(const Duration(seconds: 11));
      expect(link.isOpen, isFalse);
    });

    test('a circle relay stays with every relay it keeps, each told its grants', () async {
      final o = official('o.test');
      final p = official('p.test', seed: 2);
      final c = circleRelay('c.test', o, keep: [p.url]);
      await start(c, [grant(c.id, room('1'))]);
      await net.pass(const Duration(seconds: 10));
      expect([o.fed.linkedWith(c.id), p.fed.linkedWith(c.id)], [true, true]);
      expect(answerTo(c, p)['standing'], 'circle');
    });
  });

  group('limits', () {
    test('so many circle relays for one circle: one more is not kept for it', () async {
      final o = official('o.test', limits: const CircleLimits(each: 1));
      final c1 = circleRelay('c1.test', o, seed: 7);
      final c2 = circleRelay('c2.test', o, seed: 8);
      write(c1, [grant(c1.id, room('1'))]);
      await start(c2, [grant(c2.id, room('1'))]);
      await net.pass(const Duration(seconds: 10));
      final standing = [for (final c in [c1, c2]) net.made[o.url]!.where((s) => s.other.heard.whereType<Map>().any((m) => m['fed'] == 1 && m['id'] == c.id)).last.heard.whereType<Map>().firstWhere((m) => m.containsKey('ok'))['standing']];
      expect(standing.where((s) => s == 'circle').length, 1);
    });

    test('so many circle relays in all: one more is refused', () async {
      final o = official('o.test', limits: const CircleLimits(all: 1));
      final c1 = circleRelay('c1.test', o, seed: 7);
      final c2 = circleRelay('c2.test', o, seed: 8);
      write(c1, [grant(c1.id, room('1'))]);
      await start(c2, [grant(c2.id, room('2'))]);
      await net.pass(const Duration(seconds: 10));
      final answers = net.made[o.url]!.map((s) => s.heard.whereType<Map>().where((m) => m.containsKey('ok')).firstOrNull).nonNulls.toList();
      expect(answers.where((a) => a['standing'] == 'circle').length, 1);
      expect(answers.any((a) => a['err'] == 'circles full'), isTrue);
    });

    test('so many grants from one relay are looked at, no more', () async {
      final o = official('o.test', limits: const CircleLimits(grantsEach: 2));
      final c = circleRelay('c.test', o);
      // The two it looks at are for another relay; the good one, third, is never looked at.
      await start(c, [grant('f' * 32, room('1')), grant('f' * 32, room('2')), grant(c.id, room('3'))]);
      await net.pass(const Duration(seconds: 10));
      expect(answerTo(c, o).containsKey('standing'), isFalse);
    });
  });

  group('a grant\'s shape', () {
    test('it carries the signer\'s key, and an address with no Direct node', () {
      final r = 'd' * 32;
      expect(CircleGrant.shape(grant(r, room('1'))), isNotNull);
      expect(CircleGrant.shape({...grant(r, room('1'))}..remove('key')), isNull, reason: 'no key');
      expect(CircleGrant.shape({...grant(r, room('1')), 'key': 'ab'}), isNull, reason: 'not a key');
      expect(CircleGrant.shape({...grant(r, room('1')), 'addr': 'ghost-relay://$r?n=abc&via=x'}), isNull, reason: 'a Direct node leads to a device');
      expect(CircleGrant.shape({...grant(r, room('1')), 'addr': 'ghost-relay://${'e' * 32}?via=x'}), isNull, reason: 'another relay\'s address');
      expect(CircleGrant.shape({...grant(r, room('1')), 'direct': 'node'}), isNotNull, reason: 'the fallback\'s, passed over here');
    });
  });

  group('the settings', () {
    test('nothing set: circles off, no grants file, the limits as they ship', () {
      final c = FedConfig.fromEnvironment(const {'GHOST_FED': 'open'});
      expect([c.circles, c.grantsFile, c.circleLimits.each, c.circleLimits.all, c.problems], [false, '', 8, 256, isEmpty]);
    });

    test('read from the environment', () {
      final c = FedConfig.fromEnvironment(const {'GHOST_FED': 'open', 'GHOST_FED_CIRCLES': 'on', 'GHOST_FED_CIRCLES_EACH': '3', 'GHOST_FED_CIRCLES_ALL': '40', 'GHOST_FED_GRANTS': '/data/grants.json'});
      expect([c.circles, c.grantsFile, c.circleLimits.each, c.circleLimits.all], [true, '/data/grants.json', 3, 40]);
      expect(FedConfig.fromEnvironment(const {'GHOST_FED_CIRCLES': 'yes'}).problems.single, contains('GHOST_FED_CIRCLES'));
    });
  });
}
