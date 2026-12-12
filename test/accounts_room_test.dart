import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:ghost_relay/accounts.dart';
import 'package:ghost_relay/handles.dart';
import 'package:ghost_relay/kept_whole.dart';
import 'package:ghost_relay/p256.dart';
import 'package:ghost_relay/secp256k1.dart';
import 'package:ghost_relay/sha256.dart';
import 'package:test/test.dart';

/// The relay's second audit, 2026-12-12, H2: a share of the accounts for each place held nobody (one address is a place
/// of its own through each relay), what all of them might be was near the whole of what the relay may have, and
/// writing them took ten times that again.

final _rnd = Random(3);
List<int> _bytes(int n) => [for (var i = 0; i < n; i++) _rnd.nextInt(256)];

class _Who {
  final identity = _bytes(32), account = _bytes(32);
  late final key = P256.publicOf(identity);
  late final id = hexOf(sha256(key).sublist(0, 16));
  late final address = Secp256k1.addressOfScalar(account);

  Map<String, Object?> put(int size, DateTime at) {
    final pw = jsonEncode({'v': 1, 'k': 'argon2id', 'm': 65536, 't': 3, 'p': 1, 's': 'AA==', 'c': 'x' * min(size ~/ 2, 60000)});
    final body = jsonEncode({
      'op': 'put', 'a': address, 'by': id, 'at': at.millisecondsSinceEpoch, 'id': id, 'key': base64Encode(key), //
      'bind': base64Encode(P256.sign(identity, utf8.encode('ghost-account bind v1|${address.toLowerCase()}'), _bytes(32))),
      'pw': pw, 'pwv': 'ab' * 32, 'seed': 's' * (size - pw.length), 'n': _rnd.nextInt(1 << 30),
    });
    return {'dir': 'acct-put', 'body': body, 'sig': hexOf(Secp256k1.sign(account, utf8.encode(body), _bytes(32)))};
  }
}

