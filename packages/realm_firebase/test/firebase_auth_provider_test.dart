import 'dart:convert';

import 'package:firebase_auth/firebase_auth.dart' as fb;
import 'package:firebase_auth_mocks/firebase_auth_mocks.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:realm_core/realm_core.dart';
import 'package:realm_firebase/realm_firebase.dart';
import 'package:test/test.dart';

/// The mock, plus the credential each sign-in was given, and a Firebase error
/// code every call can be made to fail with. The mock itself can do neither.
class _ScriptedAuth extends MockFirebaseAuth {
  _ScriptedAuth({super.mockUser, this.failWith});

  final String? failWith;
  fb.AuthCredential? lastCredential;

  void _maybeFail() {
    final code = failWith;
    if (code != null) throw fb.FirebaseAuthException(code: code);
  }

  @override
  Future<fb.UserCredential> signInWithCredential(
      fb.AuthCredential? credential) {
    lastCredential = credential;
    _maybeFail();
    return super.signInWithCredential(credential);
  }

  @override
  Future<fb.UserCredential> signInWithEmailAndPassword({
    required String email,
    required String password,
  }) {
    _maybeFail();
    return super.signInWithEmailAndPassword(email: email, password: password);
  }

  @override
  Future<fb.UserCredential> createUserWithEmailAndPassword({
    required String email,
    required String password,
  }) {
    _maybeFail();
    return super
        .createUserWithEmailAndPassword(email: email, password: password);
  }

  @override
  Future<void> sendPasswordResetEmail({
    required String email,
    fb.ActionCodeSettings? actionCodeSettings,
  }) {
    _maybeFail();
    return super.sendPasswordResetEmail(email: email);
  }
}

