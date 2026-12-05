import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:http/io_client.dart';

import 'models.dart';

class DsmException implements Exception {
  final int code;
  final String message;
  final String? api;
  const DsmException(this.code, this.message, {this.api});

  bool get needOtp => code == 403 || code == 404 || code == 406;
  bool get isOtpRejected => code == 404;
  bool get isAuthError => code == 400 || code == 401 || code == 402 || code == 407 || code == 408 || code == 409 || code == 410;

  @override
  String toString() => message;
}

/// 群晖 WebAPI 的底层 HTTP 客户端。
/// 兼容 DSM 6.x / 7.x，支持自签名 HTTPS 与 2FA。
class DsmClient {
  final DsmServer server;
  final http.Client _http;
  String sid;
  String cookie;
  String synoToken;
  /// DSM 返回的 device id（did）；带上它可以在下次登录时跳过两步验证。
  String deviceId;
  void Function()? onAuthExpired;
  Map<String, int> _maxVersions = const {};

  DsmClient({required this.server, this.sid = '', this.cookie = '', this.synoToken = '', this.deviceId = ''})
      : _http = _buildClient(server);

  static http.Client _buildClient(DsmServer server) {
    if (!server.https || !server.trustSelfSigned) {
      return http.Client();
    }
    return IOClient(trustAllHttpClient());
  }

  /// 供其它服务（例如 Immich、图标加载）复用的宽松 HTTPS 客户端。
  static HttpClient trustAllHttpClient() {
    return HttpClient()
      ..badCertificateCallback = ((X509Certificate cert, String host, int port) => true)
      ..connectionTimeout = const Duration(seconds: 8);
  }

  Uri get _webapi => Uri.parse('${server.baseUrl}/webapi/');

  String get baseUrl => server.baseUrl;
  String get sessionId => sid;

  /// 给 Image.network 使用的请求头（部分 DSM 图片接口需要会话 Cookie）。
  Map<String, String> get imageHeaders => {
        if (cookie.isNotEmpty) 'Cookie': cookie,
        'Referer': server.baseUrl,
      };

  Uri rawUri(String script, Map<String, String> params) =>
      _webapi.replace(path: '${_webapi.path}$script', queryParameters: params);

  /// 测量一次轻量 API 的往返时间。
  Future<int> ping() async {
    final stopwatch = Stopwatch()..start();
    await getRaw('query.cgi', {
      'api': 'SYNO.API.Info',
      'version': '1',
      'method': 'query',
      'query': 'SYNO.API.Auth',
    });
    stopwatch.stop();
    return stopwatch.elapsedMilliseconds;
  }

  Map<String, String> get _headers => {
        'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
        'Origin': server.baseUrl,
        'Referer': server.baseUrl,
        if (cookie.isNotEmpty) 'Cookie': cookie,
        if (synoToken.isNotEmpty) 'X-SYNO-TOKEN': synoToken,
      };

  bool get connected => sid.isNotEmpty;

  /// 登录 DSM。
  ///
  /// - [otpCode]：两步验证的 6 位动态码；403/404/406 时需要填写。
  /// - [rememberDevice]：勾选后向 DSM 申请 device token，本次成功返回的 did
  ///   可在后续登录时跳过动态码。
  /// - [deviceId]：之前保存的 did，配合 [deviceName] 用于免验证登录。
  Future<void> login({
    required String account,
    required String password,
    String otpCode = '',
    bool rememberDevice = false,
    String deviceId = '',
    String deviceName = '群晖助手',
  }) async {
    final params = <String, String>{
      'account': account,
      'passwd': password,
      'version': '6',
      'api': 'SYNO.API.Auth',
      'method': 'login',
      'session': 'webui',
      'format': 'sid',
      'enable_syno_token': 'yes',
      'enable_device_token': rememberDevice ? 'yes' : 'no',
    };
    // 重新输入动态码时，重建信任关系，避免旧的 did 干扰。
    if (otpCode.isNotEmpty) params['otp_code'] = otpCode;
    if (deviceId.isNotEmpty && otpCode.isEmpty) {
      params['device_id'] = deviceId;
      params['device_name'] = deviceName;
    } else if (rememberDevice) {
      params['device_name'] = deviceName;
    }
    final data = await _raw('auth.cgi', params);
    final result = (data['data'] as Map?)?.cast<String, dynamic>() ?? const {};
    sid = (result['sid'] ?? '').toString();
    synoToken = (result['synotoken'] ?? result['syno_token'] ?? '').toString();
    final did = (result['did'] ?? '').toString();
    if (did.isNotEmpty) this.deviceId = did;
    if (sid.isEmpty) {
      throw const DsmException(500, '登录失败：未获取到会话，请检查地址与端口');
    }
  }

