import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:ghost_relay/circle_relays.dart';
import 'package:ghost_relay/files.dart';
import 'package:ghost_relay/hub.dart';
import 'package:ghost_relay/p256.dart';
import 'package:ghost_relay/relay.dart';
import 'package:ghost_relay/sha256.dart';
import 'package:test/test.dart';

import 'fed_support.dart';

/// Circle relays, stage 4 (docs/CIRCLE_RELAYS.md, section 5): a circle's Files spaces hold more through the official
/// relay, which places files' chunks on the circle's relays; and a circle relay keeps a second copy of its circles'
/// history and of DMs held between their members. The link (stage 3) is played here in memory: every frame goes to
/// the named relay's [CircleStore] and back as it would over the link, or nowhere for a relay that is down.

/// The link to circle relays, in memory: each relay's store by its name, and the grants by room hash.
class MemLink {
  final Map<String, CircleStore> stores = {};
  final Map<String, List<CircleRelayOffer>> grants = {};
  final Set<String> down = {};
  final List<Map<String, Object?>> sent = [];
  var _id = 0;

  late final FramedCircleRelayLink link = FramedCircleRelayLink(
    relaysFor: (room) => [for (final o in grants[room] ?? const <CircleRelayOffer>[]) if (!down.contains(o.relay)) o],
    send: (relay, frame) async {
      final f = {...frame, 'id': ++_id};
      sent.add(f);
      final store = stores[relay];
      if (store == null || down.contains(relay)) return null;
      // As the link carries it: JSON both ways.
      final there = store.answer(jsonDecode(jsonEncode(f)) as Map);
      return there == null ? null : jsonDecode(jsonEncode(there)) as Map;
    },
  );

  /// A circle relay named [name], granted [disk] for [room] by the circle's owner [owner], keeping in [dir].
  CircleStore relay(String name, Directory dir, {required String room, required String owner, required int disk, int? capacity, Hub? hub}) {
    final store = stores[name] = CircleStore(
      dir: Directory('${dir.path}/$name'),
      capacity: () => capacity ?? CircleStore.filesShareOf(disk),
      granted: (r) => r == room ? CircleStore.filesShareOf(disk) : null,
      keepCopy: hub?.keepCopy,
      holdCopy: hub?.holdCopy,
    );
    (grants[room] ??= []).add(CircleRelayOffer(relay: name, owner: owner, disk: disk));
    return store;
  }
}

/// Someone with a key, talking to the files store as the app does.
class Person {
  Person(int n) : scalar = List.generate(32, (i) => (n * 31 + i * 7 + 1) & 0xff) {
    key = P256.publicOf(scalar);
  }
  final List<int> scalar;
  late final List<int> key;
  int _nonce = 1;
  String get id => hexOf(sha256(key).sublist(0, 16));
  String get keyHex => hexOf(key);

  Map<String, String> signed(String method, String path, List<int> body) {
    final time = DateTime.now().millisecondsSinceEpoch;
    final words = Files.signedWords(method, path, time, hexOf(sha256(body)));
    final nonce = sha256([...scalar, _nonce++, ...utf8.encode(words)]);
    return {'x-ghost-key': base64Encode(key), 'x-ghost-time': '$time', 'x-ghost-sig': base64Encode(P256.sign(scalar, utf8.encode(words), nonce))};
  }
}

class Answer {
  Answer(this.status, this.bytes);
  final int status;
  final List<int> bytes;
  Map get json => jsonDecode(utf8.decode(bytes)) as Map;
}

const space = '0123456789abcdef0123456789abcdef';
final token = 'b' * 64;
const circleRoom = 'c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1c1';
final circle = roomHashOf(circleRoom);
const mb = 1000000;

