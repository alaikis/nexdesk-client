import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:http/http.dart' as http;
import '../../config/app_config.dart';
import '../../core/storage_service.dart';
import '../../core/secure_storage_service.dart';
import '../../core/log_service.dart';
import 'package:path/path.dart' as path;

class ApiException implements Exception {
  final int statusCode;
  final String message;
  ApiException(this.statusCode, this.message);
  @override
  String toString() => 'ApiException($statusCode): $message';
}

class ApiClient {
  static final ApiClient _instance = ApiClient._internal();
  factory ApiClient() => _instance;
  ApiClient._internal();

  http.Client? _client;

  ApiClient.test(this._client);

  String? _token;
  String? _refreshToken;

  String? get token => _token;
  String? get refreshToken => _refreshToken;

  Future<void> init() async {
    _token = await SecureStorageService.getString('jwt_token');
    _refreshToken = await SecureStorageService.getString('jwt_refresh_token');
  }

  Future<void> _saveAuth(String? token, String? refresh) async {
    _token = token;
    _refreshToken = refresh;
    if (token != null) {
      await SecureStorageService.setString('jwt_token', token);
    } else {
      await SecureStorageService.delete('jwt_token');
    }
    if (refresh != null) {
      await SecureStorageService.setString('jwt_refresh_token', refresh);
    } else {
      await SecureStorageService.delete('jwt_refresh_token');
    }
  }

  Future<void> saveSsoToken(String token, String? refresh) async {
    await _saveAuth(token, refresh);
  }

  Future<bool> _tryRefreshToken() async {
    if (_refreshToken == null) return false;
    try {
      final res = await _request('POST', '/auth/refresh', body: {'refresh_token': _refreshToken});
      final newToken = res['token'] as String?;
      final newRefresh = res['refresh_token'] as String? ?? _refreshToken;
      if (newToken != null) {
        await _saveAuth(newToken, newRefresh);
        return true;
      }
    } catch (_) {}
    return false;
  }

  Future<Map<String, dynamic>> get(String path) async {
    return _request('GET', path);
  }

  Future<Map<String, dynamic>> post(String path, Map<String, dynamic> body) async {
    return _request('POST', path, body: body);
  }

  Future<Map<String, dynamic>> patch(String path, Map<String, dynamic> body) async {
    return _request('PATCH', path, body: body);
  }

