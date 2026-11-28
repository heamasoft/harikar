// lib/services/api_service.dart
// ─────────────────────────────────────────────────────────────
// Central HTTP service. Every API call goes through here.
// Requests go straight to the API on every platform — the backend
// sends its own CORS headers for web builds.
// ─────────────────────────────────────────────────────────────

import 'dart:convert';
import 'package:http/http.dart' as http;
import '../core/app_constants.dart';
import '../core/app_logger.dart';
import '../core/session.dart';

/// Generic API response wrapper
class ApiResponse<T> {
  final bool success;
  final T? data;
  final String? error;
  final int? statusCode;
  final int? durationMs;

  const ApiResponse({
    required this.success,
    this.data,
    this.error,
    this.statusCode,
    this.durationMs,
  });

  bool get isNetworkError => statusCode == null && error != null;
}

class ApiService {
  ApiService._();
  static final ApiService instance = ApiService._();

  /// True when the decoded response body signals success via either
  /// of the conventions used by this app's PHP backend:
  ///   • `{"status": "success", ...}` — used by older endpoints.
  ///   • `{"success": true,    ...}` — used by newer endpoints
  ///     (e.g. register_user.php, fetch_subcategories, etc.).
  /// Without this dual check, an endpoint returning `success: true`
  /// is wrongly flagged as a failure and its `message` (which is the
  /// success text) is exposed as `response.error`.
  static bool _bodyOk(Map<String, dynamic> decoded) =>
      decoded['status'] == 'success' || decoded['success'] == true;

  // ── No CORS proxy ────────────────────────────────────────────
  // The PHP backend sends its own CORS headers (see
  // __legaryan/db_connection.php), so web builds talk to the API
  // directly. Requests used to be wrapped in corsproxy.io, which now
  // rejects anonymous URLs with HTTP 403 — and routed the login
  // password and bearer token through a third party on the way.

  // ── GET ─────────────────────────────────────────────────────

  Future<ApiResponse<Map<String, dynamic>>> get(
    String url, {
    Map<String, String>? queryParams,
  }) async {
    // Build the final URI with query params
    final rawUri = queryParams != null
        ? Uri.parse(url).replace(queryParameters: queryParams)
        : Uri.parse(url);

    final stopwatch = Stopwatch()..start();
    AppLogger.network('GET', rawUri.toString());

    try {
      final response = await http
          .get(rawUri, headers: _headers())
          .timeout(AppConstants.connectTimeout);

      stopwatch.stop();
      final ms = stopwatch.elapsedMilliseconds;

      AppLogger.network('GET', rawUri.toString(),
          statusCode: response.statusCode, durationMs: ms);

      if (response.statusCode == 200) {
        final decoded = _decode(response.body, rawUri.toString());
        if (decoded == null) {
          return ApiResponse(
            success: false,
            error: 'Invalid JSON response from server',
            statusCode: response.statusCode,
            durationMs: ms,
          );
        }
        return ApiResponse(
          success: true,
          data: decoded,
          statusCode: response.statusCode,
          durationMs: ms,
        );
      } else {
        AppLogger.error('GET failed — HTTP ${response.statusCode}', tag: 'API');
        final decoded = _decode(response.body, rawUri.toString());
        return ApiResponse(
          success: false,
          data: decoded,
          error: decoded?['message']?.toString() ??
              'Server error: ${response.statusCode}',
          statusCode: response.statusCode,
          durationMs: ms,
        );
      }
    } catch (e, stack) {
      stopwatch.stop();
      AppLogger.network('GET', rawUri.toString(), exception: e);
      AppLogger.error('GET exception', exception: e, stack: stack, tag: 'API');
      return ApiResponse(
        success: false,
        error: e.toString(),
        durationMs: stopwatch.elapsedMilliseconds,
      );
    }
  }

  // ── POST ────────────────────────────────────────────────────