  Future<void> logout() async {
    if (sid.isEmpty) return;
    try {
      await _raw('auth.cgi', {
        'api': 'SYNO.API.Auth',
        'version': '4',
        'method': 'logout',
        'session': 'webui',
        '_sid': sid,
      });
    } catch (_) {}
    sid = '';
  }

  /// 查询设备支持的各 API 最大版本，保证 DSM 6 / 7 都能用。
  Future<void> loadApiInfo() async {
    try {
      final data = await getRaw('query.cgi', {
        'api': 'SYNO.API.Info',
        'version': '1',
        'method': 'query',
        'query': 'all',
        'format': 'json',
      });
      final map = (data['data'] as Map?)?.cast<String, dynamic>() ?? const {};
      final versions = <String, int>{};
      map.forEach((key, value) {
        if (value is Map && value['maxVersion'] is num) {
          versions[key] = (value['maxVersion'] as num).toInt();
        }
      });
      if (versions.isNotEmpty) _maxVersions = versions;
    } catch (_) {
      // query.cgi 在部分老版本不可用，忽略即可。
    }
  }

  int versionFor(String api, int preferred) {
    final max = _maxVersions[api];
    if (max == null) return preferred;
    return preferred > max ? max : preferred;
  }

  /// 调用 entry.cgi，返回 data 对象（Map / List / null）。
  Future<dynamic> call({
    required String api,
    required String method,
    int version = 1,
    Map<String, Object?> params = const {},
    String script = 'entry.cgi',
    bool useApiVersion = true,
  }) async {
    final query = <String, String>{
      'api': api,
      'method': method,
      'version': '${useApiVersion ? versionFor(api, version) : version}',
      if (sid.isNotEmpty) '_sid': sid,
    };
    for (final entry in params.entries) {
      final value = entry.value;
      if (value == null) continue;
      query[entry.key] = _encodeParam(value);
    }
    final data = await _raw(script, query);
    return data['data'];
  }

  Future<Map<String, dynamic>> callMap({
    required String api,
    required String method,
    int version = 1,
    Map<String, Object?> params = const {},
    bool useApiVersion = true,
  }) async {
    final data = await call(api: api, method: method, version: version, params: params, useApiVersion: useApiVersion);
    if (data is Map) return data.cast<String, dynamic>();
    return <String, dynamic>{};
  }

  /// POST 版本的 callMap，安装/卸载套件等写操作使用。
  Future<Map<String, dynamic>> callPostMap({
    required String api,
    required String method,
    int version = 1,
    Map<String, Object?> params = const {},
  }) async {
    final body = <String, String>{
      'api': api,
      'method': method,
      'version': '${versionFor(api, version)}',
      if (sid.isNotEmpty) '_sid': sid,
    };
    for (final entry in params.entries) {
      final value = entry.value;
      if (value == null) continue;
      body[entry.key] = _encodeParam(value);
    }
    final data = await _raw('entry.cgi', body, post: true);
    final payload = data['data'];
    if (payload is Map) return payload.cast<String, dynamic>();
    return <String, dynamic>{};
  }

  Future<List<dynamic>> callList({
    required String api,
    required String method,
    int version = 1,
    Map<String, Object?> params = const {},
  }) async {
    final data = await call(api: api, method: method, version: version, params: params);
    if (data is List) return data;
    return const [];
  }

  /// 表单 POST 到 entry.cgi（上传文件等场景由调用方自行构造）。
  Future<dynamic> postRaw(String script, Map<String, String> body) async {
    final data = await _raw(script, body, post: true);
    return data['data'];
  }

  /// 上传本地文件到指定目录。
  Future<void> uploadFile(String localPath, String destDir) async {
    final file = File(localPath);
    if (!await file.exists()) {
      throw const DsmException(-5, '本地文件不存在');
    }
    await uploadStream(
      filename: localPath.split(Platform.pathSeparator).last,
      stream: file.openRead(),
      length: await file.length(),
      destDir: destDir,
    );
  }