void main() {
  late Directory dir;
  late DateTime clock;
  late Accounts accounts;
  var place = 0;

  Accounts open() => Accounts(dataDir: dir, handles: Handles()..load(), now: () => clock)..load();
  setUp(() {
    dir = Directory.systemTemp.createTempSync('room');
    clock = DateTime.utc(2026, 12, 12, 10);
    accounts = open();
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<String?> put(_Who w, int size) async {
    Map? got;
    // Each from a place of its own, so only what everyone together may do is in the way.
    await accounts.said(w.id, w.put(size, clock), (m) => got = m, place: '10.${place >> 16 & 255}.${place >> 8 & 255}.${place++ & 255}');
    return got!['err'] as String?;
  }

  const noMore = 'No more accounts can be made on this server just now.';
  const noRoom = 'This server has no room for a bigger backup just now. Try again tomorrow.';

  /// A file of made-up accounts, [each] bytes apiece, made on [day], [total] in all.
  void fill(int total, int each, {String day = '2026-12-01'}) {
    accounts.save();
    final f = File('${dir.path}/accounts.json');
    final had = f.existsSync() ? (KeptWhole.read(f) as Map)['accounts'] as Map : {};
    KeptWhole(f).now({
      'v': 1,
      'accounts': {
        ...had,
        for (var i = 0; i <= total ~/ each; i++) '0x${'$i'.padLeft(40, 'f')}': {'id': '$i'.padLeft(32, 'e'), 'key': '', 'bind': '', 'pw': 'p' * (each ~/ 2), 'pwv': '', 'seed': 's' * (each ~/ 2), 'at': day, 'devices': <Object?>[]},
      },
    });
    accounts = open();
  }

  test('a day\'s new accounts are held for everyone together, across a restart, and who is here already still saves', () async {
    final mine = _Who();
    expect(await put(mine, 2000), isNull);
    var made = 1;
    String? refused;
    while (refused == null) {
      refused = await put(_Who(), 120000);
      if (refused == null) made++;
    }
    expect(refused, noMore);
    expect(made, lessThan(40), reason: '4 MB of the largest');
    expect(accounts.bytesKept, lessThanOrEqualTo(accounts.newBytesADay));
    accounts.save();
    accounts = open();
    expect(await put(_Who(), 120000), noMore, reason: 'a restart gives no more');
    expect(await put(mine, 2000), isNull);
    expect(await put(mine, 50000), isNull, reason: 'what those here may grow is counted apart');
    clock = clock.add(const Duration(days: 1));
    expect(await put(_Who(), 120000), isNull);
  });

  test('a count of new accounts, however small', () async {
    fill(Accounts.newAccountsADay * 1000, 1000, day: '2026-12-12');
    expect(await put(_Who(), 1000), noMore);
    clock = clock.add(const Duration(days: 1));
    expect(await put(_Who(), 1000), isNull);
  });

  test('full for new ones: nobody new, and those here grow on', () async {
    final mine = _Who();
    expect(await put(mine, 2000), isNull);
    fill(accounts.maxBytesForNew, 100000);
    expect(await put(_Who(), 2000), noMore);
    expect(await put(mine, 60000), isNull);
  });

  test('full for everyone: a small backup is saved, a large one that grew a little is too, one that takes no more always', () async {
    final small = _Who(), large = _Who();
    expect(await put(small, 1200), isNull);
    expect(await put(large, 100000), isNull);
    fill(accounts.maxBytes, 100000);
    expect(accounts.bytesKept, greaterThan(accounts.maxBytes));
    expect(await put(small, 4000), isNull);
    expect(await put(small, 6000), noRoom);
    expect(await put(large, 100400), isNull);
    expect(await put(large, 100900), isNull);
    expect(await put(large, 101400), noRoom, reason: 'a kilobyte a day');
    expect(await put(large, 99000), isNull);
    expect(await put(large, 99000), isNull);
    expect(accounts.accountOf(large.id), isNotNull);
  });

  test('past all of it: what takes no more room is still saved', () async {
    final mine = _Who();
    expect(await put(mine, 2000), isNull);
    fill(accounts.maxBytesAtAll, 100000);
    expect(await put(mine, 2100), noRoom);
    expect(await put(mine, 2000), isNull);
  });

  test('the limits are settings; one that is no number over 0 is the default', () async {
    final as = Accounts(dataDir: dir, newADay: 2, most: 3, megabytes: 24);
    expect((as.newADay, as.most, as.maxBytesForNew, as.maxBytes, as.maxBytesAtAll), (2, 3, 24 << 20, 36 << 20, 60 << 20));
    final wrong = Accounts(dataDir: dir, newADay: 0, most: -1, megabytes: null);
    expect((wrong.newADay, wrong.most, wrong.megabytes), (500, 5000, 16));
    expect((wrong.newBytesADay, wrong.growthADay), (4000 << 10, 4 << 20));
    accounts = Accounts(dataDir: dir, handles: Handles()..load(), now: () => clock, newADay: 2, most: 3)..load();
    expect([await put(_Who(), 1000), await put(_Who(), 1000), await put(_Who(), 1000)], [null, null, noMore]);
    clock = clock.add(const Duration(days: 1));
    expect([await put(_Who(), 1000), await put(_Who(), 1000)], [null, noMore], reason: 'three in all');
  });

  test('a file written and read in pieces is the same file', () async {
    final f = File('${dir.path}/x.json');
    final all = {
      'v': 1,
      'words': [for (var i = 0; i < 3000; i++) 'é😀"\\\n$i ${'z' * (i % 97)}'],
      'long': '→' * 200000,
      'none': null,
      'n': [1, -2.5, true],
    };
    for (final write in [() async => KeptWhole(f).now(all), () => KeptWhole(f).soon(() => all)]) {
      await write();
      expect(f.readAsStringSync(), jsonEncode(all));
      expect(KeptWhole.read(f), all);
      if (!Platform.isWindows) expect(f.statSync().mode & 0x1ff, 0x180);
      f.deleteSync();
    }
    // Cut short, it is not read as if it were whole.
    f.writeAsStringSync(jsonEncode(all).substring(0, 150000));
    expect(() => KeptWhole.read(f), throwsFormatException);
    f.writeAsStringSync('');
    expect(() => KeptWhole.read(f), throwsA(anything));
  });
}