  Future<ApiResponse<Map<String, dynamic>>> post(
    String url, {
    Map<String, String>? fields,
    Map<String, dynamic>? jsonBody,
  }) async {
    final uri = Uri.parse(url);
    final stopwatch = Stopwatch()..start();
    AppLogger.network('POST', url);

    try {
      http.Response response;

      if (jsonBody != null) {
        response = await http
            .post(uri,
                headers: {
                  ..._headers(),
                  'Content-Type': 'application/json',
                },
                body: json.encode(jsonBody))
            .timeout(AppConstants.connectTimeout);
      } else {
        response = await http
            .post(uri, headers: _headers(), body: fields ?? {})
            .timeout(AppConstants.connectTimeout);
      }

      stopwatch.stop();
      final ms = stopwatch.elapsedMilliseconds;

      AppLogger.network('POST', url,
          statusCode: response.statusCode, durationMs: ms, body: response.body);

      if (response.statusCode == 200) {
        final decoded = _decode(response.body, url);
        if (decoded == null) {
          return ApiResponse(
            success: false,
            error: 'Invalid JSON response from server',
            statusCode: response.statusCode,
            durationMs: ms,
          );
        }
        final ok = _bodyOk(decoded);
        // Any endpoint that issues a session token (login, register,
        // password reset) — store it here so no screen can forget to.
        if (ok && _tokenIssuers.contains(url)) {
          final token = decoded['token']?.toString();
          if (token != null && token.isNotEmpty) {
            await Session.instance.save(token);
          }
        }
        return ApiResponse(
          success: ok,
          data: decoded,
          statusCode: response.statusCode,
          durationMs: ms,
          error: ok ? null : decoded['message']?.toString(),
        );
      } else {
        AppLogger.error('POST failed — HTTP ${response.statusCode}',
            tag: 'API');
        // The backend returns a JSON body with a human-readable
        // `message` on 400/401/403/404/409/429 too. Surface it instead
        // of a bare status code, otherwise a "you are not logged in" or
        // "too many attempts" reads to the user as a generic failure.
        final decoded = _decode(response.body, url);
        return ApiResponse(
          success: false,
          data: decoded,
          error: decoded?['message']?.toString() ??
              'Server error: ${response.statusCode}',
          statusCode: response.statusCode,
          durationMs: ms,
        );
      }
    } catch (e, stack) {
      stopwatch.stop();
      AppLogger.network('POST', url, exception: e);
      AppLogger.error('POST exception', exception: e, stack: stack, tag: 'API');
      return ApiResponse(
        success: false,
        error: e.toString(),
        durationMs: stopwatch.elapsedMilliseconds,
      );
    }
  }

  static const _tokenIssuers = {
    AppConstants.loginEndpoint,
    AppConstants.registerEndpoint,
    AppConstants.forgotPasswordResetEndpoint,
  };

  // ── Domain-specific helpers ──────────────────────────────────

  /// Cache-busting token — appended as `?_t=<ms>` to every helper GET
  /// that returns user-mutable data. The PHP backend sends
  /// `Cache-Control: max-age=300` for these endpoints, which would
  /// otherwise let the network layer return a 5-minute-stale response
  /// after a toggle/add/delete (the admin would update a category but
  /// the dashboard would keep showing the old `is_active` value).
  /// A unique URL forces a fresh round-trip every call.
  Map<String, String> _cacheBust() => {
        '_t': DateTime.now().millisecondsSinceEpoch.toString(),
      };

  Future<ApiResponse<Map<String, dynamic>>> fetchCategories() =>
      get(AppConstants.categoriesEndpoint, queryParams: _cacheBust());

  Future<ApiResponse<Map<String, dynamic>>> fetchSlideshow() =>
      get(AppConstants.slideshowEndpoint, queryParams: _cacheBust());

  Future<ApiResponse<Map<String, dynamic>>> fetchSubcategories() =>
      get(AppConstants.subcategoriesEndpoint, queryParams: _cacheBust());

  /// One page of work records. `fetch_full_details.php` applies the
  /// `sub_category_id` / `city` filters server-side and caps `limit` at
  /// [AppConstants.maxPageSize] (50) — asking for more still returns 50.
  /// Callers page through by incrementing [page] until a response comes
  /// back with fewer than [limit] rows (see WorkDetailsPage).
  Future<ApiResponse<Map<String, dynamic>>> fetchWorkDetails({
    String? subcategoryId,
    String? city,
    String lang = 'ku',
    int page = 1,
    int limit = AppConstants.maxPageSize,
  }) {
    final params = <String, String>{
      'page': page.toString(),
      'limit': limit.toString(),
      'lang': lang,
    };
    if (subcategoryId?.isNotEmpty == true)
      params['sub_category_id'] = subcategoryId!;
    if (city?.isNotEmpty == true && city != 'هەموو شەهرەکان')
      params['city'] = city!;
    return get(AppConstants.fullDetailsEndpoint, queryParams: params);
  }

  Future<ApiResponse<Map<String, dynamic>>> fetchDetailById(String id) =>
      get(AppConstants.detailByIdEndpoint, queryParams: {'detail_id': id});

  Future<ApiResponse<Map<String, dynamic>>> fetchRelatedDetails(
          String subcategoryId) =>
      get(AppConstants.relatedDetailsEndpoint,
          queryParams: {'sub_category_id': subcategoryId});

  Future<ApiResponse<Map<String, dynamic>>> incrementViewCount(String id) =>
      post(AppConstants.incrementViewEndpoint, fields: {'detail_id': id});