  Future<Map<String, dynamic>> delete(String path) async {
    return _request('DELETE', path);
  }

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, dynamic>? body,
    int retries = 2,
  }) async {
    final uri = Uri.parse('${AppConfig.apiBaseUrl}$path');
    final headers = <String, String>{'Content-Type': 'application/json'};
    if (_token != null) {
      headers['Authorization'] = 'Bearer $_token';
    }
    if (_refreshToken != null) {
      headers['X-Refresh-Token'] = _refreshToken!;
    }

    Future<http.Response> sendRequest(http.Client client) async {
      switch (method) {
        case 'GET':
          return client.get(uri, headers: headers).timeout(const Duration(seconds: 15));
        case 'POST':
          return client.post(uri, headers: headers, body: _encode(body)).timeout(const Duration(seconds: 15));
        case 'PATCH':
          return client.patch(uri, headers: headers, body: _encode(body)).timeout(const Duration(seconds: 15));
        case 'DELETE':
          return client.delete(uri, headers: headers).timeout(const Duration(seconds: 15));
        default:
          throw ArgumentError('Unsupported method: $method');
      }
    }

    late http.Response response;
    final client = _client ?? http.Client();
    try {
      response = await sendRequest(client);
    } on Exception catch (_) {
      if (retries > 0) {
        await Future.delayed(const Duration(seconds: 1));
        return _request(method, path, body: body, retries: retries - 1);
      }
      rethrow;
    }

    if (response.statusCode >= 200 && response.statusCode < 300) {
      final refreshed = response.headers['x-access-token'];
      if (refreshed != null && refreshed.isNotEmpty) {
        _token = refreshed;
        await SecureStorageService.setString('jwt_token', refreshed);
      }
      LogService().debug('HTTP $method $path -> ${response.statusCode}');
      if (response.body.isEmpty) return {};
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    if (response.statusCode == 401 && _refreshToken != null && path != '/auth/refresh') {
      if (await _tryRefreshToken()) {
        final uri = Uri.parse('${AppConfig.apiBaseUrl}$path');
        final newHeaders = <String, String>{'Content-Type': 'application/json'};
        if (_token != null) newHeaders['Authorization'] = 'Bearer $_token';
        if (_refreshToken != null) newHeaders['X-Refresh-Token'] = _refreshToken!;
        final client2 = _client ?? http.Client();
        http.Response retryResponse;
        switch (method) {
          case 'GET':
            retryResponse = await client2.get(uri, headers: newHeaders).timeout(const Duration(seconds: 15));
            break;
          case 'POST':
            retryResponse = await client2.post(uri, headers: newHeaders, body: _encode(body)).timeout(const Duration(seconds: 15));
            break;
          case 'PATCH':
            retryResponse = await client2.patch(uri, headers: newHeaders, body: _encode(body)).timeout(const Duration(seconds: 15));
            break;
          case 'DELETE':
            retryResponse = await client2.delete(uri, headers: newHeaders).timeout(const Duration(seconds: 15));
            break;
          default:
            throw ArgumentError('Unsupported method: $method');
        }
        if (retryResponse.statusCode >= 200 && retryResponse.statusCode < 300) {
          if (retryResponse.body.isEmpty) return {};
          return jsonDecode(retryResponse.body) as Map<String, dynamic>;
        }
      }
      await _saveAuth(null, null);
    }
    LogService().warning('HTTP $method $path -> ${response.statusCode}: ${response.body}');
    String? msg;
    try {
      final map = jsonDecode(response.body) as Map<String, dynamic>;
      msg = map['message'] as String? ?? map['error'] as String?;
    } catch (_) {}
    throw ApiException(response.statusCode, msg ?? 'Request failed');
  }

  String? _encode(Map<String, dynamic>? body) {
    if (body == null) return null;
    return jsonEncode(body);
  }

  Future<Map<String, dynamic>> register({
    required String email,
    required String password,
    required String name,
  }) async {
    final res = await post('/auth/register', {
      'email': email,
      'password': password,
      'name': name,
    });
    final token = res['token'] as String?;
    final refresh = res['refresh_token'] as String?;
    if (token != null) {
      await _saveAuth(token, refresh);
    }
    return res;
  }

  /// Desktop SSO 登录：通过 nex 服务端获取 auth URL，打开系统浏览器。
///
/// 现网 CDN 按「路径」缓存 GET 响应且不支持 POST（504），因此 GET 路径后追加
/// 随机段（/sso/desktop/init/{rand}），使每次请求路径唯一，CDN 无法复用旧响应。
  Future<Map<String, dynamic>> ssoDesktopInit() async {
    final rand = _randNonce();
    return get('/sso/desktop/init/$rand');
  }

  /// Desktop SSO 轮询：把 session_id 放在唯一路径段，避开 CDN 路径缓存。
  ///
  /// 每次轮询都追加随机 nonce（`/sso/desktop/poll/<sid>/<rand>`），否则 CDN 会按
  /// 路径缓存首个 `{status:pending}` 响应，导致登录完成后客户端仍永远拿到 pending。
  /// 服务端会取最后一段前的部分作为 session_id。
  Future<Map<String, dynamic>> ssoDesktopPoll(String sessionId) async {
    final rand = _randNonce();
    return get('/sso/desktop/poll/$sessionId/$rand');
  }

  /// 生成短随机串，用于给 GET 路径追加唯一段（CDN 按路径缓存的规避）。
  static String _randNonce() {
    final r = Random.secure();
    final bytes = List<int>.generate(8, (_) => r.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  /// Desktop SSO 登出（调用云端清会话，并清除本地 token）
  Future<void> ssoDesktopLogout() async {
    try {
      await post('/sso/desktop/logout', {'session_id': null});
    } catch (_) {}
    await _saveAuth(null, null);
  }

  Future<Map<String, dynamic>> login({
    required String email,
    required String password,
  }) async {
    final res = await post('/auth/login', {
      'email': email,
      'password': password,
    });
    final token = res['token'] as String?;
    final refresh = res['refresh_token'] as String?;
    if (token != null) {
      await _saveAuth(token, refresh);
    }
    return res;
  }

  Future<void> logout() async {
    await _saveAuth(null, null);
  }

  Future<Map<String, dynamic>> registerDevice({
    required String name,
    required String os,
    required String pubkey,
    String? fingerprint,
    String? clientId,
    String? ip,
  }) async {
    final deviceId = await SecureStorageService.getString('device_id');
    final body = <String, dynamic>{
      'name': name,
      'os': os,
      'pubkey': pubkey,
    };
    if (deviceId != null) body['id'] = deviceId;
    if (fingerprint != null) body['fingerprint'] = fingerprint;
    if (clientId != null) body['client_id'] = clientId;
    // LAN IP：服务端存到 devices.ip，供 host 候选/局域网直连使用。
    if (ip != null && ip.isNotEmpty) body['ip'] = ip;
    return post('/devices', body);
  }

  Future<List<dynamic>> listDevices() async {
    final res = await get('/devices');
    return res['devices'] as List<dynamic>;
  }

  Future<void> heartbeat(String deviceId) async {
    await post('/devices/$deviceId/heartbeat', {});
  }

  Future<List<dynamic>> searchDevices(String query) async {
    final res = await get('/devices/search?q=${Uri.encodeQueryComponent(query)}');
    return res['devices'] as List<dynamic>;
  }

  Future<Map<String, dynamic>> getDevice(String deviceId) async {
    return get('/devices/$deviceId');
  }

  Future<Map<String, dynamic>> toggleFavorite(String deviceId) async {
    return patch('/devices/$deviceId/favorite', {});
  }

  Future<Map<String, dynamic>> updateDeviceCode(String deviceId, String code) async {
    return patch('/devices/$deviceId/code', {'code': code});
  }

  Future<Map<String, dynamic>> updateControlPassword(String deviceId, String password) async {
    return patch('/devices/$deviceId/password', {'password': password});
  }

  /// 列出当前账号下已开启无人值守的设备。
  Future<List<dynamic>> listUnattendedDevices() async {
    final res = await get('/devices/unattended');
    return (res['unattended'] as List<dynamic>?) ?? const [];
  }

  /// 为指定设备开启无人值守访问。
  Future<Map<String, dynamic>> enableUnattendedAccess({
    required String deviceId,
    bool autoStart = true,
    bool keepAlive = true,
  }) async {
    return post('/devices/unattended', {
      'device_id': int.tryParse(deviceId) ?? deviceId,
      'auto_start': autoStart,
      'keep_alive': keepAlive,
    });
  }

  /// 关闭指定设备的无人值守访问。
  Future<void> disableUnattendedAccess(String deviceId) async {
    await delete('/devices/unattended/$deviceId');
  }

  Future<List<dynamic>> getFavorites() async {
    final res = await get('/devices/favorites');
    return res['devices'] as List<dynamic>;
  }

  Future<void> updateDeviceTags(String deviceId, List<String> tags) async {
    await post('/devices/$deviceId/tags', {'tags': tags});
  }

  Future<void> renameDevice(String deviceId, String name) async {
    await patch('/devices/$deviceId', {'name': name});
  }

  Future<Map<String, dynamic>> createSession(String controlleeDeviceId) async {
    final controllerId = await StorageService.getString('device_id');
    if (controllerId == null) throw ApiException(400, 'Missing local device id');
    return post('/sessions', {
      'controller_device_id': controllerId,
      'controllee_device_id': controlleeDeviceId,
    });
  }

  Future<Map<String, dynamic>> getTurnCredential() async {
    return get('/turn/credential');
  }

  Future<Map<String, dynamic>> getRelease(String platform) async {
    final res = await get('/public/releases/latest?platform=$platform');
    return res;
  }

  Future<bool> wakeDevice(int deviceId) async {
    final res = await post('/devices/$deviceId/wol', {});
    return res['ok'] == true;
  }

  Future<Map<String, dynamic>> startRecording(String sessionId) async {
    return post('/sessions/$sessionId/recordings/start', {});
  }

  Future<Map<String, dynamic>> stopRecording(String sessionId) async {
    return post('/sessions/$sessionId/recordings/stop', {});
  }

  Future<List<dynamic>> listRecordings(String sessionId) async {
    final res = await get('/sessions/$sessionId/recordings');
    if (res['recordings'] is List) {
      return res['recordings'] as List<dynamic>;
    }
    if (res['id'] != null) {
      return [res];
    }
    return [];
  }

  Future<void> deleteRecording(int recordingId) async {
    await delete('/recordings/$recordingId');
  }

  Future<Map<String, dynamic>> setupTOTP() async {
    return post('/auth/2fa/setup', {});
  }

  Future<bool> verifyTOTP(String tempToken, String code) async {
    final res = await post('/auth/2fa/verify', {
      'temp_token': tempToken,
      'code': code,
    });
    final token = res['token'] as String?;
    final refresh = res['refresh_token'] as String?;
    if (token != null) {
      await _saveAuth(token, refresh);
    }
    return token != null;
  }

  Future<bool> enableTOTP() async {
    final res = await post('/auth/2fa/enable', {});
    return res['enabled'] == true || res['ok'] == true;
  }

  Future<bool> disableTOTP() async {
    final res = await post('/auth/2fa/disable', {});
    return res['ok'] == true;
  }

  Future<bool> is2FAEnabled() async {
    final res = await get('/auth/2fa/status');
    return res['enabled'] == true;
  }

  Future<void> cancelTransfer(int transferId) async {
    await post('/files/$transferId/cancel', {});
  }

  Future<Map<String, dynamic>> getSession(String sessionId) async {
    return get('/sessions/$sessionId');
  }

  Future<List<dynamic>> getSessionMessages(String sessionId) async {
    final res = await get('/sessions/$sessionId/messages');
    return res['messages'] as List<dynamic>;
  }

  Future<void> setSessionPassword(String sessionId, String password) async {
    await post('/sessions/$sessionId/password', {'password': password});
  }

  Future<void> setSessionPrivacy(String sessionId, bool enabled) async {
    await post('/sessions/$sessionId/privacy', {'enabled': enabled});
  }

  Future<Map<String, dynamic>> createPrintJob(String sessionId, String fileName, int fileSize, String format, String fileData) async {
    return post('/sessions/$sessionId/print', {
      'file_name': fileName,
      'file_size': fileSize,
      'format': format,
      'file_data': fileData,
    });
  }

  Future<List<dynamic>> listPrintJobs(String sessionId) async {
    final res = await get('/sessions/$sessionId/print');
    return res['jobs'] as List<dynamic>;
  }

  Future<void> cancelPrintJob(String sessionId, int jobId) async {
    await delete('/sessions/$sessionId/print/$jobId');
  }

  Future<List<dynamic>> listShares() async {
    final res = await get('/shares');
    return res['shares'] as List<dynamic>;
  }

  Future<Map<String, dynamic>> createShare(String name, String path, int deviceId, bool isPublic) async {
    return post('/shares', {
      'name': name,
      'path': path,
      'device_id': deviceId,
      'is_public': isPublic,
    });
  }

  Future<void> deleteShare(int shareId) async {
    await delete('/shares/$shareId');
  }

  Future<List<dynamic>> browseShare(int shareId, String path) async {
    final res = await get('/shares/$shareId/browse?path=${Uri.encodeQueryComponent(path)}');
    return res['files'] as List<dynamic>;
  }

  Future<String?> getShareDownloadUrl(int shareId, String path) async {
    final res = await get('/shares/$shareId/download?path=${Uri.encodeQueryComponent(path)}');
    return res['download_url'] as String?;
  }

  Future<List<dynamic>> listGroups() async {
    final res = await get('/devices/groups');
    return res['groups'] as List<dynamic>;
  }

  Future<Map<String, dynamic>> createGroup(String name) async {
    return post('/devices/groups', {'name': name});
  }

  Future<void> renameGroup(int groupId, String name) async {
    await patch('/devices/groups/$groupId', {'name': name});
  }

  Future<void> deleteGroup(int groupId) async {
    await delete('/devices/groups/$groupId');
  }

  Future<void> addDeviceToGroup(int deviceId, int groupId) async {
    await post('/devices/groups/$groupId/devices', {'device_id': deviceId});
  }

  Future<void> removeDeviceFromGroup(int deviceId) async {
    await delete('/devices/groups/0/devices/$deviceId');
  }

  Future<List<dynamic>> getGroupDevices(int groupId) async {
    final res = await get('/devices/groups/$groupId/devices');
    return res['devices'] as List<dynamic>;
  }

  Future<void> setLockPassword(String deviceId, String password) async {
    await post('/devices/$deviceId/lock', {'password': password});
  }

  Future<void> removeLockPassword(String deviceId) async {
    await delete('/devices/$deviceId/lock');
  }

  Future<void> setAllowedUsers(String deviceId, List<int> userIds) async {
    await post('/devices/$deviceId/allowed-users', {'user_ids': userIds});
  }

  Future<void> setBlockedUsers(String deviceId, List<int> userIds) async {
    await post('/devices/$deviceId/blocked-users', {'user_ids': userIds});
  }

  Future<Map<String, dynamic>> uploadFile(String sessionId, String filePath, void Function(int sent, int total)? onProgress) async {
    final file = File(filePath);
    final filename = path.basename(filePath);
    final request = http.MultipartRequest('POST', Uri.parse('${AppConfig.apiBaseUrl}/sessions/$sessionId/files'));
    if (_token != null) request.headers['Authorization'] = 'Bearer $_token';
    if (_refreshToken != null) request.headers['X-Refresh-Token'] = _refreshToken!;
    request.files.add(await http.MultipartFile.fromPath('file', file.path, filename: filename));
    final streamedResponse = await request.send().timeout(const Duration(seconds: 60));
    final response = await http.Response.fromStream(streamedResponse);
    if (response.statusCode >= 200 && response.statusCode < 300) {
      if (response.body.isEmpty) return {};
      return jsonDecode(response.body) as Map<String, dynamic>;
    }
    String? msg;
    try {
      final map = jsonDecode(response.body) as Map<String, dynamic>;
      msg = map['message'] as String? ?? map['error'] as String?;
    } catch (_) {}
    throw ApiException(response.statusCode, msg ?? 'Upload failed');
  }
}