void main() {
  late Directory dir;
  late Relay relay;
  late Files files;
  late int port;
  late HttpClient http;
  late MemLink mem;
  final owner = Person(3), maya = Person(1);
  final rnd = Random(5);
  List<int> bytes(int n) => [for (var i = 0; i < n; i++) rnd.nextInt(256)];

  Future<void> boot({int spaceQuota = 2 * mb, bool linked = true}) async {
    files = Files(
      dir: Directory('${dir.path}/files'),
      config: FilesConfig(spaceQuota: spaceQuota, maxFile: 100 * mb, total: 1000 * mb, roomy: const {}),
      circles: linked ? mem.link : null,
    );
    relay = Relay(files: files);
    port = await relay.start(port: 0);
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('ghost-circle-relays-test');
    http = HttpClient();
    mem = MemLink();
  });
  tearDown(() async {
    http.close(force: true);
    await relay.stop();
    await dir.delete(recursive: true);
  });

  Future<Answer> call(String method, String path, {Person? as, List<int> body = const [], Map<String, String> headers = const {}}) async {
    final req = await http.openUrl(method, Uri.parse('http://127.0.0.1:$port$path'));
    req.headers.set('authorization', 'Ghost $token');
    if (as != null) as.signed(method, path, body).forEach(req.headers.set);
    headers.forEach(req.headers.set);
    req.contentLength = body.length;
    req.add(body);
    final res = await req.close();
    final got = await res.fold<List<int>>([], (a, b) => a..addAll(b));
    return Answer(res.statusCode, got);
  }

  List<int> json(Object o) => utf8.encode(jsonEncode(o));

  /// The circle owner opens the space, saying it is [circle]'s.
  Future<Map> open({Person? as, String? room}) async => (await call('PUT', '/files/$space', as: as ?? owner, body: json({'owner': owner.keyHex, 'circle': room ?? circle}))).json;

  /// Uploads [data] as [who] and finishes it: its id.
  Future<String> upload(List<int> data, {Person? who}) async {
    who ??= owner;
    final made = await call('POST', '/files/$space/blobs', as: who, body: json({'size': data.length}));
    expect(made.status, HttpStatus.created, reason: utf8.decode(made.bytes));
    final id = made.json['id'] as String;
    for (var at = 0; at < data.length; at += 4 << 20) {
      final piece = data.sublist(at, min(data.length, at + (4 << 20)));
      final put = await call('PUT', '/files/$space/blobs/$id?offset=$at', as: who, body: piece);
      expect(put.status, HttpStatus.ok, reason: utf8.decode(put.bytes));
    }
    expect((await call('POST', '/files/$space/blobs/$id/done', as: who)).status, HttpStatus.ok);
    await files.settled();
    return id;
  }

  File local(String id) => File('${dir.path}/files/$space/blobs/$id');

  test('a space\'s limit grows by what its circle\'s relays offer, over the two copies, and only for its owner\'s circle', () async {
    mem.relay('ana', dir, room: circle, owner: owner.id, disk: 10 * mb);
    mem.relay('ben', dir, room: circle, owner: owner.id, disk: 20 * mb);
    // Granted by someone else's circle: no part of this space's.
    mem.relay('cal', dir, room: circle, owner: maya.id, disk: 50 * mb);
    await boot();
    expect((await call('PUT', '/files/$space', as: maya, body: json({'circle': circle}))).json['quota'], 2 * mb, reason: 'not the owner: no circle taken');
    expect((await open())['quota'], 2 * mb + (7 * mb + 14 * mb) ~/ 2);
    // Another circle's hash, without relays: back to its own.
    expect((await open(room: 'e' * 64))['quota'], 2 * mb);
    expect((await open())['quota'], 2 * mb + 21 * mb ~/ 2);
  });

  test('with no link the store is as it was: a circle said is not even kept', () async {
    mem.relay('ana', dir, room: circle, owner: owner.id, disk: 10 * mb);
    await boot(linked: false);
    expect((await open())['quota'], 2 * mb);
    await relay.stop();
    expect(File('${dir.path}/files/$space/meta.json').readAsStringSync(), isNot(contains('"cr"')));
    await boot(linked: false);
  });

  test('a file past the space\'s own share is placed on two relays, chunk by chunk, and read back whole and in part', () async {
    final ana = mem.relay('ana', dir, room: circle, owner: owner.id, disk: 10 * mb);
    final ben = mem.relay('ben', dir, room: circle, owner: owner.id, disk: 10 * mb);
    final cal = mem.relay('cal', dir, room: circle, owner: owner.id, disk: 10 * mb);
    await boot();
    await open();
    final small = bytes(1000);
    final keptHere = await upload(small);
    expect(local(keptHere).existsSync(), isTrue, reason: 'within the space\'s own share: kept here');
    expect(ana.used + ben.used + cal.used, 0);

    final data = bytes(3 * Files.chunkBytes + 1234);
    final id = await upload(data);
    expect(local(id).existsSync(), isFalse, reason: 'placed, so let go here');
    expect(ana.used + ben.used + cal.used, 2 * data.length, reason: 'every chunk on two relays');
    expect(ana.byRoom.keys.followedBy(ben.byRoom.keys).followedBy(cal.byRoom.keys).toSet(), {circle}, reason: 'counted by the circle\'s room hash');
    final puts = mem.sent.where((f) => f['t'] == 'chunk-put').toList();
    expect(puts.length, 8);
    expect(puts.every((f) => f['room'] == circle), isTrue);

    final whole = await call('GET', '/files/$space/blobs/$id');
    expect(whole.status, HttpStatus.ok);
    expect(whole.bytes, data);
    final start = Files.chunkBytes - 10, end = 2 * Files.chunkBytes + 9;
    final part = await call('GET', '/files/$space/blobs/$id', headers: {'range': 'bytes=$start-$end'});
    expect(part.status, HttpStatus.partialContent);
    expect(part.bytes, data.sublist(start, end + 1));
    expect((await call('GET', '/files/$space/blobs/$keptHere')).bytes, small);

    // Kept across a restart: the index is in the space's meta.json.
    await relay.stop();
    await boot();
    expect((await call('GET', '/files/$space/blobs/$id')).bytes, data);
  });

  test('a relay gone, each chunk is read from the other; both gone, 503', () async {
    mem.relay('ana', dir, room: circle, owner: owner.id, disk: 10 * mb);
    mem.relay('ben', dir, room: circle, owner: owner.id, disk: 10 * mb);
    await boot(spaceQuota: 1000);
    await open();
    final data = bytes(2 * Files.chunkBytes + 7);
    final id = await upload(data);
    expect(local(id).existsSync(), isFalse);
    mem.down.add('ana');
    expect((await call('GET', '/files/$space/blobs/$id')).bytes, data);
    mem.down
      ..remove('ana')
      ..add('ben');
    expect((await call('GET', '/files/$space/blobs/$id')).bytes, data);
    mem.down.add('ana');
    final none = await call('GET', '/files/$space/blobs/$id');
    expect(none.status, HttpStatus.serviceUnavailable);
    expect(none.json['err'], contains('none of them can be reached'));
  });

  test('a chunk is checked against its hash on the way back', () async {
    final ana = mem.relay('ana', dir, room: circle, owner: owner.id, disk: 10 * mb);
    mem.relay('ben', dir, room: circle, owner: owner.id, disk: 10 * mb);
    await boot(spaceQuota: 1000);
    await open();
    final data = bytes(Files.chunkBytes ~/ 2);
    final id = await upload(data);
    // Ana's copy changed under it: Ben's is read instead.
    final kept = ana.dir.listSync(recursive: true).whereType<File>().single;
    kept.writeAsBytesSync(List.filled(kept.lengthSync(), 0));
    expect((await call('GET', '/files/$space/blobs/$id')).bytes, data);
  });

  test('full: relays without room leave the file here, and a store answers full past its share', () async {
    // 1 MB granted (700 KB for chunks): a 2 MB file can't be placed.
    final ana = mem.relay('ana', dir, room: circle, owner: owner.id, disk: 1 * mb);
    await boot(spaceQuota: 1000);
    final info = await open();
    expect(info['quota'], 1000 + 700000);
    final refused = await call('POST', '/files/$space/blobs', as: owner, body: json({'size': 2 * mb}));
    expect(refused.status, HttpStatus.insufficientStorage, reason: 'past even the grown limit');

    final data = bytes(600000);
    final id = await upload(data);
    expect(local(id).existsSync(), isFalse, reason: 'it fits on Ana');
    expect(ana.used, data.length, reason: 'one relay: one copy');

    // Straight to the store: past the room's share, full; a chunk not matching its hash, full; another room, full.
    final more = bytes(200000);
    expect(ana.put(circle, hexOf(sha256(more)), more), ChunkStatus.full);
    expect(ana.put(circle, 'a' * 64, [1, 2, 3]), ChunkStatus.full);
    expect(ana.put('d' * 64, hexOf(sha256([1])), [1]), ChunkStatus.full);
    expect(ana.answer({'t': 'chunk-room', 'id': 9, 'room': circle}), {'t': 'chunk-ans', 'id': 9, 'a': 'ok', 'left': 700000 - data.length});
    expect(ana.answer({'t': 'chunk-room', 'id': 10, 'room': 'd' * 64}), {'t': 'chunk-ans', 'id': 10, 'a': 'full', 'left': 0});
    expect(ana.answer({'t': 'chunk-get', 'id': 11, 'room': circle, 'hash': 'f' * 64})?['a'], 'gone');
  });

  test('a file that can\'t go on every relay it needs stays here whole, and what was put is taken back', () async {
    // Room enough by the grants, but Ana has no disk left of her own.
    final ana = mem.relay('ana', dir, room: circle, owner: owner.id, disk: 10 * mb, capacity: Files.chunkBytes + 10);
    await boot(spaceQuota: 1000);
    await open();
    final data = bytes(2 * Files.chunkBytes);
    final id = await upload(data);
    expect(local(id).existsSync(), isTrue);
    expect(ana.used, 0, reason: 'the first chunk taken back');
    expect((await call('GET', '/files/$space/blobs/$id')).bytes, data);
  });

  test('delete: a placed file\'s chunks are let go on every relay, and the space\'s room comes back', () async {
    final ana = mem.relay('ana', dir, room: circle, owner: owner.id, disk: 10 * mb);
    final ben = mem.relay('ben', dir, room: circle, owner: owner.id, disk: 10 * mb);
    await boot(spaceQuota: 1000);
    await open();
    final id = await upload(bytes(Files.chunkBytes + 99));
    expect(ana.used, Files.chunkBytes + 99);
    expect(ben.used, Files.chunkBytes + 99);
    final usedBefore = (await call('GET', '/files/$space')).json['used'] as int;
    expect((await call('DELETE', '/files/$space/blobs/$id', as: owner)).status, HttpStatus.ok);
    await files.settled();
    expect(ana.used + ben.used, 0);
    expect(ana.byRoom, isEmpty);
    expect(mem.sent.where((f) => f['t'] == 'chunk-del').length, 4);
    expect((await call('GET', '/files/$space')).json['used'], usedBefore - (Files.chunkBytes + 99));
    expect((await call('GET', '/files/$space/blobs/$id')).status, HttpStatus.notFound);
  });

  test('a store counts what is on its disk after a restart, and drops a withdrawn circle\'s chunks', () async {
    final ana = mem.relay('ana', dir, room: circle, owner: owner.id, disk: 10 * mb);
    final c = bytes(5000);
    expect(ana.put(circle, hexOf(sha256(c)), c), ChunkStatus.ok);
    expect(ana.put(circle, hexOf(sha256(c)), c), ChunkStatus.ok, reason: 'the same chunk again is no more room');
    expect(ana.used, 5000);
    final again = CircleStore(dir: ana.dir, capacity: () => 10 * mb, granted: (r) => r == circle ? 7 * mb : null);
    expect(again.usedBy(circle), 5000);
    expect(again.get(circle, hexOf(sha256(c))).$2, c);
    again.dropRoom(circle);
    expect(again.used, 0);
    expect(again.get(circle, hexOf(sha256(c))).$1, ChunkStatus.gone);
    expect(again.del(circle, hexOf(sha256(c))), ChunkStatus.gone);
    await boot();
  });

  group('history and held DMs', () {
    late Hub official, near;
    late CircleCopies copies;

    setUp(() async {
      await boot();
      near = Hub();
      mem.relay('ana', dir, room: circle, owner: owner.id, disk: 10 * mb, hub: near);
      copies = CircleCopies(mem.link);
      official = Hub(circles: copies);
    });

    List<int> roomFrame(int kind, String room, List<int> payload) => [kind, ...unhex(room), ...payload];

    test('a circle\'s room kept on the official relay is kept on its circle relay too, and a member catches up from either', () async {
      final kim = Install(), lee = Install();
      await kim.signInTo(official);
      kim.say({'join': circleRoom, 'token': token});
      await pumpEventQueue();
      kim.socket.add(roomFrame(Hub.toRoomKept, circleRoom, [7, 7, 7]));
      // Not kept (said only to who is there): not copied either.
      kim.socket.add(roomFrame(Hub.toRoom, circleRoom, [8]));
      await pumpEventQueue();
      await copies.settled();
      expect(official.keptIn(circleRoom), 1);
      expect(near.keptIn(circleRoom), 1, reason: 'the copy, on the circle relay');
      expect(mem.sent.where((f) => f['t'] == 'history-put').single['room'], circle);

      // Lee, away for it, catches up from the circle relay with the room's token.
      await lee.signInTo(near);
      lee.say({'join': circleRoom, 'token': token, 'after': 0});
      await pumpEventQueue();
      expect(lee.frames.single, [Hub.toRoom, ...unhex(circleRoom), ...unhex(kim.id), 7, 7, 7]);

      // Without the token: nothing.
      final sam = Install();
      await sam.signInTo(near);
      sam.say({'join': circleRoom, 'token': 'f' * 64, 'after': 0});
      await pumpEventQueue();
      expect(sam.frames, isEmpty);
    });

    test('a space\'s room is copied where its join says its circle from inside the circle\'s room, and not otherwise', () async {
      const spaceRoom = '5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a', other = '6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b6b';
      final kim = Install(), out = Install();
      await kim.signInTo(official);
      await out.signInTo(official);
      // Claimed from outside the circle's room: not taken.
      out.say({'join': other, 'token': token, 'circle': circle});
      kim.say({'join': circleRoom, 'token': token});
      await pumpEventQueue();
      kim.say({'join': spaceRoom, 'token': token, 'circle': circle});
      await pumpEventQueue();
      kim.socket.add(roomFrame(Hub.toRoomKept, spaceRoom, [1]));
      out.socket.add(roomFrame(Hub.toRoomKept, other, [2]));
      await pumpEventQueue();
      await copies.settled();
      expect(near.keptIn(spaceRoom), 1);
      expect(near.keptIn(other), 0);
    });

    test('a DM held for someone away is held on the relay of a circle the two share, and handed over there', () async {
      final kim = Install(), lee = Install(), sam = Install();
      for (final who in [kim, lee]) {
        await who.signInTo(official);
        who.say({'join': circleRoom, 'token': token});
      }
      await sam.signInTo(official);
      await pumpEventQueue();
      lee.leave();
      await pumpEventQueue();
      kim.send(lee.id, [4, 5, 6]);
      // Sam shares no circle with Lee: held on the official relay only.
      sam.send(lee.id, [9]);
      await pumpEventQueue();
      await copies.settled();
      expect(official.heldFor(lee.id), 2);
      expect(near.heldFor(lee.id), 1);
      expect(mem.sent.where((f) => f['t'] == 'held-put').single['to'], lee.id);

      final again = Install.copyOf(lee);
      await again.signInTo(near);
      await pumpEventQueue();
      expect(again.frames, [handed(kim.id, [4, 5, 6])]);
    });

    test('a frame too old for a month, or not a room\'s, is not kept from a copy', () {
      final now = DateTime.now();
      expect(near.keepCopy(circleRoom, token, Uint8List.fromList(roomFrame(Hub.toRoom, circleRoom, [...unhex('ab' * 16), 1])), now.subtract(const Duration(days: 31))), isFalse);
      expect(near.keepCopy(circleRoom, token, Uint8List.fromList([Hub.toPeer, ...List.filled(20, 1)]), now), isFalse);
      expect(near.holdCopy('ab' * 16, Uint8List.fromList([Hub.toRoom, ...List.filled(20, 1)])), isFalse);
      expect(near.keptIn(circleRoom), 0);
    });
  });
}
