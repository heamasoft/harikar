// lib/core/session.dart
// ─────────────────────────────────────────────────────────────
// Holds the API bearer token for the current session.
//
// The server no longer trusts anything the client says about who it
// is — every protected endpoint reads the caller's identity and role
// from this token. Losing it means being logged out, not being
// downgraded to a normal user, so nothing here is security-critical
// on its own; the token itself is the credential.
//
// Kept in memory for synchronous access from ApiService._headers(),
// and mirrored into SharedPreferences so a restart stays logged in.
// ─────────────────────────────────────────────────────────────

import 'package:shared_preferences/shared_preferences.dart';

class Session {
  Session._();
  static final Session instance = Session._();

  static const String _prefKey = 'auth_token';

  String? _token;

  /// The current bearer token, or null when logged out.
  String? get token => _token;

  bool get isAuthenticated => _token != null && _token!.isNotEmpty;

  /// Load the persisted token. Call once during app start-up, before
  /// the first API request.
  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString(_prefKey);
    _token = (stored != null && stored.isNotEmpty) ? stored : null;
  }

  /// Store a token issued by login / register / password reset.
  Future<void> save(String token) async {
    _token = token;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefKey, token);
  }

  /// Forget the token — on logout, or when the server answers 401.
  Future<void> clear() async {
    _token = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_prefKey);
  }
}
