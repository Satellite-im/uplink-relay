// The fixes of the audit of 2026-12-11 in the hub, its doors and the held store (reader A's findings: M9 to M15, L9 to
// L15, the preview's header and L23's file modes). Each test fails on the relay as it was audited (7e79d33, and main
// at 0fc90ea). Everything here talks to a hub or relay started in this process on 127.0.0.1, and to nothing else.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ghost_relay/held_store.dart';
import 'package:ghost_relay/hub.dart';
import 'package:ghost_relay/p256.dart';
import 'package:ghost_relay/relay.dart';
import 'package:test/test.dart';

final _rnd = Random(1211);
List<int> _bytes(int n) => [for (var i = 0; i < n; i++) _rnd.nextInt(256)];
List<int> _unhex(String s) => [for (var i = 0; i + 1 < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16)];
String _hex(List<int> b) => b.map((x) => x.toRadixString(16).padLeft(2, '0')).join();
String _name() => _hex(_bytes(16));
String _token() => _hex(_bytes(32));

/// One install of the app, as the hub sees it: a key, and a connection signed in with it.
class _Install {
  _Install() : scalar = _bytes(32) {
    key = P256.publicOf(scalar);
    id = Hub.nameOf(key);
  }
  final List<int> scalar;
  late final List<int> key;
  late final String id;
  late WebSocket ws;
  final said = StreamController<Map>.broadcast();
  final all = <Map>[];
  final frames = <List<int>>[];
  late Map hello;
  int? closeCode;
  final closed = Completer<void>();

  /// Signs in at [url]. [from]: the address the proxy in front says it came from (each its own place).
  Future<Map> connect(String url, {bool one = true, String? device, String? mode, String? from}) async {
    final socket = await WebSocket.connect(url, headers: {'x-forwarded-for': ?from});
    ws = socket;
    final first = Completer<Map>(), answered = Completer<Map>();
    socket.listen((d) {
      if (d is List<int>) {
        frames.add(d);
        return;
      }
      final m = jsonDecode(d as String) as Map;
      if (!first.isCompleted) {
        first.complete(m);
      } else if (!answered.isCompleted) {
        answered.complete(m);
      } else {
        all.add(m);
        said.add(m);
      }
    }, onDone: () {
      closeCode = socket.closeCode;
      if (!closed.isCompleted) closed.complete();
    });
    hello = await first.future;
    final nonce = _unhex(hello['hello'] as String);
    final sig = P256.sign(scalar, [...utf8.encode(Hub.greeting), ...nonce], _bytes(32));
    socket.add(jsonEncode({'id': id, 'key': base64Encode(key), 'sig': base64Encode(sig), if (one) 'one': true, 'device': ?device, 'mode': ?mode}));
    return answered.future.timeout(const Duration(seconds: 60));
  }

  Future<Map> join(String room, String token, {Map? ro, int? after}) {
    final answer = said.stream.firstWhere((m) => m['room'] == room && m.containsKey('ok'));
    ws.add(jsonEncode({'join': room, 'token': token, 'ro': ?ro, 'after': ?after}));
    return answer.timeout(const Duration(seconds: 60));
  }

  /// A packet to [to], and what the hub answered it (`ack` or `nak`).
  Future<Map> send(String to, List<int> packet, {int seq = 1}) {
    final answer = said.stream.firstWhere((m) => m['ack'] == seq || m['nak'] == seq);
    ws.add(Uint8List.fromList([Hub.toPeer, ...(ByteData(4)..setUint32(0, seq)).buffer.asUint8List(), ..._unhex(to), ...packet]));
    return answer.timeout(const Duration(seconds: 60));
  }

  void kept(String room, List<int> packet) => ws.add(Uint8List.fromList([Hub.toRoomKept, ..._unhex(room), ...packet]));
  void react(String room, List<int> packet) => ws.add(Uint8List.fromList([Hub.toRoomReaction, ..._unhex(room), ...packet]));

  /// Waits until the hub has read everything sent before this.
  Future<void> ping() async {
    final n = _rnd.nextInt(1 << 30);
    final answer = said.stream.firstWhere((m) => m['pong'] == n);
    ws.add(jsonEncode({'ping': n}));
    await answer.timeout(const Duration(minutes: 5));
  }