  /// Log in and store the session token.
  ///
  /// Everything the app is allowed to do afterwards is decided by the
  /// server from this token. The `role` in the response is for showing
  /// or hiding UI only — it grants nothing on its own, because the
  /// backend re-reads the role from the database on every request.
  Future<ApiResponse<Map<String, dynamic>>> login(
      String phone, String password) async {
    final r = await post(AppConstants.loginEndpoint,
        jsonBody: {'input': phone, 'password': password});

    final token = r.data?['token']?.toString();
    if (r.success && token != null && token.isNotEmpty) {
      await Session.instance.save(token);
    }
    return r;
  }

  /// Register, and store the token the server issues so the user is
  /// signed in immediately without a second round trip.
  Future<ApiResponse<Map<String, dynamic>>> register({
    required String fullName,
    required String phone,
    required String password,
    required String city,
    required int typeOfWorkId,
  }) async {
    final r = await post(AppConstants.registerEndpoint, jsonBody: {
      'full_name': fullName,
      'phone_number': phone,
      'password': password,
      'city': city,
      'type_of_work_id': typeOfWorkId,
    });

    final token = r.data?['token']?.toString();
    if (r.success && token != null && token.isNotEmpty) {
      await Session.instance.save(token);
    }
    return r;
  }

  /// Revoke the token server-side, then forget it locally. The local
  /// clear happens either way — a user tapping "log out" must end up
  /// logged out even if the network call fails.
  Future<void> logout() async {
    try {
      await post('${AppConstants.baseUrl}/logout.php');
    } catch (_) {
      // ignored on purpose
    }
    await Session.instance.clear();
  }

  /// Step 3 of the password reset. On success the server issues a
  /// fresh token, so the user lands logged in.
  Future<ApiResponse<Map<String, dynamic>>> resetPassword({
    required String token,
    required String newPassword,
  }) async {
    final r = await post(AppConstants.forgotPasswordResetEndpoint, jsonBody: {
      'token': token,
      'new_password': newPassword,
    });

    final issued = r.data?['token']?.toString();
    if (r.success && issued != null && issued.isNotEmpty) {
      await Session.instance.save(issued);
    }
    return r;
  }

  Future<ApiResponse<Map<String, dynamic>>> submitFeedback(
          String name, String phone, String message) =>
      post(AppConstants.feedbackEndpoint,
          jsonBody: {'name': name, 'phone_number': phone, 'message': message});

  /// Delete the signed-in user's own account. The phone number is no
  /// longer sent — the server deletes whoever the token belongs to, so
  /// this cannot be aimed at somebody else's account.
  Future<ApiResponse<Map<String, dynamic>>> deleteAccount() async {
    final r = await post(AppConstants.deleteAccountEndpoint);
    if (r.success) await Session.instance.clear();
    return r;
  }

  // ── Private helpers ──────────────────────────────────────────

  /// Headers for every request. When a session token is present it is
  /// sent as a bearer token — this is how the backend knows who the
  /// caller is and whether they are an admin. Nothing else in the
  /// request establishes identity any more; sending `user_id` or
  /// `role` in a body is ignored server-side.
  Map<String, String> _headers() {
    final headers = <String, String>{
      'Accept': 'application/json',
      'Accept-Language': 'ku,ar;q=0.9',
    };
    final token = Session.instance.token;
    if (token != null && token.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    return headers;
  }

  /// Headers for a multipart upload. Same token, no Content-Type —
  /// http sets the multipart boundary itself.
  Map<String, String> authHeaders() => _headers();

  /// True when the server rejected the call for want of a valid
  /// session. Callers should send the user back to the login screen.
  static bool isAuthFailure(ApiResponse<dynamic> r) =>
      r.statusCode == 401 || r.statusCode == 403;

  Map<String, dynamic>? _decode(String body, String url) {
    try {
      // Most endpoints return a JSON object
      final decoded = json.decode(body);
      if (decoded is Map<String, dynamic>) return decoded;
      // Some endpoints (e.g. get_users2.php) return a bare JSON array
      // instead of `{status, data}`. Wrap it in a synthetic envelope
      // so callers can use the standard `r.data!['data']` pattern and
      // `_bodyOk` treats it as successful.
      if (decoded is List) {
        return {'status': 'success', 'data': decoded};
      }
      AppLogger.error('Unexpected JSON type from $url: ${decoded.runtimeType}',
          tag: 'API');
      return null;
    } catch (e) {
      AppLogger.error('JSON decode failed for $url', exception: e, tag: 'API');
      AppLogger.network('DECODE', url, body: body);
      return null;
    }
  }
}