  /// 以流的方式上传（兼容 Android 内容 URI）。
  /// 使用 Dio 构造 multipart：DSM 的解析器要求 Content-Disposition 在 Content-Type 之前。
  Future<void> uploadStream({
    required String filename,
    required Stream<List<int>> stream,
    required int length,
    required String destDir,
    void Function(int sent, int total)? onProgress,
  }) async {
    final safeName = filename.replaceAll('+', '_').replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    final ext = safeName.split('.').last.toLowerCase();
    final mediaType = switch (ext) {
      'jpg' || 'jpeg' => 'image/jpeg',
      'png' => 'image/png',
      'gif' => 'image/gif',
      'webp' => 'image/webp',
      'heic' || 'heif' => 'image/heic',
      'pdf' => 'application/pdf',
      'mp4' => 'video/mp4',
      _ => 'application/octet-stream',
    };

    final dio = Dio(BaseOptions(
      baseUrl: server.baseUrl,
      responseType: ResponseType.plain,
      validateStatus: (_) => true,
      connectTimeout: const Duration(seconds: 25),
      receiveTimeout: const Duration(minutes: 30),
      sendTimeout: const Duration(minutes: 30),
    ));
    (dio.httpClientAdapter as IOHttpClientAdapter).createHttpClient = () {
      final httpClient = HttpClient();
      httpClient.badCertificateCallback = (_, __, ___) => true;
      return httpClient;
    };

    final form = FormData();
    form.fields.add(MapEntry('path', destDir));
    form.fields.add(const MapEntry('create_parents', 'false'));
    form.fields.add(const MapEntry('overwrite', 'overwrite'));
    form.files.add(MapEntry(
      'filepart',
      MultipartFile.fromStream(
        () => stream,
        length,
        filename: safeName,
        contentType: DioMediaType.parse(mediaType),
      ),
    ));

    final headers = <String, dynamic>{
      if (cookie.isNotEmpty) 'Cookie': cookie,
      if (synoToken.isNotEmpty) 'X-SYNO-TOKEN': synoToken,
    };

    final response = await dio.post(
      '/webapi/entry.cgi',
      queryParameters: {
        'api': 'SYNO.FileStation.Upload',
        'version': '3',
        'method': 'upload',
        if (sid.isNotEmpty) '_sid': sid,
      },
      data: form,
      options: Options(headers: headers),
      onSendProgress: (sent, total) {
        onProgress?.call(sent, total > 0 ? total : length);
      },
    );

    final text = '${response.data ?? ''}';
    dynamic json;
    try {
      json = jsonDecode(text.replaceFirst('\uFEFF', ''));
    } catch (_) {
      throw DsmException(response.statusCode ?? -1, '上传失败：服务器返回非 JSON（HTTP ${response.statusCode}）');
    }
    if (json is! Map || json['success'] != true) {
      final code = ((json is Map ? json['error'] : null) as Map?)?['code'];
      final numeric = (code as num?)?.toInt() ?? -5;
      final message = switch (numeric) {
        401 => '上传失败（401）：HTTP ${response.statusCode}，目标目录不可写或参数被拒绝；token=${synoToken.length}, sid=${sid.length}',
        402 => '上传失败：文件名无效或目标已存在（402）',
        403 => '上传失败：目标目录不存在或无法创建（403）',
        _ => '上传失败（${code ?? '未知错误'}）',
      };
      throw DsmException(numeric, message);
    }
    _captureCookiesFromHeaders(response.headers);
  }

  void _captureCookiesFromHeaders(Headers headers) {
    final raw = headers.value('set-cookie');
    if (raw == null || raw.isEmpty) return;
    final found = <String, String>{};
    for (final name in ['did', 'id']) {
      final match = RegExp('(?:^|[;,\\s])$name=([^;,\\s]+)').firstMatch(raw);
      final value = match?.group(1);
      if (value != null && value.isNotEmpty) found[name] = value;
    }
    final parts = cookie.isEmpty ? <String>[] : cookie.split('; ');
    found.forEach((name, value) {
      parts.removeWhere((e) => e.startsWith('$name='));
      parts.add('$name=$value');
    });
    cookie = parts.join('; ');
  }
  Uri downloadUri(String path, {bool open = false}) {
    return _webapi.replace(path: '${_webapi.path}entry.cgi', queryParameters: {
      'api': 'SYNO.FileStation.Download',
      'method': 'download',
      'version': '2',
      'path': jsonEncode([path]),
      'mode': open ? 'open' : 'download',
      if (sid.isNotEmpty) '_sid': sid,
      if (synoToken.isNotEmpty) 'SynoToken': synoToken,
    });
  }

  Uri thumbnailUri(String path, {String size = 'small'}) {
    return _webapi.replace(path: '${_webapi.path}entry.cgi', queryParameters: {
      'api': 'SYNO.FileStation.Thumb',
      'method': 'get',
      'version': '2',
      'path': jsonEncode([path]),
      'size': size,
      if (sid.isNotEmpty) '_sid': sid,
      if (synoToken.isNotEmpty) 'SynoToken': synoToken,
    });
  }

