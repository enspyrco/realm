import 'dart:async';
import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart' as fb;
import 'package:http/http.dart' as http;
import 'package:realm_core/realm_core.dart';

/// Firebase implementation of [AuthProvider].
///
/// **No-leak**: the public surface returns only engine types. A
/// `firebase_auth.User` is translated to [RealmUser] at the boundary and a
/// `FirebaseAuthException` is translated to a [RealmAuthException] subtype;
/// neither Firebase type ever escapes.
///
/// **Credential exchange**: [getCredential] does NOT return the Firebase ID
/// token. It sends that native token to the Realm credential-exchange endpoint
/// ([exchangeEndpoint]), which verifies it server-side (Firebase Admin SDK) and
/// mints an opaque [RealmCredential]. This is what keeps the engine and the
/// LiveKit-mint endpoint provider-agnostic — see `packages/realm_core/DESIGN.md`,
/// "Credential exchange boundary" (resolved 2026-08-10).
///
/// **Scope note**: [signIn] handles [Anonymous], [EmailPassword], and the
/// token-carrying [GoogleIdToken] and [AppleIdToken], whose platform sign-in UI
/// the app runs. Flows that would need realm to run a platform plugin itself
/// ([GoogleAuth], [AppleAuth], GitHub, magic-link, passkey) throw
/// [UnsupportedError].
class FirebaseAuthProvider implements AuthProvider, EmailPasswordAccounts {
  /// Creates a provider over [auth] (defaults to `FirebaseAuth.instance`),
  /// exchanging Firebase ID tokens for [RealmCredential]s at [exchangeEndpoint].
  ///
  /// [httpClient] is a DI seam for tests; defaults to a fresh [http.Client]
  /// (owned by this provider and closed by [dispose]). [exchangeTimeout] bounds
  /// the exchange POST so a stalled endpoint can't hang auth forever.
  ///
  /// [exchangeEndpoint] MUST be https — the Firebase ID token is POSTed to it,
  /// and over plain http that native credential travels in the clear. Set
  /// [allowInsecureExchangeEndpoint] only for local dev against `http://`.
  FirebaseAuthProvider({
    required this.exchangeEndpoint,
    fb.FirebaseAuth? auth,
    http.Client? httpClient,
    this.exchangeTimeout = const Duration(seconds: 30),
    bool allowInsecureExchangeEndpoint = false,
  })  : _auth = auth ?? fb.FirebaseAuth.instance,
        _http = httpClient ?? http.Client(),
        _ownsHttpClient = httpClient == null {
    if (!allowInsecureExchangeEndpoint && !exchangeEndpoint.isScheme('https')) {
      throw ArgumentError.value(
        exchangeEndpoint,
        'exchangeEndpoint',
        'must be https so the Firebase ID token is not sent in cleartext; '
            'set allowInsecureExchangeEndpoint: true only for local dev',
      );
    }
  }

  /// The Realm credential-exchange endpoint. Receives the Firebase ID token,
  /// returns `{"token": <opaque>, "expiresAt": <ISO-8601>}`.
  final Uri exchangeEndpoint;

  /// Upper bound on the exchange POST before it fails as a network error.
  final Duration exchangeTimeout;

  final fb.FirebaseAuth _auth;
  final http.Client _http;
  final bool _ownsHttpClient;

  /// Releases the internally-created HTTP client. No-op when the caller injected
  /// their own client (they own its lifecycle).
  void dispose() {
    if (_ownsHttpClient) _http.close();
  }

  @override
  RealmUser? get currentUser {
    final u = _auth.currentUser;
    return u == null ? null : _toRealmUser(u);
  }

  @override
  Stream<RealmUser?> userChanges() => _auth
          .userChanges()
          .map((u) => u == null ? null : _toRealmUser(u))
          .handleError((Object e) {
        // A stream ERROR is part of the public surface too — a Firebase
        // exception must not cross the boundary untranslated.
        if (e is fb.FirebaseAuthException) throw _translateAuthException(e);
        throw RealmAuthNetworkError('user stream error: $e');
      });

  @override
  Future<void> signOut() => _auth.signOut();

