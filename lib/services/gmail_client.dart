import 'dart:convert';

import 'package:google_sign_in/google_sign_in.dart';
import 'package:http/http.dart' as http;

import 'email_alert_parser.dart';

/// The one Gmail permission the app asks for: read-only mail access.
///
/// No narrower scope can do the job — gmail.metadata cannot search or read
/// a body. Google's consent screen words it as reading all email; the app
/// only ever SEARCHES for known bank alert senders and reads those
/// (GmailSyncService.buildQuery), on the phone, with no server of ours.
const String kGmailReadonlyScope =
    'https://www.googleapis.com/auth/gmail.readonly';

/// Gets Gmail access tokens. Google in the app; a fake in tests.
abstract class GmailAuthorizer {
  /// A token without showing anything, or null when the person has to be
  /// asked again (never connected, access revoked, token gone).
  Future<String?> silentToken();

  /// Shows Google's account picker and consent screen. Throws when the
  /// person cancels or Google refuses.
  Future<String> interactiveToken();

  /// Forget a token Gmail rejected, so the next [silentToken] fetches anew.
  Future<void> forgetToken(String token);

  /// Withdraw the app's access at Google (Disconnect).
  Future<void> revoke(String token);
}

/// [GmailAuthorizer] through Google Play services' authorization API, for
/// one set of [scopes] — gmail.readonly by default; Drive backup asks for
/// drive.file through the same class.
///
/// Authorization only — no Google sign-in, no ID token, no web client: the
/// app needs a token to read mail, not to know who the person is. The
/// Android OAuth client is matched by package name and signing-key SHA-1
/// in the Google Cloud project (notes/gmail-sync-setup.md).
///
/// One grant covers every scope the app has: revoking a token ([revoke], on
/// Gmail's Disconnect) withdraws Drive's access too, and Drive backup then
/// asks to reconnect.
class GoogleGmailAuthorizer implements GmailAuthorizer {
  GoogleGmailAuthorizer({
    http.Client Function()? httpClient,
    this.scopes = const [kGmailReadonlyScope],
  }) : _http = httpClient ?? http.Client.new;

  final http.Client Function() _http;
  final List<String> scopes;
  static Future<void>? _initializing;

  Future<GoogleSignInAuthorizationClient> _client() async {
    await (_initializing ??= GoogleSignIn.instance.initialize());
    return GoogleSignIn.instance.authorizationClient;
  }

  @override
  Future<String?> silentToken() async {
    final auth = await (await _client()).authorizationForScopes(scopes);
    return auth?.accessToken;
  }

  @override
  Future<String> interactiveToken() async {
    final auth = await (await _client()).authorizeScopes(scopes);
    return auth.accessToken;
  }

  @override
  Future<void> forgetToken(String token) async =>
      (await _client()).clearAuthorizationToken(accessToken: token);

  @override
  Future<void> revoke(String token) async {
    // google_sign_in can only revoke for an account it signed in, and this
    // app never signs in — so revoke the grant at Google's endpoint.
    final client = _http();
    try {
      await client.post(
        Uri.parse('https://oauth2.googleapis.com/revoke'),
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: {'token': token},
      );
    } finally {
      client.close();
    }
  }
}

/// Gmail refused the token (expired or revoked).
class GmailAuthExpired implements Exception {
  const GmailAuthExpired();
}

/// Any other Gmail API failure.
class GmailApiException implements Exception {
  final int status;
  final String body;
  const GmailApiException(this.status, this.body);

  @override
  String toString() => 'GmailApiException($status)';
}

/// The three read-only Gmail calls the sync needs.
class GmailClient {
  GmailClient(this._http, this._token);

  final http.Client _http;
  final String _token;

  static const String _base = 'https://gmail.googleapis.com/gmail/v1/users/me';

