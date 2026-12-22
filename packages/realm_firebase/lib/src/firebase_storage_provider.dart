import 'dart:typed_data';

import 'package:firebase_storage/firebase_storage.dart';
import 'package:realm_core/realm_core.dart';

/// Firebase Cloud Storage implementation of [StorageProvider].
///
/// No-leak: the public surface accepts and returns only [BlobRef] and plain
/// Dart values. `firebase_storage`'s `Reference`, `UploadTask` and
/// `SettableMetadata` never cross the boundary.
///
/// The `FirebaseStorage` instance is injectable so tests can substitute a
/// mock/fake — the same DI-seam convention the app's `ProfilePictureService`
/// and `TilesetStorageService` already use.
class FirebaseStorageProvider implements StorageProvider {
  /// Creates a provider over [storage] (defaults to [FirebaseStorage.instance]).
  FirebaseStorageProvider({FirebaseStorage? storage})
      : _storage = storage ?? FirebaseStorage.instance;

  final FirebaseStorage _storage;

  @override
  BlobRef refAt(String path) =>
      BlobRef(backend: StorageBackendId.firebase, path: path);

  @override
  Future<BlobRef> upload(
    Uint8List bytes, {
    required String path,
    String? contentType,
  }) async {
    final ref = _storage.ref(path);
    await ref.putData(
      bytes,
      contentType == null
          ? SettableMetadata()
          : SettableMetadata(contentType: contentType),
    );
    return refAt(path);
  }

  @override
  Future<Uint8List?> download(BlobRef ref) async {
    _assertFirebaseBackend(ref);
    // getData's own null also means "no object", so both paths give null.
    return _nullIfMissing<Uint8List?>(() => _storage.ref(ref.path).getData());
  }

  @override
  Future<Uri?> publicUrl(BlobRef ref) async {
    _assertFirebaseBackend(ref);
    final url =
        await _nullIfMissing(() => _storage.ref(ref.path).getDownloadURL());
    return url == null ? null : Uri.parse(url);
  }

  @override
  Future<void> delete(BlobRef ref) async {
    _assertFirebaseBackend(ref);
    await _nullIfMissing(() => _storage.ref(ref.path).delete());
  }

  /// Runs [op], turning Firebase's "no object at this reference" into null so
  /// that a missing blob never crosses the boundary as a `FirebaseException`.
  static Future<T?> _nullIfMissing<T>(Future<T> Function() op) async {
    try {
      return await op();
    } on FirebaseException catch (e) {
      if (e.code == _objectNotFound) return null;
      rethrow;
    }
  }

  /// Firebase Storage's error code for a reference with no object behind it.
  static const _objectNotFound = 'object-not-found';

  /// A [BlobRef] minted by another backend (s3/local) must never be routed
  /// through the Firebase provider — the `path` grammar is backend-specific.
  void _assertFirebaseBackend(BlobRef ref) {
    if (ref.backend != StorageBackendId.firebase) {
      throw ArgumentError.value(
        ref.backend.value,
        'ref.backend',
        'FirebaseStorageProvider only handles firebase-backed blobs',
      );
    }
  }
}