  @override
  Future<RealmUser> signIn(AuthMethod method) async {
    try {
      final fb.UserCredential cred;
      switch (method) {
        case Anonymous():
          cred = await _auth.signInAnonymously();
        case EmailPassword(:final email, :final password):
          cred = await _auth.signInWithEmailAndPassword(
            email: email,
            password: password,
          );
        case GoogleIdToken(:final idToken):
          cred = await _auth.signInWithCredential(
            fb.GoogleAuthProvider.credential(idToken: idToken),
          );
        case AppleIdToken(
            :final identityToken,
            :final authorizationCode,
            :final rawNonce,
          ):
          // firebase_auth verifies Apple sign-in with both the identity token
          // and the authorization code.
          cred = await _auth.signInWithCredential(
            fb.OAuthProvider(_appleProviderId).credential(
              idToken: identityToken,
              accessToken: authorizationCode,
              rawNonce: rawNonce,
            ),
          );
        default:
          throw UnsupportedError(
            '${method.runtimeType} sign-in is not supported by '
            'FirebaseAuthProvider',
          );
      }
      final user = cred.user ??
          (throw const RealmAuthCredentialInvalid('sign-in returned no user'));
      // Apple sends the name only on the first sign-in, so keep it then.
      final appleName = method is AppleIdToken ? method.fullName : null;
      if (appleName != null && _nullIfEmpty(user.displayName) == null) {
        return _toRealmUser(await _withDisplayName(user, appleName));
      }
      return _toRealmUser(user);
    } on fb.FirebaseAuthException catch (e) {
      throw _translateAuthException(e);
    }
  }

  @override
  Future<RealmUser> createAccount(
    EmailPassword credentials, {
    String? displayName,
  }) async {
    try {
      final cred = await _auth.createUserWithEmailAndPassword(
        email: credentials.email,
        password: credentials.password,
      );
      final user = cred.user ??
          (throw const RealmAuthCredentialInvalid(
            'account creation returned no user',
          ));
      final name = _nullIfEmpty(displayName);
      return _toRealmUser(
        name == null ? user : await _withDisplayName(user, name),
      );
    } on fb.FirebaseAuthException catch (e) {
      throw _translateAuthException(e);
    }
  }

  @override
  Future<void> sendPasswordReset({required String email}) async {
    try {
      await _auth.sendPasswordResetEmail(email: email);
    } on fb.FirebaseAuthException catch (e) {
      throw _translateAuthException(e);
    }
  }

  /// Sets [user]'s display name to [name] and returns the reloaded user.
  Future<fb.User> _withDisplayName(fb.User user, String name) async {
    await user.updateDisplayName(name);
    await user.reload();
    return _auth.currentUser ?? user;
  }

  /// Firebase's provider id for Sign in with Apple.
  static const _appleProviderId = 'apple.com';

  @override
  Future<RealmCredential> getCredential({bool forceRefresh = false}) async {
    final user = _auth.currentUser;
    if (user == null) {
      throw const RealmAuthCredentialInvalid('no signed-in user');
    }

    final String idToken;
    try {
      final token = await user.getIdToken(forceRefresh);
      if (token == null || token.trim().isEmpty) {
        throw const RealmAuthCredentialInvalid('Firebase returned no ID token');
      }
      idToken = token;
    } on RealmAuthException {
      rethrow;
    } on fb.FirebaseAuthException catch (e) {
      throw _translateAuthException(e);
    } on Exception catch (e) {
      // A platform-channel fault (PlatformException, …) must not escape the
      // AuthProvider contract untranslated — same fail-closed posture as the
      // HTTP path below.
      throw RealmAuthNetworkError('failed to fetch ID token: $e');
    }

    final http.Response response;
    try {
      response = await _http
          .post(
            exchangeEndpoint,
            headers: const {'content-type': 'application/json'},
            body: jsonEncode({'idToken': idToken}),
          )
          .timeout(exchangeTimeout);
    } on TimeoutException catch (_) {
      throw const RealmAuthNetworkError('exchange request timed out');
    } on Exception catch (e) {
      // Any transport failure (ClientException, SocketException, TLS handshake,
      // …) must not escape as a raw type — the AuthProvider contract requires a
      // RealmAuthException. Fail closed as a network error.
      throw RealmAuthNetworkError('exchange request failed: $e');
    }

    final status = response.statusCode;
    if (status == 200) return _parseCredential(response.body);
    if (status == 429) {
      throw const RealmAuthRateLimited('exchange endpoint rate-limited');
    }
    // Only 400/401/403 mean "the exchange rejected THIS credential" → re-auth.
    // Other 4xx (404 wrong path, 408 timeout, 413, …) and all 5xx are transport
    // /server faults → network (retry), not a reason to bounce the user to
    // sign-in.
    if (status == 400 || status == 401 || status == 403) {
      throw RealmAuthCredentialInvalid(
        'exchange endpoint rejected the credential (HTTP $status)',
      );
    }
    throw RealmAuthNetworkError('exchange endpoint returned HTTP $status');
  }

