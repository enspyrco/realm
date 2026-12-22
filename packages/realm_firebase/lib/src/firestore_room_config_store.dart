import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:realm_core/realm_core.dart';

/// Firestore implementation of [RoomConfigStore].
///
/// Maps the live `rooms` collection ↔ engine [RoomDescriptor]. **No-leak**: the
/// public surface accepts and returns only engine value types; Firestore's
/// `DocumentSnapshot`, `QuerySnapshot`, `Timestamp` and `FieldValue` never
/// cross the boundary. (The injected `CollectionReference` is a DI seam, the
/// same convention [FirebaseStorageProvider] uses for `FirebaseStorage`.)
///
/// ## Schema mapping (tech-world-era Firestore)
///
/// Engine metadata maps to named top-level fields (`name` →
/// [RoomDescriptor.displayName], plus `ownerId`, `ownerDisplayName`,
/// `editorIds`, `isPublic`, `worldType`). **Every other key in the document is
/// the opaque [RoomDescriptor.worldConfig]** — copied through verbatim without
/// interpretation, so a tilemap (`mapData`), a `mapVersion`, or any future
/// world-authored key rides along and this plugin never depends on `tech_world`.
///
/// ## Visibility: `unlisted` is the level this backend cannot express
///
/// The engine's [RoomVisibility] is three-state, but the live schema stores a
/// two-state `isPublic` bool. The deployed security rules let a room document
/// be read only when `isPublic == true` or the caller is its owner or an
/// editor — so `isPublic: false` gates *reachability*, not just listing:
/// holding the id is not enough to load the room. That is
/// [RoomVisibility.private] (owner and editors are the explicit grant). The
/// mapping is therefore `true ↔ public`, `false ↔ private`.
/// **[RoomVisibility.unlisted] is deliberately unsupported here**: honouring
/// it needs a rule letting anyone holding the id read the document, and
/// accepting it while the rules deny that would make the interface lie. Writes
/// of `unlisted` throw rather than silently tightening to `private`.
///
/// ## `getRoom` is a pure read
///
/// Unlike `tech_world`'s `RoomData.fromFirestore` (which self-heals renames and
/// wall styles by *writing during the read*), this store never writes during a
/// read. A caller that wants those migrations performs them explicitly through
/// [updateRoomMetadata] / [updateRoomConfig].
class FirestoreRoomConfigStore implements RoomConfigStore {
  /// Creates a store over [collection] (defaults to the `rooms` collection).
  ///
  /// [worldTypeRegistry] validates each document's `worldType` wire string on
  /// read — an id does not record which registry vouched for it, so a
  /// stored value is re-`parse`d against this registry rather than trusted.
  /// [defaultWorldType] is used for legacy documents that carry no `worldType`
  /// field (every live room today is implicitly `tech_world`).
  FirestoreRoomConfigStore({
    required WorldTypeRegistry worldTypeRegistry,
    CollectionReference<Map<String, Object?>>? collection,
    String defaultWorldType = 'tech_world',
  })  : _registry = worldTypeRegistry,
        _defaultWorldType = defaultWorldType,
        _collection =
            collection ?? FirebaseFirestore.instance.collection('rooms');

  final WorldTypeRegistry _registry;
  final String _defaultWorldType;
  final CollectionReference<Map<String, Object?>> _collection;

  /// Keys the engine owns. Every other document key is opaque `worldConfig`.
  static const _engineKeys = {
    'name',
    'ownerId',
    'ownerDisplayName',
    'editorIds',
    'isPublic',
    'worldType',
    'createdAt',
    'updatedAt',
  };

  @override
  Future<List<RoomDescriptor>> listRooms({
    UserId? ownedBy,
    RoomVisibility? minVisibility,
  }) async {
    Query<Map<String, Object?>> query = _collection;
    if (ownedBy != null) {
      query = query.where('ownerId', isEqualTo: ownedBy.value);
    }
    // Two-state backend (public / private; unlisted cannot exist), so any
    // threshold above private selects exactly the public rooms. Only
    // `minVisibility: private` (or null) leaves the query unfiltered — and
    // Firestore rejects a whole query that could return a document the caller
    // may not read, so an unfiltered, un-owner-scoped list is permission-denied
    // for anyone but an admin. Authorization stays in the security rules.
    if (minVisibility != null &&
        minVisibility.isAtLeast(RoomVisibility.unlisted)) {
      query = query.where('isPublic', isEqualTo: true);
    }
    final snap = await query.get();
    return snap.docs.map(_toDescriptor).toList();
  }

  @override
  Future<RoomDescriptor?> getRoom(RoomId roomId) async {
    final doc = await _collection.doc(roomId.value).get();
    if (!doc.exists || doc.data() == null) return null;
    return _toDescriptor(doc);
  }

  @override
  Stream<RoomDescriptor> watchRoom(RoomId roomId) => _collection
      .doc(roomId.value)
      .snapshots()
      .where((doc) => doc.exists && doc.data() != null)
      .map(_toDescriptor);

  @override
  Future<RoomDescriptor> createRoom(NewRoomSpec spec) async {
    _rejectEngineKeys(spec.worldConfig, 'worldConfig');
    final data = <String, Object?>{
      'name': spec.displayName,
      'ownerId': spec.ownerId.value,
      if (spec.ownerDisplayName case final name?) 'ownerDisplayName': name,
      'editorIds': spec.editorIds.map((e) => e.value).toList(),
      'isPublic': _isPublicFor(spec.visibility),
      'worldType': spec.worldType.value,
      ...spec.worldConfig, // opaque world keys, stored at top level
      'createdAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
    };
    final ref = await _collection.add(data);
    return RoomDescriptor(
      id: RoomId(ref.id),
      displayName: spec.displayName,
      worldType: spec.worldType,
      visibility: spec.visibility,
      ownerId: spec.ownerId,
      ownerDisplayName: spec.ownerDisplayName,
      worldConfig: spec.worldConfig,
      editorIds: spec.editorIds,
    );
  }