  /// Waits until [n] packets have come.
  Future<void> got(int n) async {
    for (var i = 0; i < 3000 && frames.length < n; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(frames.length, greaterThanOrEqualTo(n));
  }
}

/// A packet held for someone as another relay's copy of it is ([Hub.holdCopy]): `[1][from][the packet]`.
Uint8List _mailFrame(List<int> from, List<int> packet) => Uint8List.fromList([Hub.toPeer, ...from, ...packet]);

/// A room's packet as another relay's copy of it is ([Hub.keepCopy]): `[2][the room][from][the packet]`.
Uint8List _roomFrame(String room, List<int> from, List<int> packet) => Uint8List.fromList([Hub.toRoom, ..._unhex(room), ...from, ...packet]);

void main() {
  Relay? relay;
  late String url;
  late int port;
  late Directory tmp;

  Future<Hub> start(Hub hub) async {
    relay = Relay(hub: hub);
    port = await relay!.start(port: 0);
    url = 'ws://127.0.0.1:$port/hub';
    return hub;
  }

  setUp(() => tmp = Directory.systemTemp.createTempSync('audit-fix-a'));

  tearDown(() async {
    await relay?.stop();
    relay = null;
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  // ------------------------------------------------------------------------------------------------------------------
  // M13. What is kept is on disk; memory keeps a few words about each (Matt: "Keep packets on disk").
  group('M13', () {
    test('with the store on, nothing held or kept stays in memory; each is handed over from the disk exactly as it came, in order', () async {
      final hub = await start(Hub(dataDir: tmp, keepHeld: true));
      final ana = _Install(), ben = _Install(), cy = _Install();
      await ana.connect(url);
      final room = _name(), token = _token();
      await ana.join(room, token);
      // Seventeen megabytes between them: past one segment of the store (8 MB), so reading crosses files.
      // (140 held: one sender's share of a mailbox of 8 MB is 6.)
      final mail = [for (var i = 0; i < 140; i++) _bytes(40000 + i)], posts = [for (var i = 0; i < 300; i++) _bytes(40000 + i)];
      for (var i = 0; i < 300; i++) {
        if (i < 140) expect((await ana.send(ben.id, mail[i], seq: i + 1))['here'], false);
        ana.kept(room, posts[i]);
      }
      await ana.ping();
      expect([hub.heldCount, hub.keptIn(room)], [140, 300]);
      expect(hub.inMemoryAlone, 0, reason: 'the store has them: the hub keeps none of their bytes');
      hub.heldStore!.flushNow();

      expect((await ben.connect(url))['held'], 140);
      await ben.got(140);
      for (var i = 0; i < 140; i++) {
        expect(ben.frames[i].sublist(17), mail[i], reason: 'held packet $i, as it was sent');
      }
      expect(hub.heldCount, 0);
      await cy.connect(url);
      await cy.join(room, token, after: 0);
      await cy.got(300);
      for (var i = 0; i < 300; i++) {
        expect(cy.frames[i].sublist(33), posts[i], reason: 'kept packet $i, as it was sent');
      }
      expect(hub.keptIn(room), 300, reason: 'a room keeps what it hands over');
    });

    test('a start reads what is known of each packet and none of the packets; they are handed over from the disk after it', () async {
      var hub = Hub(dataDir: tmp, keepHeld: true)..start();
      final to = _name(), room = _name(), hash = _token();
      final from = _bytes(16);
      final mail = [for (var i = 0; i < 200; i++) _bytes(30000)], posts = [for (var i = 0; i < 200; i++) _bytes(30000)];
      final at = DateTime.now().subtract(const Duration(hours: 1));
      for (var i = 0; i < 200; i++) {
        // From many senders: no one of them past their share of the mailbox.
        expect(hub.holdCopy(to, _mailFrame(i.isEven ? from : _bytes(16), mail[i])), isTrue);
        expect(hub.keepCopy(room, hash, _roomFrame(room, from, posts[i]), at.add(Duration(seconds: i))), isTrue);
      }
      hub.stop();

      hub = await start(Hub(dataDir: tmp, keepHeld: true));
      expect([hub.heldCount, hub.heldFor(to), hub.keptIn(room)], [200, 200, 200]);
      expect(hub.inMemoryAlone, 0, reason: 'six megabytes of each on disk, none of it read into memory by the start');
      expect(hub.holding, 200 * (30017 + Hub.heldOverhead), reason: 'counted as before');
      expect(hub.keptByRoom()[room], 200 * 30033);
    });

    test('the most packets there may be, held and kept, are all on disk: memory keeps a note of each and none of their bytes', () async {
      // (Measured apart, compiled as the relay is: with 250,000 held and 250,000 kept the whole process stood at 106 MB,
      // and with 240 MB of rooms' history at 65 MB; as audited the second alone was 240 MB and the process besides.)
      final hub = Hub(dataDir: tmp, keepHeld: true)..start();
      final hash = _token(), at = DateTime.now().subtract(const Duration(hours: 1));
      final people = [for (var i = 0; i < 125; i++) _name()], rooms = [for (var i = 0; i < 50; i++) _name()];
      final from = [for (var i = 0; i < 16; i++) _bytes(16)];
      final packet = _bytes(48);
      for (var i = 0; i < 250000; i++) {
        if (!hub.holdCopy(people[i % 125], _mailFrame(from[(i ~/ 125) % 16], packet))) fail('held packet $i refused');
        if (!hub.keepCopy(rooms[i % 50], hash, _roomFrame(rooms[i % 50], from[0], packet), at)) fail('kept packet $i refused');
        if (i % 5000 == 0) await Future<void>.delayed(Duration.zero);
      }
      expect([hub.heldCount, hub.keptCount], [250000, 250000]);
      expect(hub.inMemoryAlone, 0);
      expect(hub.holdCopy(_name(), _mailFrame(from[0], packet)), isFalse, reason: 'past the most held: full, as ever');
      hub.stop();
    }, timeout: const Timeout(Duration(minutes: 20)));

    test('past the most packets there may be, a held packet is refused as ever and the largest room loses its oldest', () {
      final hub = Hub(mailMost: 40, keptMost: 60, keptRoomsMost: 5)..start();
      final from = _bytes(16), hash = _token(), at = DateTime.now().subtract(const Duration(hours: 1));
      for (var i = 0; i < 40; i++) {
        expect(hub.holdCopy(_name(), _mailFrame(from, _bytes(10))), isTrue);
      }
      expect(hub.holdCopy(_name(), _mailFrame(from, _bytes(10))), isFalse, reason: 'full');
      final big = _name(), small = _name();
      for (var i = 0; i < 5; i++) {
        hub.keepCopy(small, hash, _roomFrame(small, from, _bytes(10)), at);
      }
      for (var i = 0; i < 80; i++) {
        hub.keepCopy(big, hash, _roomFrame(big, from, _bytes(10)), at);
      }
      expect(hub.keptCount, lessThanOrEqualTo(60));
      expect(hub.keptIn(small), 5, reason: 'the small room keeps all of its own');
      // Five rooms keep something at the most: a sixth is not kept, and nothing of the others goes for it.
      for (var i = 0; i < 6; i++) {
        final r = _name();
        hub.keepCopy(r, hash, _roomFrame(r, from, _bytes(10)), at);
      }
      expect(hub.keptByRoom().length, 5);
      expect(hub.keptIn(small), 5);
      hub.stop();
    });

    test('with no store, what is in memory alone has a limit of its own: a held packet past it is refused, a room\'s oldest go', () async {
      final hub = await start(Hub(memoryMost: 1 << 20));
      final ana = _Install();
      await ana.connect(url);
      final room = _name(), token = _token();
      await ana.join(room, token);
      var acked = 0, full = 0;
      for (var i = 0; i < 30; i++) {
        final a = await ana.send(_name(), _bytes(40000), seq: i + 1);
        a.containsKey('ack') ? acked++ : full++;
        if (a.containsKey('nak')) expect(a['err'], 'full');
        ana.kept(room, _bytes(40000));
      }
      await ana.ping();
      expect([acked, full], [13, 17], reason: 'thirteen of 40 KB fit in half a megabyte');
      expect(hub.keptIn(room), 13);
      expect(hub.inMemoryAlone, lessThanOrEqualTo(1 << 20));
    });

    test('the store reads back what was written through a rewrite of its old segments, and a build from before reads its files', () async {
      final dir = Directory('${tmp.path}/held');
      final store = HeldStore(dir, segmentBytes: 16 << 10, slack: 32 << 10, flushEvery: const Duration(milliseconds: 1))..load();
      final at = DateTime.now();
      final frames = <int, Uint8List>{};
      for (var i = 0; i < 400; i++) {
        final f = Uint8List.fromList(_bytes(200 + i));
        frames[i.isEven ? store.addMail('ab' * 16, at, null, f) : store.addKept('cd' * 16, 'ef' * 32, at, f)] = f;
      }
      // Read before anything is written, then after; most dropped, so old segments are written again.
      expect(store.read(frames.keys), frames);
      store.flushNow();
      expect(store.read(frames.keys), frames);
      for (final seq in frames.keys.toList()) {
        if (seq % 7 != 0) {
          store.drop(seq);
          frames.remove(seq);
        }
      }
      for (var i = 0; i < 200 && !store.idle; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(store.live, frames.length);
      expect(store.read(frames.keys), frames, reason: 'each read from where it lies now');
      expect(store.read([999999]), isEmpty);
      store.close();

      // The files are what they were: read whole, with the packets, as the build before this one reads them.
      final old = HeldStore(dir).load();
      expect({for (final s in old) s.seq: s.frame}, frames);
      // And without the packets, one at a time, as the hub reads them now.
      final again = HeldStore(dir)..load(frames: false, items: false);
      final seen = <int, int>{};
      again.each((s) => seen[s.seq] = s.length);
      expect(seen, {for (final e in frames.entries) e.key: e.value.length});
      expect(again.read(frames.keys), frames);
    });
  });
}