  RealmCredential _parseCredential(String body) {
    try {
      final decoded = jsonDecode(body);
      // A 200 with valid-but-wrong-shape JSON (an array, a bare string) must
      // fail closed, not throw an uncaught cast error.
      if (decoded is! Map) {
        throw const RealmAuthCredentialInvalid(
          'exchange response was not a JSON object',
        );
      }
      final token = decoded['token'];
      final expiresRaw = decoded['expiresAt'];
      if (token is! String || token.isEmpty || expiresRaw is! String) {
        throw const RealmAuthCredentialInvalid(
          'exchange response missing token or expiresAt',
        );
      }
      final expiresAt = DateTime.parse(expiresRaw);
      // Reject a naive (zone-less) timestamp: Dart parses it as LOCAL time, so
      // credential expiry would become client-timezone dependent — wrong at a
      // security boundary. Require a Z/offset (→ isUtc after parse).
      if (!expiresAt.isUtc) {
        throw const RealmAuthCredentialInvalid(
          'exchange expiresAt must be UTC (Z or explicit offset)',
        );
      }
      // Reject an already-expired credential at parse rather than caching a
      // corpse and only discovering it at mint.
      if (!expiresAt.isAfter(DateTime.now().toUtc())) {
        throw const RealmAuthCredentialInvalid(
          'exchange returned an already-expired credential',
        );
      }
      return RealmCredential(token: token, expiresAt: expiresAt);
    } on FormatException catch (e) {
      throw RealmAuthCredentialInvalid(
          'malformed exchange response: ${e.message}');
    }
  }

  RealmUser _toRealmUser(fb.User u) => RealmUser(
        id: UserId(u.uid),
        providerIds: _providerIds(u),
        displayName: _nullIfEmpty(u.displayName),
        email: _nullIfEmpty(u.email),
        avatarUrl: u.photoURL == null ? null : Uri.tryParse(u.photoURL!),
        emailVerified: u.emailVerified,
      );

  /// Maps Firebase's provider strings to engine [AuthProviderId]s.
  ///
  /// Display-only — [AuthProviderId] must never gate access (a provider string
  /// is forgeable; trust comes from the exchange-verified [RealmCredential]).
  Set<AuthProviderId> _providerIds(fb.User u) {
    // Anonymous is a deliberate singleton: no external provider vouched for the
    // identity, so `firebase` (added below for real sign-ins as the verifying
    // authority) would be misleading — there is nothing for it to have verified.
    if (u.isAnonymous) return {AuthProviderId.anonymous};
    final ids = <AuthProviderId>{};
    for (final info in u.providerData) {
      // wire-ok: Firebase's own provider ids, mapped to engine ids here only
      switch (info.providerId) {
        case 'google.com':
          ids.add(AuthProviderId.google);
        case _appleProviderId:
          ids.add(AuthProviderId.apple);
        case 'github.com':
          ids.add(AuthProviderId.github);
        case 'password':
          ids.add(AuthProviderId.emailPassword);
        default:
          // Unknown wire (phone, microsoft.com, a future/custom provider):
          // keep it as an open-set id rather than dropping it, so the display
          // surface stays truthful. AuthProviderId is an open set by design.
          ids.add(AuthProviderId(info.providerId));
      }
    }
    // Firebase is always the verifying authority for this plugin.
    ids.add(AuthProviderId.firebase);
    return ids;
  }

  RealmAuthException _translateAuthException(fb.FirebaseAuthException e) {
    // wire-ok: Firebase's own error codes, mapped to engine types here only
    switch (e.code) {
      case 'network-request-failed':
        return RealmAuthNetworkError(e.message ?? 'network error');
      case 'too-many-requests':
        return RealmAuthRateLimited(e.message ?? 'rate limited');
      case 'user-not-found':
        return RealmAuthAccountNotFound(
            e.message ?? 'no account for that email');
      case 'wrong-password':
        return RealmAuthWrongPassword(e.message ?? 'wrong password');
      case 'invalid-email':
        return RealmAuthInvalidEmail(e.message ?? 'invalid email address');
      case 'user-disabled':
        return RealmAuthAccountDisabled(e.message ?? 'account disabled');
      case 'email-already-in-use':
        return RealmAuthEmailInUse(e.message ?? 'email already in use');
      case 'weak-password':
        return RealmAuthWeakPassword(e.message ?? 'password too weak');
      case 'invalid-credential':
        return RealmAuthCredentialInvalid(e.message ?? 'credential invalid');
      default:
        return RealmAuthCredentialInvalid(e.message ?? e.code);
    }
  }

  static String? _nullIfEmpty(String? s) => (s == null || s.isEmpty) ? null : s;
}
