import 'dart:typed_data';

import 'package:firebase_storage/firebase_storage.dart';
import 'package:firebase_storage_mocks/firebase_storage_mocks.dart';
import 'package:realm_core/realm_core.dart';
import 'package:realm_firebase/realm_firebase.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';

/// Storage whose every reference fails the way the real SDK does for a path
/// with no object behind it. The mock does not: its getData returns null and
/// its delete succeeds.
class _NothingStoredStorage extends Fake implements FirebaseStorage {
  _NothingStoredStorage(this.error);

  final FirebaseException error;

  @override
  Reference ref([String? path]) => _FailingReference(error);
}

class _FailingReference extends Fake implements Reference {
  _FailingReference(this.error);

  final FirebaseException error;

  @override
  Future<Uint8List?> getData([int maxSize = 10485760]) => Future.error(error);

  @override
  Future<String> getDownloadURL() => Future.error(error);

  @override
  Future<void> delete() => Future.error(error);
}

FirebaseException _storageError(String code) =>
    FirebaseException(plugin: 'firebase_storage', code: code);

void main() {
  late FirebaseStorageProvider provider;

  setUp(() {
    provider = FirebaseStorageProvider(storage: MockFirebaseStorage());
  });

  test('is a StorageProvider', () {
    expect(provider, isA<StorageProvider>());
  });

  test('upload returns a firebase-backed BlobRef at the given path', () async {
    final ref = await provider.upload(
      Uint8List.fromList([1, 2, 3]),
      path: 'rooms/r1/tile.png',
      contentType: 'image/png',
    );
    expect(ref.backend.value, StorageBackendId.firebase.value);
    expect(ref.path, 'rooms/r1/tile.png');
  });

  test('refAt points at the path in the firebase backend', () {
    final ref = provider.refAt('tilesets/t1.png');
    expect(ref.backend, StorageBackendId.firebase);
    expect(ref.path, 'tilesets/t1.png');
  });

  test('a blob uploaded at a path downloads through refAt', () async {
    final bytes = Uint8List.fromList([4, 2]);
    await provider.upload(bytes, path: 'tilesets/t2.png');
    expect(await provider.download(provider.refAt('tilesets/t2.png')), bytes);
  });

  test('upload → download round-trips the exact bytes', () async {
    final bytes = Uint8List.fromList([9, 8, 7, 6, 5]);
    final ref = await provider.upload(bytes, path: 'a/b.bin');
    expect(await provider.download(ref), equals(bytes));
  });

  test('publicUrl returns a non-empty URI', () async {
    final ref = await provider.upload(Uint8List.fromList([1]), path: 'p/q.bin');
    final url = await provider.publicUrl(ref);
    expect(url, isA<Uri>());
    expect(url.toString(), isNotEmpty);
  });

  test('delete completes for an uploaded blob', () async {
    final ref = await provider.upload(Uint8List.fromList([1]), path: 'd/e.bin');
    await expectLater(provider.delete(ref), completes);
  });

  group('a missing blob', () {
    const missing =
        BlobRef(backend: StorageBackendId.firebase, path: 'no/such');
    final notFound = FirebaseStorageProvider(
      storage: _NothingStoredStorage(_storageError('object-not-found')),
    );

    test('download gives null', () async {
      expect(await notFound.download(missing), isNull);
    });
    test('download gives null when getData itself returns null', () async {
      expect(await provider.download(missing), isNull);
    });
    test('publicUrl gives null', () async {
      expect(await notFound.publicUrl(missing), isNull);
    });
    test('delete succeeds', () async {
      await expectLater(notFound.delete(missing), completes);
    });
  });

  group('any other storage error still throws', () {
    const ref = BlobRef(backend: StorageBackendId.firebase, path: 'a/b');
    final denied = FirebaseStorageProvider(
      storage: _NothingStoredStorage(_storageError('unauthorized')),
    );
    final isUnauthorized =
        isA<FirebaseException>().having((e) => e.code, 'code', 'unauthorized');

    test('from download', () {
      expect(denied.download(ref), throwsA(isUnauthorized));
    });
    test('from publicUrl', () {
      expect(denied.publicUrl(ref), throwsA(isUnauthorized));
    });
    test('from delete', () {
      expect(denied.delete(ref), throwsA(isUnauthorized));
    });
  });

  group('cross-backend guard', () {
    // A BlobRef minted by another backend must never be routed through the
    // Firebase provider — the path grammar is backend-specific.
    final foreign = BlobRef(backend: StorageBackendId.s3, path: 'bucket/key');

    test('download rejects a non-firebase BlobRef', () {
      expect(provider.download(foreign), throwsArgumentError);
    });
    test('publicUrl rejects a non-firebase BlobRef', () {
      expect(provider.publicUrl(foreign), throwsArgumentError);
    });
    test('delete rejects a non-firebase BlobRef', () {
      expect(provider.delete(foreign), throwsArgumentError);
    });
  });
}