  @override
  Future<void> updateRoomConfig(
    RoomId roomId,
    Map<String, Object?> patch,
  ) async {
    _rejectEngineKeys(patch, 'patch');
    await _collection.doc(roomId.value).update({
      ...patch,
      'updatedAt': FieldValue.serverTimestamp(),
    });
  }

  @override
  Future<void> updateRoomMetadata(
    RoomId roomId,
    RoomMetadataPatch patch, {
    Map<String, Object?> worldConfig = const {},
  }) async {
    _rejectEngineKeys(worldConfig, 'worldConfig');
    await _collection.doc(roomId.value).update({
      ...worldConfig,
      if (patch.displayName case final name?) 'name': name,
      if (patch.visibility case final v?) 'isPublic': _isPublicFor(v),
      'updatedAt': FieldValue.serverTimestamp(),
    });
  }

  @override
  Future<void> addEditor(RoomId roomId, UserId editor) =>
      _collection.doc(roomId.value).update({
        'editorIds': FieldValue.arrayUnion([editor.value]),
        'updatedAt': FieldValue.serverTimestamp(),
      });

  @override
  Future<void> removeEditor(RoomId roomId, UserId editor) =>
      _collection.doc(roomId.value).update({
        'editorIds': FieldValue.arrayRemove([editor.value]),
        'updatedAt': FieldValue.serverTimestamp(),
      });

  @override
  Future<void> deleteRoom(RoomId roomId) =>
      _collection.doc(roomId.value).delete();

  /// A worldConfig key colliding with an engine-metadata field would smuggle a
  /// name, visibility or owner past the typed fields, at creation or on update.
  void _rejectEngineKeys(Map<String, Object?> config, String name) {
    final collisions = config.keys.where(_engineKeys.contains).toList();
    if (collisions.isNotEmpty) {
      throw ArgumentError.value(
        collisions,
        name,
        'worldConfig is opaque world data; these engine-owned metadata keys '
        'are set through NewRoomSpec, updateRoomMetadata, addEditor and '
        'removeEditor',
      );
    }
  }

  bool _isPublicFor(RoomVisibility v) => switch (v) {
        RoomVisibility.public => true,
        RoomVisibility.private => false,
        RoomVisibility.unlisted => throw UnsupportedError(
            'FirestoreRoomConfigStore does not support RoomVisibility.unlisted: '
            'the security rules deny reading an isPublic:false room to anyone '
            'but its owner and editors, so "reachable by anyone holding the id" '
            'cannot be honoured. Use public or private, or change the rules '
            'first.',
          ),
      };

  RoomDescriptor _toDescriptor(DocumentSnapshot<Map<String, Object?>> doc) {
    final data = doc.data()!;
    final worldConfig = <String, Object?>{
      for (final e in data.entries)
        if (!_engineKeys.contains(e.key)) e.key: e.value,
    };
    return RoomDescriptor(
      id: RoomId(doc.id),
      displayName: _requiredString(doc, 'name'),
      // Re-parse the wire against our own registry — a stored brand is not
      // proof of registration here (see WorldTypeId).
      worldType: _worldTypeOf(doc),
      visibility: switch (data['isPublic']) {
        null || true => RoomVisibility.public,
        false => RoomVisibility.private,
        final other => throw _malformed(doc, 'isPublic', 'a bool', other),
      },
      ownerId: UserId(_requiredString(doc, 'ownerId')),
      ownerDisplayName: _optionalString(doc, 'ownerDisplayName'),
      editorIds: switch (data['editorIds']) {
        null => const [],
        final List<Object?> ids => [
            for (final id in ids)
              if (id is String)
                UserId(id)
              else
                throw _malformed(doc, 'editorIds', 'a list of strings', id),
          ],
        final other =>
          throw _malformed(doc, 'editorIds', 'a list of strings', other),
      },
      worldConfig: worldConfig,
      updatedAt: switch (data['updatedAt']) {
        null => null,
        final Timestamp t => t.toDate(),
        final other => throw _malformed(doc, 'updatedAt', 'a timestamp', other),
      },
    );
  }

  static String _requiredString(
    DocumentSnapshot<Map<String, Object?>> doc,
    String key,
  ) =>
      _optionalString(doc, key) ??
      (throw _malformed(doc, key, 'a string', null));

  static String? _optionalString(
    DocumentSnapshot<Map<String, Object?>> doc,
    String key,
  ) =>
      switch (doc.data()?[key]) {
        null => null,
        final String value => value,
        final other => throw _malformed(doc, key, 'a string', other),
      };

  /// The room's world type, parsed against this store's registry.
  WorldTypeId _worldTypeOf(DocumentSnapshot<Map<String, Object?>> doc) {
    final wire = _optionalString(doc, 'worldType') ?? _defaultWorldType;
    return WorldTypeId.parse(wire, _registry) ??
        (throw _malformed(doc, 'worldType', 'a registered world type', wire));
  }

  /// Names the room and field, but only the type of the bad value: the value
  /// itself may be user data that has no place in a log.
  static FormatException _malformed(
    DocumentSnapshot<Map<String, Object?>> doc,
    String key,
    String expected,
    Object? actual,
  ) =>
      FormatException(
        'room ${doc.id}: "$key" must be $expected, got ${actual.runtimeType}',
      );
}