  Future<Map<String, dynamic>> getRaw(String script, Map<String, String> query) async {
    return _raw(script, query, post: false);
  }

  Future<Map<String, dynamic>> _raw(
    String script,
    Map<String, String> params, {
    bool post = true,
  }) async {
    final uri = _webapi.replace(path: '${_webapi.path}$script');
    http.Response response;
    try {
      if (post) {
        response = await _http
            .post(uri, headers: {..._headers, 'Content-Type': 'application/x-www-form-urlencoded'}, body: params)
            .timeout(const Duration(seconds: 25));
      } else {
        response = await _http.get(uri.replace(queryParameters: params), headers: _headers).timeout(const Duration(seconds: 25));
      }
    } on TimeoutException {
      throw const DsmException(-1, '连接超时，请确认设备已开机且与手机在同一网络');
    } on HandshakeException catch (e) {
      throw DsmException(-2, 'HTTPS 证书校验失败：${e.message}');
    } on SocketException catch (e) {
      throw DsmException(-3, '无法连接到设备：${e.osError?.message ?? e.message}');
    } on http.ClientException catch (e) {
      throw DsmException(-3, '网络请求失败：${e.message}');
    }

    _captureCookies(response);

    if (response.statusCode >= 400) {
      throw DsmException(response.statusCode, '服务器返回 HTTP ${response.statusCode}');
    }

    dynamic decoded;
    try {
      final text = utf8.decode(response.bodyBytes);
      decoded = jsonDecode(text.replaceFirst('\uFEFF', ''));
    } catch (_) {
      throw const DsmException(-4, '返回内容不是合法的 JSON，请检查地址是否指向群晖 DSM');
    }
    if (decoded is! Map) {
      throw const DsmException(-4, '服务器返回格式异常');
    }
    final json = decoded.cast<String, dynamic>();
    if (json['success'] == true) return json;
    final error = (json['error'] as Map?)?.cast<String, dynamic>() ?? const {};
    final code = (error['code'] as num?)?.toInt() ?? -1;
    if (code == 106 && params['api'] != 'SYNO.API.Auth') {
      onAuthExpired?.call();
    }
    throw DsmException(code, _errorMessage(code), api: params['api']);
  }

  void _captureCookies(http.Response response) {
    final raw = response.headers['set-cookie'];
    if (raw == null || raw.isEmpty) return;
    final found = <String, String>{};
    for (final name in ['did', 'id']) {
      final match = RegExp('(?:^|[;,\\s])$name=([^;,\\s]+)').firstMatch(raw);
      final value = match?.group(1);
      if (value != null && value.isNotEmpty) found[name] = value;
    }
    if (found.isEmpty) return;
    final parts = cookie.isEmpty ? <String>[] : cookie.split('; ');
    found.forEach((name, value) {
      parts.removeWhere((e) => e.startsWith('$name='));
      parts.add('$name=$value');
    });
    cookie = parts.join('; ');
  }

  static String _encodeParam(Object value) {
    if (value is bool) return value ? 'true' : 'false';
    if (value is List || value is Map) return jsonEncode(value);
    return value.toString();
  }

  static String _errorMessage(int code) {
    switch (code) {
      case 100:
        return '操作失败（100）';
      case 101:
        return '参数错误（101）';
      case 102:
        return '接口不存在或该设备不支持此功能';
      case 103:
        return '该功能需要登录后使用，请重新登录';
      case 104:
        return '版本不匹配，请重新登录后再试';
      case 105:
        return '没有权限（105）';
      case 106:
        return '登录会话已失效，请重新登录';
      case 107:
        return '连接超时或网络不稳定';
      case 108:
        return '会话已被锁定';
      case 109:
        return '文件不存在或无法访问';
      case 110:
        return '磁盘空间不足';
      case 400:
        return '账号或密码错误';
      case 401:
        return '账号已被停用';
      case 402:
        return '账号没有访问权限';
      case 403:
        return '需要两步验证动态码';
      case 404:
        return '两步验证动态码错误，请重新输入';
      case 406:
        return '该账号强制启用两步验证，请输入动态码';
      case 407:
        return 'IP 已被封禁，请稍后再试';
      case 408:
        return '账号密码已过期，需在 DSM 中修改';
      case 409:
        return '密码错误次数过多，请稍后再试';
      case 410:
        return '密码已过期，需在 DSM 中修改';
      case 500:
        return '未知错误（500）';
      default:
        return '请求失败（$code）';
    }
  }
}
