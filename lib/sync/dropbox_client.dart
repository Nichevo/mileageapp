/// Just enough of the Dropbox API to write files: sign-in with PKCE (no app
/// secret, so nothing secret ships in the app), token refresh, upload and
/// delete. The app key is the user's own, pasted in on the phone.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

class DropboxException implements Exception {
  final int status;
  final String body;
  DropboxException(this.status, this.body);
  bool get notFound => status == 409 && body.contains('not_found');
  bool get badToken => status == 401;
  @override
  String toString() {
    if (status == 401) return 'Dropbox sign-in has expired or been revoked. Connect again.';
    if (status == 400 && body.contains('invalid_grant')) return 'That code did not work (they expire after a few minutes). Try Connect again.';
    if (status == 400 && body.contains('client_id')) return 'Dropbox did not recognise the app key.';
    if (status == 409 && body.contains('insufficient_space')) return 'Your Dropbox is full.';
    if (status == 409 && body.contains('no_write_permission')) return 'The Dropbox app has no permission to write there (App folder apps can only write inside their own folder).';
    if (status == 400 && body.contains('scope')) return 'The Dropbox app is missing a permission. Tick files.content.write on its Permissions tab, then connect again.';
    final short = body.length > 200 ? '${body.substring(0, 200)}…' : body;
    return 'Dropbox error $status: $short';
  }
}

/// Tokens from a sign-in or refresh.
class DropboxTokens {
  final String accessToken;
  final String? refreshToken;
  final DateTime expiresAt;
  const DropboxTokens(this.accessToken, this.refreshToken, this.expiresAt);
}

class Pkce {
  final String verifier, challenge;
  Pkce._(this.verifier, this.challenge);

  factory Pkce.generate([Random? random]) {
    final r = random ?? Random.secure();
    const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~';
    final v = List.generate(64, (_) => chars[r.nextInt(chars.length)]).join();
    return Pkce._(v, challengeFor(v));
  }

  static String challengeFor(String verifier) => base64Url.encode(sha256.convert(ascii.encode(verifier)).bytes).replaceAll('=', '');
}

/// The page where the user allows access. With no redirect, Dropbox shows a
/// code to copy back into the app.
Uri dropboxAuthorizeUrl(String appKey, String challenge) => Uri.https('www.dropbox.com', '/oauth2/authorize', {
      'client_id': appKey,
      'response_type': 'code',
      'code_challenge': challenge,
      'code_challenge_method': 'S256',
      'token_access_type': 'offline',
    });

/// JSON for the Dropbox-API-Arg header: anything outside ASCII escaped.
String headerJson(Object value) => jsonEncode(value).replaceAllMapped(RegExp(r'[^\x20-\x7e]'), (m) {
      final c = m[0]!.codeUnitAt(0);
      return '\\u${c.toRadixString(16).padLeft(4, '0')}';
    });

/// Joins the sync folder and a relative path into a Dropbox path.
String dropboxPath(String folder, String relative) {
  var f = folder.trim().replaceAll('\\', '/');
  if (!f.startsWith('/')) f = '/$f';
  while (f.endsWith('/')) {
    f = f.substring(0, f.length - 1);
  }
  return '$f/$relative';
}

class DropboxClient {
  final String appKey;
  final http.Client _http;
  DropboxClient(this.appKey, {http.Client? client}) : _http = client ?? http.Client();

  String? _access;
  DateTime? _expires;
  String? refreshToken;

  /// Called with fresh tokens so they can be saved.
  void Function(DropboxTokens)? onTokens;

  void useTokens({String? access, DateTime? expires, required String refresh}) {
    _access = access;
    _expires = expires;
    refreshToken = refresh;
  }

  Future<DropboxTokens> _token(Map<String, String> body) async {
    final r = await _http.post(Uri.https('api.dropboxapi.com', '/oauth2/token'), body: {...body, 'client_id': appKey}).timeout(const Duration(seconds: 30));
    if (r.statusCode != 200) throw DropboxException(r.statusCode, r.body);
    final j = jsonDecode(r.body) as Map<String, dynamic>;
    final t = DropboxTokens(
      j['access_token'] as String,
      (j['refresh_token'] as String?) ?? refreshToken,
      DateTime.now().add(Duration(seconds: ((j['expires_in'] as num?) ?? 14400).toInt() - 120)),
    );
    _access = t.accessToken;
    _expires = t.expiresAt;
    refreshToken = t.refreshToken;
    onTokens?.call(t);
    return t;
  }

  /// Swaps the code the user copied from Dropbox for tokens.
  Future<DropboxTokens> finishSignIn(String code, String verifier) =>
      _token({'grant_type': 'authorization_code', 'code': code.trim(), 'code_verifier': verifier});

  Future<String> _accessToken() async {
    if (_access != null && _expires != null && DateTime.now().isBefore(_expires!)) return _access!;
    if (refreshToken == null) throw DropboxException(401, 'not connected');
    return (await _token({'grant_type': 'refresh_token', 'refresh_token': refreshToken!})).accessToken;
  }

  /// Runs [send] with a valid token: refreshes once on 401 and waits out
  /// rate limits a few times.
  Future<http.Response> _call(Future<http.Response> Function(String token) send) async {
    var refreshed = false;
    for (var attempt = 0;; attempt++) {
      final r = await send(await _accessToken()).timeout(const Duration(seconds: 60));
      if (r.statusCode == 200) return r;
      if (r.statusCode == 401 && !refreshed && refreshToken != null) {
        _access = null;
        refreshed = true;
        continue;
      }
      final busy = r.statusCode == 429 || r.statusCode == 503 || (r.statusCode == 409 && r.body.contains('too_many_write_operations'));
      if (busy && attempt < 4) {
        final wait = int.tryParse(r.headers['retry-after'] ?? '') ?? (2 << attempt);
        await Future<void>.delayed(Duration(seconds: wait.clamp(1, 60)));
        continue;
      }
      throw DropboxException(r.statusCode, r.body);
    }
  }

  /// The signed-in account's name, to show who is connected.
  Future<String?> accountName() async {
    final r = await _call((t) => _http.post(Uri.https('api.dropboxapi.com', '/2/users/get_current_account'), headers: {'Authorization': 'Bearer $t'}));
    final j = jsonDecode(r.body) as Map<String, dynamic>;
    return ((j['name'] as Map?)?['display_name'] as String?) ?? j['email'] as String?;
  }

  /// Writes a file, replacing any file already there.
  Future<void> upload(String path, List<int> bytes) async {
    await _call((t) => _http.post(
          Uri.https('content.dropboxapi.com', '/2/files/upload'),
          headers: {
            'Authorization': 'Bearer $t',
            'Content-Type': 'application/octet-stream',
            'Dropbox-API-Arg': headerJson({'path': path, 'mode': 'overwrite', 'autorename': false, 'mute': true}),
          },
          body: bytes,
        ));
  }

  /// Deletes a file; one that is already gone is fine.
  Future<void> delete(String path) async {
    try {
      await _call((t) => _http.post(
            Uri.https('api.dropboxapi.com', '/2/files/delete_v2'),
            headers: {'Authorization': 'Bearer $t', 'Content-Type': 'application/json'},
            body: jsonEncode({'path': path}),
          ));
    } on DropboxException catch (e) {
      if (!e.notFound) rethrow;
    }
  }

  /// Signs this app out of Dropbox.
  Future<void> revoke() async {
    try {
      await _call((t) => _http.post(Uri.https('api.dropboxapi.com', '/2/auth/token/revoke'), headers: {'Authorization': 'Bearer $t'}));
    } catch (_) {}
  }
}