  Future<Map<String, dynamic>> _get(String path,
      [Map<String, String>? query]) async {
    final uri = Uri.parse('$_base$path').replace(queryParameters: query);
    final res = await _http
        .get(uri, headers: {'Authorization': 'Bearer $_token'})
        .timeout(const Duration(seconds: 30));
    if (res.statusCode == 401) throw const GmailAuthExpired();
    if (res.statusCode != 200) throw GmailApiException(res.statusCode, res.body);
    return jsonDecode(res.body) as Map<String, dynamic>;
  }

  /// The connected mailbox's address, shown in Settings.
  Future<String?> profileEmail() async =>
      (await _get('/profile'))['emailAddress'] as String?;

  /// One page of message ids matching [query], newest first.
  Future<({List<String> ids, String? nextPage})> listIds(
    String query, {
    String? pageToken,
    int maxResults = 100,
  }) async {
    final json = await _get('/messages', {
      'q': query,
      'maxResults': '$maxResults',
      if (pageToken != null) 'pageToken': pageToken,
    });
    final messages = (json['messages'] as List?) ?? const [];
    return (
      ids: [for (final m in messages) (m as Map)['id'] as String],
      nextPage: json['nextPageToken'] as String?,
    );
  }

  /// One message as an [EmailAlert], or null when it has no readable body.
  Future<EmailAlert?> getAlert(String id) async =>
      alertFromMessage(await _get('/messages/$id', {'format': 'full'}));

  /// A Gmail API message (format=full) → [EmailAlert].
  ///
  /// - From: the bare address inside "Name <address>".
  /// - Authentication-Results: Gmail's OWN header — the first one whose
  ///   value starts with "mx.google.com". A sender can add its own such
  ///   header lower down; EmailAlertParser.isTrusted refuses anything else.
  /// - Body: the text/html part (HDFC sends nothing else), else text/plain.
  ///   Gmail has already undone the transfer encoding; the data is
  ///   base64url of the decoded bytes.
  /// - When: Gmail's internalDate (when the mailbox received it).
  static EmailAlert? alertFromMessage(Map<String, dynamic> message) {
    final payload = message['payload'] as Map<String, dynamic>?;
    if (payload == null) return null;
    final headers = [
      for (final h in (payload['headers'] as List?) ?? const [])
        (
          name: ((h as Map)['name'] as String? ?? '').toLowerCase(),
          value: h['value'] as String? ?? '',
        ),
    ];
    String? header(String name) {
      for (final h in headers) {
        if (h.name == name) return h.value;
      }
      return null;
    }

    final from = _address(header('from') ?? '');
    if (from == null) return null;
    String? gmailAuth;
    for (final h in headers) {
      if (h.name == 'authentication-results' &&
          h.value.trimLeft().toLowerCase().startsWith('mx.google.com')) {
        gmailAuth = h.value;
        break;
      }
    }
    final html = _body(payload, 'text/html') ?? _body(payload, 'text/plain');
    if (html == null) return null;
    final internal = int.tryParse('${message['internalDate'] ?? ''}');
    return EmailAlert(
      from: from,
      subject: header('subject') ?? '',
      html: html,
      receivedAt: internal == null
          ? DateTime.now()
          : DateTime.fromMillisecondsSinceEpoch(internal),
      authenticationResults: gmailAuth,
    );
  }

  static String? _address(String from) {
    final angled = RegExp(r'<([^>]+)>').firstMatch(from);
    final raw = (angled?.group(1) ?? from).trim().toLowerCase();
    return raw.contains('@') ? raw : null;
  }

  static String? _body(Map<String, dynamic> part, String mimeType) {
    if ((part['mimeType'] as String?)?.toLowerCase() == mimeType) {
      final data = (part['body'] as Map?)?['data'] as String?;
      if (data != null && data.isNotEmpty) {
        return utf8.decode(base64Url.decode(base64Url.normalize(data)),
            allowMalformed: true);
      }
    }
    for (final child in (part['parts'] as List?) ?? const []) {
      final found = _body(child as Map<String, dynamic>, mimeType);
      if (found != null) return found;
    }
    return null;
  }
}