void main() {
  final exchangeUrl = Uri.parse('https://realm.example/exchange');

  FirebaseAuthProvider providerWith({
    MockFirebaseAuth? auth,
    http.Client? client,
  }) =>
      FirebaseAuthProvider(
        exchangeEndpoint: exchangeUrl,
        auth: auth ?? MockFirebaseAuth(),
        // Default client fails loudly if a test reaches the network unexpectedly.
        httpClient: client ?? MockClient((_) async => http.Response('{}', 500)),
      );

  MockFirebaseAuth signedInAuth() => MockFirebaseAuth(
        signedIn: true,
        mockUser: MockUser(uid: 'u1', displayName: 'Ada', email: 'ada@x.io'),
      );

  group('translation (no-leak)', () {
    test('currentUser maps a signed-in Firebase user to RealmUser', () {
      final user = providerWith(auth: signedInAuth()).currentUser;
      expect(user, isNotNull);
      expect(user!.id.value, 'u1');
      expect(user.displayName, 'Ada');
      expect(user.email, 'ada@x.io');
      expect(user.providerIds, contains(AuthProviderId.firebase));
    });

    test('currentUser is null when signed out', () {
      expect(providerWith(auth: MockFirebaseAuth()).currentUser, isNull);
    });

    test('an anonymous user maps to exactly the anonymous provider id', () {
      final auth = MockFirebaseAuth(
        signedIn: true,
        mockUser: MockUser(isAnonymous: true, uid: 'anon'),
      );
      expect(
        providerWith(auth: auth).currentUser!.providerIds,
        {AuthProviderId.anonymous},
      );
    });
  });

  group('getCredential — exchanges the ID token, never returns it', () {
    test('POSTs the Firebase ID token and returns the exchange credential',
        () async {
      String? sentBody;
      Uri? sentUrl;
      final expiry = DateTime.now().toUtc().add(const Duration(hours: 1));
      final client = MockClient((req) async {
        sentBody = req.body;
        sentUrl = req.url;
        return http.Response(
          jsonEncode({
            'token': 'realm-opaque-token',
            'expiresAt': expiry.toIso8601String(),
          }),
          200,
        );
      });

      final cred = await providerWith(auth: signedInAuth(), client: client)
          .getCredential();

      expect(cred.token, 'realm-opaque-token');
      expect(cred.expiresAt, expiry);
      expect(sentUrl, exchangeUrl);
      // The native Firebase ID token was sent to the exchange, not handed back.
      expect(sentBody, contains('idToken'));
      expect(cred.token, isNot(contains('fake_iss')));
    });

    test('no signed-in user → RealmAuthCredentialInvalid', () {
      expect(
        providerWith(auth: MockFirebaseAuth()).getCredential(),
        throwsA(isA<RealmAuthCredentialInvalid>()),
      );
    });

    test('401 from exchange → RealmAuthCredentialInvalid', () {
      final client = MockClient((_) async => http.Response('no', 401));
      expect(
        providerWith(auth: signedInAuth(), client: client).getCredential(),
        throwsA(isA<RealmAuthCredentialInvalid>()),
      );
    });

    test('429 from exchange → RealmAuthRateLimited', () {
      final client = MockClient((_) async => http.Response('slow down', 429));
      expect(
        providerWith(auth: signedInAuth(), client: client).getCredential(),
        throwsA(isA<RealmAuthRateLimited>()),
      );
    });

    test('malformed 200 body (missing expiresAt) → RealmAuthCredentialInvalid',
        () {
      final client =
          MockClient((_) async => http.Response('{"token":"x"}', 200));
      expect(
        providerWith(auth: signedInAuth(), client: client).getCredential(),
        throwsA(isA<RealmAuthCredentialInvalid>()),
      );
    });

    test('a naive (zone-less) expiresAt → RealmAuthCredentialInvalid', () {
      final client = MockClient((_) async => http.Response(
            jsonEncode({'token': 't', 'expiresAt': '2026-08-10T09:00:00'}),
            200,
          ));
      expect(
        providerWith(auth: signedInAuth(), client: client).getCredential(),
        throwsA(isA<RealmAuthCredentialInvalid>()),
      );
    });

    test('a 400 is a credential failure, not a network error', () {
      final client = MockClient((_) async => http.Response('bad', 400));
      expect(
        providerWith(auth: signedInAuth(), client: client).getCredential(),
        throwsA(isA<RealmAuthCredentialInvalid>()),
      );
    });

    test('a 500 is a network error', () {
      final client = MockClient((_) async => http.Response('oops', 500));
      expect(
        providerWith(auth: signedInAuth(), client: client).getCredential(),
        throwsA(isA<RealmAuthNetworkError>()),
      );
    });

    test('a 404 is a network error, not a credential failure', () {
      final client = MockClient((_) async => http.Response('nope', 404));
      expect(
        providerWith(auth: signedInAuth(), client: client).getCredential(),
        throwsA(isA<RealmAuthNetworkError>()),
      );
    });

    test('an already-expired 200 credential is rejected', () {
      final past = DateTime.now()
          .toUtc()
          .subtract(const Duration(minutes: 5))
          .toIso8601String();
      final client = MockClient((_) async => http.Response(
            jsonEncode({'token': 't', 'expiresAt': past}),
            200,
          ));
      expect(
        providerWith(auth: signedInAuth(), client: client).getCredential(),
        throwsA(isA<RealmAuthCredentialInvalid>()),
      );
    });

    test('valid-but-wrong-shape 200 body (JSON array) fails closed', () {
      // Regression: `jsonDecode(...) as Map` would throw an uncaught TypeError
      // on a non-object body; it must fail closed instead.
      final client = MockClient((_) async => http.Response('["nope"]', 200));
      expect(
        providerWith(auth: signedInAuth(), client: client).getCredential(),
        throwsA(isA<RealmAuthCredentialInvalid>()),
      );
    });
  });

  group('signIn', () {
    test('anonymous sign-in returns a RealmUser', () async {
      final user = await providerWith(auth: MockFirebaseAuth())
          .signIn(const Anonymous());
      expect(user.providerIds, contains(AuthProviderId.anonymous));
    });

    test('an unwired provider throws UnsupportedError, not a silent failure',
        () {
      expect(
        providerWith(auth: MockFirebaseAuth()).signIn(const GoogleAuth()),
        throwsA(isA<UnsupportedError>()),
      );
    });
  });

  group('token-carrying sign-in', () {
    test('GoogleIdToken signs in with a Google credential carrying the token',
        () async {
      final auth = _ScriptedAuth(mockUser: MockUser(uid: 'g1'));
      final user = await providerWith(auth: auth)
          .signIn(const GoogleIdToken(idToken: 'google-id-token'));
      expect(user.id.value, 'g1');
      final cred = auth.lastCredential;
      expect(cred, isA<fb.GoogleAuthCredential>());
      expect(cred!.providerId, 'google.com');
      expect((cred as fb.GoogleAuthCredential).idToken, 'google-id-token');
    });

    const apple = AppleIdToken(
      identityToken: 'apple-id-token',
      authorizationCode: 'apple-code',
      rawNonce: 'raw-nonce',
      givenName: 'Ada',
      familyName: 'Lovelace',
    );

    test('AppleIdToken passes the token, the code and the raw nonce', () async {
      final auth = _ScriptedAuth(mockUser: MockUser(uid: 'a1'));
      await providerWith(auth: auth).signIn(apple);
      final cred = auth.lastCredential;
      expect(cred, isA<fb.OAuthCredential>());
      cred as fb.OAuthCredential;
      expect(cred.providerId, 'apple.com');
      expect(cred.idToken, 'apple-id-token');
      expect(cred.accessToken, 'apple-code');
      expect(cred.rawNonce, 'raw-nonce');
    });

    test("Apple's first-sign-in name becomes the display name", () async {
      final auth = _ScriptedAuth(mockUser: MockUser(uid: 'a1'));
      final user = await providerWith(auth: auth).signIn(apple);
      expect(user.displayName, 'Ada Lovelace');
    });

    test('an existing display name is kept', () async {
      final auth =
          _ScriptedAuth(mockUser: MockUser(uid: 'a1', displayName: 'Countess'));
      final user = await providerWith(auth: auth).signIn(apple);
      expect(user.displayName, 'Countess');
    });

    test('a failed credential sign-in is translated', () {
      final auth = _ScriptedAuth(failWith: 'invalid-credential');
      expect(
        providerWith(auth: auth)
            .signIn(const GoogleIdToken(idToken: 'expired')),
        throwsA(isA<RealmAuthCredentialInvalid>()),
      );
    });

    test('AppleIdToken.fullName joins the non-empty parts, or is null', () {
      String? name(String? given, String? family) => AppleIdToken(
            identityToken: '',
            authorizationCode: '',
            rawNonce: '',
            givenName: given,
            familyName: family,
          ).fullName;
      expect(name(null, null), isNull);
      expect(name(' ', ''), isNull);
      expect(name(' Ada ', null), 'Ada');
      expect(name('Ada', 'Lovelace'), 'Ada Lovelace');
    });
  });

  group('email-and-password accounts', () {
    test('createAccount signs the new account in with its display name',
        () async {
      final user = await providerWith(auth: _ScriptedAuth()).createAccount(
        const EmailPassword(email: 'ada@x.io', password: 'correct horse'),
        displayName: 'Ada',
      );
      expect(user.email, 'ada@x.io');
      expect(user.displayName, 'Ada');
    });

    test('sendPasswordReset completes', () async {
      await expectLater(
        providerWith(auth: _ScriptedAuth())
            .sendPasswordReset(email: 'ada@x.io'),
        completes,
      );
    });

    test('sendPasswordReset translates a Firebase error', () {
      expect(
        providerWith(auth: _ScriptedAuth(failWith: 'invalid-email'))
            .sendPasswordReset(email: 'not-an-email'),
        throwsA(isA<RealmAuthInvalidEmail>()),
      );
    });
  });

  group('each Firebase error code becomes its own type', () {
    const signUp = EmailPassword(email: 'ada@x.io', password: 'pw');
    for (final (code, matcher) in <(String, TypeMatcher<RealmAuthException>)>[
      ('user-not-found', isA<RealmAuthAccountNotFound>()),
      ('wrong-password', isA<RealmAuthWrongPassword>()),
      ('invalid-email', isA<RealmAuthInvalidEmail>()),
      ('user-disabled', isA<RealmAuthAccountDisabled>()),
      ('email-already-in-use', isA<RealmAuthEmailInUse>()),
      ('weak-password', isA<RealmAuthWeakPassword>()),
      ('too-many-requests', isA<RealmAuthRateLimited>()),
      ('network-request-failed', isA<RealmAuthNetworkError>()),
    ]) {
      test(code, () {
        expect(
          providerWith(auth: _ScriptedAuth(failWith: code))
              .createAccount(signUp),
          throwsA(matcher),
        );
      });
    }

    test('the sign-in rejections are still RealmAuthCredentialInvalid', () {
      for (final code in [
        'user-not-found',
        'wrong-password',
        'invalid-email',
        'user-disabled',
      ]) {
        expect(
          providerWith(auth: _ScriptedAuth(failWith: code)).signIn(signUp),
          throwsA(isA<RealmAuthCredentialInvalid>()),
          reason: code,
        );
      }
    });
  });

  group('exchange endpoint safety', () {
    test('a non-https exchange endpoint is rejected at construction', () {
      expect(
        () => FirebaseAuthProvider(
          exchangeEndpoint: Uri.parse('http://insecure.example/exchange'),
          auth: MockFirebaseAuth(),
        ),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('http is allowed only under the explicit dev flag', () {
      expect(
        () => FirebaseAuthProvider(
          exchangeEndpoint: Uri.parse('http://localhost:8080/exchange'),
          auth: MockFirebaseAuth(),
          allowInsecureExchangeEndpoint: true,
        ),
        returnsNormally,
      );
    });

    test('a stalled exchange times out as RealmAuthNetworkError', () {
      final client = MockClient((_) async {
        await Future<void>.delayed(const Duration(seconds: 2));
        return http.Response('{}', 200);
      });
      final provider = FirebaseAuthProvider(
        exchangeEndpoint: exchangeUrl,
        auth: signedInAuth(),
        httpClient: client,
        exchangeTimeout: const Duration(milliseconds: 20),
      );
      expect(
        provider.getCredential(),
        throwsA(isA<RealmAuthNetworkError>()),
      );
    });
  });

  test('signOut clears currentUser', () async {
    final provider = providerWith(auth: signedInAuth());
    expect(provider.currentUser, isNotNull);
    await provider.signOut();
    expect(provider.currentUser, isNull);
  });
}
