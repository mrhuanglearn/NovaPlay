import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../core/app_http.dart';
import '../../core/json_store.dart';

/// A "subscription" = a source bundle: a catpaw `index.js` (+ optional config) the Node runtime executes.
///
/// OBSERVED UI strings: "catpaw index.js URL", "Add a catpaw subscription on the Subscriptions page first",
/// `https://user:pass@host/index.js.md5`, `.../server.cjs.md5` (integrity files fetched next to the script),
/// routes `/subscriptions`, `/subscriptions/add`, `/subscriptions/edit/:subKey`, per-subscription lock,
/// manual update check, `subscription_profiles.json`, "useSubscriptionDanmu", cloud catpaw service URL.
/// INFERRED: field names below.
class Subscription {
  const Subscription({
    required this.key,
    required this.name,
    this.indexJsUrl,
    this.configUrl,
    this.cloudUrl,
    this.local = false,
    this.locked = false,
    this.autoUpdate = false,
    this.danmuToken,
    this.installedMd5,
    this.updatedAt,
  });

  factory Subscription.fromJson(Map<String, dynamic> j) => Subscription(
        key: j['key'] as String,
        name: j['name'] as String? ?? j['key'] as String,
        indexJsUrl: j['indexJsUrl'] as String?,
        configUrl: j['configUrl'] as String?,
        cloudUrl: j['cloudUrl'] as String?,
        local: j['local'] as bool? ?? false,
        locked: j['locked'] as bool? ?? false,
        autoUpdate: j['autoUpdate'] as bool? ?? false,
        danmuToken: j['danmuToken'] as String?,
        installedMd5: j['installedMd5'] as String?,
        updatedAt: (j['updatedAt'] as num?)?.toInt(),
      );

  final String key;
  final String name;
  final String? indexJsUrl;
  final String? configUrl;

  /// Direct `http://ip:9321[/TOKEN]` of a remotely hosted catpaw service (no local runtime needed).
  final String? cloudUrl;

  /// Installed from a local zip (OBSERVED 本地 / "选择本地 zip 压缩包作为订阅源，需同时包含 index.js 与 index.config.js").
  final bool local;

  /// OBSERVED 上锁: hidden from 订阅管理 (and covering the home page while active) until the lock password is verified.
  final bool locked;

  /// OBSERVED 自动更新 "随启动自动同步最新内容", off by default: when on, a newer script is downloaded on activation.
  final bool autoUpdate;
  final String? danmuToken;
  final String? installedMd5;

  /// When the script was last downloaded (epoch ms), shown as 上次更新.
  final int? updatedAt;

  Subscription copyWith({
    String? name,
    String? indexJsUrl,
    String? cloudUrl,
    bool? locked,
    bool? autoUpdate,
    String? installedMd5,
    String? danmuToken,
    int? updatedAt,
  }) =>
      Subscription(
        key: key,
        name: name ?? this.name,
        indexJsUrl: indexJsUrl ?? this.indexJsUrl,
        configUrl: configUrl,
        cloudUrl: cloudUrl ?? this.cloudUrl,
        local: local,
        locked: locked ?? this.locked,
        autoUpdate: autoUpdate ?? this.autoUpdate,
        danmuToken: danmuToken ?? this.danmuToken,
        installedMd5: installedMd5 ?? this.installedMd5,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  Map<String, dynamic> toJson() => {
        'key': key,
        'name': name,
        if (indexJsUrl != null) 'indexJsUrl': indexJsUrl,
        if (configUrl != null) 'configUrl': configUrl,
        if (cloudUrl != null) 'cloudUrl': cloudUrl,
        if (local) 'local': true,
        'locked': locked,
        if (autoUpdate) 'autoUpdate': true,
        if (danmuToken != null) 'danmuToken': danmuToken,
        if (installedMd5 != null) 'installedMd5': installedMd5,
        if (updatedAt != null) 'updatedAt': updatedAt,
      };
}

class SubscriptionRepository {
  SubscriptionRepository({JsonStore? store}) : _store = store ?? JsonStore('subscriptions.json');
  final JsonStore _store;

  Future<List<Subscription>> all() async {
    final raw = await _store.read<List<dynamic>>(const []);
    return raw.whereType<Map>().map((e) => Subscription.fromJson(e.cast<String, dynamic>())).toList();
  }

  Future<void> save(List<Subscription> subs) => _store.write(subs.map((s) => s.toJson()).toList());

  Future<void> upsert(Subscription sub) async {
    final list = await all();
    final i = list.indexWhere((s) => s.key == sub.key);
    if (i >= 0) {
      list[i] = sub;
    } else {
      list.add(sub);
    }
    await save(list);
  }

  Future<void> remove(String key) async => save((await all()).where((s) => s.key != key).toList());
}

/// OBSERVED: a blank name becomes "catpaw" (the name field's hint is 留空将自动从地址生成).
const defaultSubscriptionName = 'catpaw';

/// OBSERVED "该 URL 的订阅已存在".
class DuplicateSubscriptionException implements Exception {
  const DuplicateSubscriptionException();
  @override
  String toString() => 'a subscription with this URL already exists';
}

/// Adding, refreshing and replacing subscriptions. A network or local subscription is installed before it is saved, as
/// in the original (its 安装 button downloads first and only then shows 已添加), so a bad URL never lands in the list.
class SubscriptionService {
  SubscriptionService({required this.repository, required this.installer, DateTime Function()? now})
      : _now = now ?? DateTime.now;
  final SubscriptionRepository repository;
  final SubscriptionInstaller installer;
  final DateTime Function() _now;

  static int _seq = 0;
  String _newKey() => '${_now().microsecondsSinceEpoch}${(_seq++ % 1000).toString().padLeft(3, '0')}';
  String _name(String? name) => (name ?? '').trim().isEmpty ? defaultSubscriptionName : name!.trim();

  Future<void> _ensureUnique({String? indexJsUrl, String? cloudUrl, String? excludeKey}) async {
    for (final s in await repository.all()) {
      if (excludeKey != null && s.key == excludeKey) continue;
      if ((indexJsUrl != null && s.indexJsUrl == indexJsUrl) || (cloudUrl != null && s.cloudUrl == cloudUrl)) {
        throw const DuplicateSubscriptionException();
      }
    }
  }

  /// Updates an existing subscription's URL and/or name. Network URL changes (or [forceRefreshScript]) download and
  /// verify the script before overwriting the saved record, preserving the existing installation on failure.
  Future<Subscription> updateSubscription(
    Subscription sub, {
    String? url,
    String? name,
    bool forceRefreshScript = false,
    Future<bool> Function()? confirmConfigMismatch,
  }) async {
    final current = (await repository.all()).where((s) => s.key == sub.key).firstOrNull ?? sub;
    final nextName = _name(name ?? current.name);
    if (current.local) {
      final updated = current.copyWith(name: nextName);
      await repository.upsert(updated);
      return updated;
    }
    final nextUrl = (url ?? (current.cloudUrl ?? current.indexJsUrl ?? '')).trim();
    if (nextUrl.isEmpty) throw ArgumentError('subscription url must not be empty');
    if (current.cloudUrl != null) {
      await _ensureUnique(cloudUrl: nextUrl, excludeKey: current.key);
      final updated = current.copyWith(name: nextName, cloudUrl: nextUrl);
      await repository.upsert(updated);
      return updated;
    }
    await _ensureUnique(indexJsUrl: nextUrl, excludeKey: current.key);
    final urlChanged = nextUrl != current.indexJsUrl;
    var updated = current.copyWith(name: nextName, indexJsUrl: nextUrl);
    if (urlChanged || forceRefreshScript) {
      final installed = await installer.install(updated, confirmConfigMismatch: confirmConfigMismatch);
      updated = updated.copyWith(installedMd5: installed.md5, updatedAt: _now().millisecondsSinceEpoch);
    }
    await repository.upsert(updated);
    return updated;
  }

  Future<Subscription> addNetwork({
    required String url,
    String? name,
    bool autoUpdate = false,
    bool locked = false,
    Future<bool> Function()? confirmConfigMismatch,
  }) async {
    final u = url.trim();
    await _ensureUnique(indexJsUrl: u);
    var sub = Subscription(key: _newKey(), name: _name(name), indexJsUrl: u, autoUpdate: autoUpdate, locked: locked);
    try {
      final installed = await installer.install(sub, confirmConfigMismatch: confirmConfigMismatch);
      sub = sub.copyWith(installedMd5: installed.md5, updatedAt: _now().millisecondsSinceEpoch);
    } catch (_) {
      await installer.discard(sub);
      rethrow;
    }
    await repository.upsert(sub);
    return sub;
  }

  Future<Subscription> addCloud({required String url, String? name, bool locked = false}) async {
    final u = url.trim();
    await _ensureUnique(cloudUrl: u);
    final sub = Subscription(key: _newKey(), name: _name(name), cloudUrl: u, locked: locked);
    await repository.upsert(sub);
    return sub;
  }

  Future<Subscription> addLocal({required List<int> zip, String? name, bool locked = false}) async {
    var sub = Subscription(key: _newKey(), name: _name(name), local: true, locked: locked);
    try {
      final installed = await installer.installZip(sub, zip);
      sub = sub.copyWith(installedMd5: installed.md5, updatedAt: _now().millisecondsSinceEpoch);
    } catch (_) {
      await installer.discard(sub);
      rethrow;
    }
    await repository.upsert(sub);
    return sub;
  }

  /// Re-imports a local subscription's zip (OBSERVED "重新选择 zip 压缩包以覆盖当前本地源").
  Future<Subscription> replaceZip(Subscription sub, List<int> zip) async {
    final installed = await installer.installZip(sub, zip);
    final updated = sub.copyWith(installedMd5: installed.md5, updatedAt: _now().millisecondsSinceEpoch);
    await repository.upsert(updated);
    return updated;
  }

  /// Downloads [sub] again when the server has a different script. Returns the updated subscription, or null when it
  /// was already up to date (OBSERVED "」已是最新" / "已更新到最新").
  Future<Subscription?> refresh(
    Subscription sub, {
    Future<bool> Function()? confirmConfigMismatch,
    bool background = false,
    CancelToken? cancelToken,
    void Function(Object error)? onBackgroundError,
  }) async {
    if (sub.cloudUrl != null) {
      try {
        await installer.probeCloud(sub.cloudUrl!, cancelToken: cancelToken);
      } on DioException catch (e) {
        if (background) {
          onBackgroundError?.call(e);
          return null;
        }
        rethrow;
      }
      if (cancelToken?.isCancelled == true) return null;
      await repository.upsert(sub.copyWith(updatedAt: _now().millisecondsSinceEpoch));
      return null;
    }
    final url = sub.indexJsUrl;
    if (url == null) return null;
    final installed = await installer.installedScript(sub);
    final ({String? scriptMd5, String? configMd5, bool probed}) probed;
    try {
      probed = await installer.probeRemoteMd5s(sub, cancelToken: cancelToken);
    } on DioException catch (e) {
      if (background && installed != null) {
        onBackgroundError?.call(e);
        return null;
      }
      rethrow;
    }
    if (cancelToken?.isCancelled == true) return null;
    if (background && probed.scriptMd5 == null && ScriptUrls.parse(url).md5Given) {
      // Offline or unreachable checksum during silent startup autoUpdate: keep cached script untouched.
      onBackgroundError?.call(StateError('no 32-hex md5 found at ${redactUrl(ScriptUrls.parse(url).md5)}'));
      return null;
    }
    if (installed != null && probed.scriptMd5 != null && probed.scriptMd5 == installed.md5) {
      final configChanged = await installer.refreshConfig(
        sub,
        knownConfigMd5: probed.configMd5,
        skipConfigMd5Fetch: probed.probed,
        confirmConfigMismatch: confirmConfigMismatch,
        cancelToken: cancelToken,
      );
      if (cancelToken?.isCancelled == true) return null;
      final touched = sub.copyWith(updatedAt: _now().millisecondsSinceEpoch);
      await repository.upsert(touched);
      return configChanged ? touched : null;
    }
    final InstalledScript fresh;
    try {
      fresh = installer.runtimeType == SubscriptionInstaller
          ? await installer.installWithKnownMd5(
              sub,
              expectedScriptMd5: probed.probed ? probed.scriptMd5 : null,
              expectedConfigMd5: probed.probed ? probed.configMd5 : null,
              skipConfigMd5Fetch: probed.probed,
              confirmConfigMismatch: confirmConfigMismatch,
              cancelToken: cancelToken,
            )
          : await installer.install(sub, confirmConfigMismatch: confirmConfigMismatch);
    } on DioException catch (e) {
      if (background && installed != null) {
        onBackgroundError?.call(e);
        return null;
      }
      rethrow;
    }
    if (cancelToken?.isCancelled == true) return null;
    final updated = sub.copyWith(installedMd5: fresh.md5, updatedAt: _now().millisecondsSinceEpoch);
    await repository.upsert(updated);
    if (installed != null && fresh.md5 == installed.md5) return null;
    return updated;
  }

  /// Removes subscriptions and their installed files.
  Future<void> removeAll(Iterable<Subscription> subs) async {
    final keys = subs.map((s) => s.key).toSet();
    for (final s in subs) {
      await installer.discard(s);
    }
    await repository.save((await repository.all()).where((s) => !keys.contains(s.key)).toList());
  }
}

class InstalledScript {
  const InstalledScript({required this.scriptPath, required this.configPath, required this.md5});
  final String scriptPath;
  final String? configPath;
  final String md5;
}

/// Where a script and its checksum live.
///
/// OBSERVED (the original's hints `https://user:pass@host/index.js.md5` and `…/server.cjs.md5`, its errors
/// "no 32-hex md5 found at " and "md5 mismatch (expected "): the URL users paste is the script's checksum file and the
/// script is the same URL without `.md5`. A URL without `.md5` is taken as the script itself, with an optional checksum
/// at `<url>.md5`. Before 2026-11-09 this project downloaded a `.md5` URL as the script, so Node was handed a hex
/// string ("require bundle failed: Invalid or unexpected token").
class ScriptUrls {
  ScriptUrls._(this.script, this.md5, {required this.md5Given});

  factory ScriptUrls.parse(String url) {
    final u = Uri.parse(url.trim());
    if (u.path.endsWith('.md5')) {
      return ScriptUrls._(u.replace(path: u.path.substring(0, u.path.length - 4)), u, md5Given: true);
    }
    return ScriptUrls._(u, u.replace(path: '${u.path}.md5'), md5Given: false);
  }

  final Uri script;
  final Uri md5;

  /// The user gave the checksum URL, so it must hold an md5.
  final bool md5Given;

  /// `index.config.js` next to `index.js` (OBSERVED file name; the original loads it as the script's start config).
  Uri? get config {
    final path = script.path;
    if (!path.endsWith('.js') || path.endsWith('.config.js')) return null;
    return script.replace(path: '${path.substring(0, path.length - 3)}.config.js');
  }
}

/// [uri] without `user:pass@`, for messages that reach the screen.
String redactUrl(Uri uri) => uri.userInfo.isEmpty ? uri.toString() : uri.replace(userInfo: '').toString();

/// Downloads a subscription's script (and its `index.config.js`), verifies them against their `.md5` files and stores
/// them for the Node runtime.
class SubscriptionInstaller {
  SubscriptionInstaller({Dio? dio, Directory? root})
      : _dio = dio ?? createAppDio(connectTimeout: const Duration(seconds: 6), receiveTimeout: const Duration(seconds: 30)),
        _root = root;
  final Dio _dio;
  final Directory? _root;

  Duration? get dioConnectTimeout => _dio.options.connectTimeout;

  /// Bytes of the script download in flight (null when idle). A slow link (seen 2026-11-25: ~3 KB/s to an overseas
  /// VPS for a 2 MB index.js) never trips the idle receiveTimeout, so the install button shows this instead of a
  /// spinner that looks hung.
  final downloadProgress = ValueNotifier<({int received, int total})?>(null);

  /// Written last by [install]; an install without it (interrupted, or from before 2026-11-09) is not reused.
  static const _markerName = 'installed.json';
  static const _format = 1;
  static int _tmpSeq = 0;
  static final Map<String, Future<void>> _commitChains = {};
  static final _md5Pattern = RegExp(r'\b[0-9a-fA-F]{32}\b');

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {}
  }

  Future<T> _withCommitLock<T>(String key, Future<T> Function() action) async {
    final prev = _commitChains[key];
    final gate = Completer<void>();
    _commitChains[key] = gate.future;
    if (prev != null) await prev;
    try {
      return await action();
    } finally {
      if (identical(_commitChains[key], gate.future)) {
        _commitChains.remove(key);
      }
      gate.complete();
    }
  }

  Future<Directory> _dir(Subscription sub) async =>
      Directory(p.join((_root ?? await getApplicationSupportDirectory()).path, 'subscriptions', sub.key));

  /// The script from an earlier [install], if its files are still on disk. Lets the app start offline.
  Future<InstalledScript?> installedScript(Subscription sub) async {
    final dir = await _dir(sub);
    final script = File(p.join(dir.path, 'index.js'));
    final marker = File(p.join(dir.path, _markerName));
    if (!await script.exists() || !await marker.exists()) return null;
    try {
      final m = jsonDecode(await marker.readAsString()) as Map<String, dynamic>;
      if (m['format'] != _format) return null;
      final config = File(p.join(dir.path, 'config.js'));
      return InstalledScript(
        scriptPath: script.path,
        configPath: await config.exists() ? config.path : null,
        md5: m['md5'] as String,
      );
    } catch (_) {
      return null;
    }
  }

  /// Downloads the script [url] names to [file] and checks it against its md5 (see [ScriptUrls]). Used for
  /// subscription scripts and for the embedded danmu_api script.
  Future<({String path, String md5})> downloadScript(
    String url,
    File file, {
    String? knownExpectedMd5,
    bool skipMd5Fetch = false,
    CancelToken? cancelToken,
  }) async {
    final urls = ScriptUrls.parse(url);
    final expected = skipMd5Fetch
        ? knownExpectedMd5
        : await _fetchMd5(urls.md5, required: urls.md5Given, cancelToken: cancelToken);
    final List<int> bytes;
    try {
      bytes = await _bytes(urls.script,
          cancelToken: cancelToken, onReceiveProgress: (r, t) => downloadProgress.value = (received: r, total: t));
    } finally {
      downloadProgress.value = null;
    }
    final digest = md5.convert(bytes).toString();
    if (expected != null && expected != digest) {
      throw StateError('md5 mismatch for ${redactUrl(urls.script)} (expected $expected, got $digest)');
    }
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes, flush: true);
    return (path: file.path, md5: digest);
  }

  /// [confirmConfigMismatch] is asked when `index.config.js` does not match its `.md5` (OBSERVED dialog
  /// "配置文件校验不一致"); declining starts the script with an empty config ("已忽略 md5 不匹配的 config").
  Future<InstalledScript> install(Subscription sub, {Future<bool> Function()? confirmConfigMismatch}) =>
      installWithKnownMd5(sub, confirmConfigMismatch: confirmConfigMismatch);

  Future<InstalledScript> installWithKnownMd5(
    Subscription sub, {
    String? expectedScriptMd5,
    String? expectedConfigMd5,
    bool skipConfigMd5Fetch = false,
    Future<bool> Function()? confirmConfigMismatch,
    CancelToken? cancelToken,
  }) async {
    final url = sub.indexJsUrl;
    if (url == null) throw ArgumentError('subscription ${sub.key} has no index.js url');
    final dir = await _dir(sub);
    await dir.create(recursive: true);
    final seq = ++_tmpSeq;
    final tmpScriptFile = File(p.join(dir.path, 'index.js.$seq.tmp'));
    final scriptFile = File(p.join(dir.path, 'index.js'));
    final marker = File(p.join(dir.path, _markerName));
    final tmpMarkerFile = File(p.join(dir.path, '$_markerName.$seq.tmp'));
    final configFile = File(p.join(dir.path, 'config.js'));
    final tmpConfigFile = File(p.join(dir.path, 'config.js.$seq.tmp'));

    // Download & checksum-verify script and companion config concurrently into staging files so a failure leaves any
    // existing installation intact while avoiding sequential overseas round-trips.
    Future<String?> fetchConfigStage() async {
      if (sub.configUrl != null) {
        final cfg = (await _dio.get<String>(sub.configUrl!, cancelToken: cancelToken)).data ?? '{}';
        jsonDecode(cfg); // fail early if the server returned something that is not JSON
        await tmpConfigFile.writeAsString('module.exports = $cfg;', flush: true);
        return tmpConfigFile.path;
      }
      if (ScriptUrls.parse(url).config case final configUri?) {
        return _downloadConfig(
          configUri,
          tmpConfigFile,
          confirmConfigMismatch,
          knownMd5: expectedConfigMd5,
          skipMd5Fetch: skipConfigMd5Fetch,
          cancelToken: cancelToken,
        );
      }
      return null;
    }

    final ({String path, String md5}) staged;
    final String? stagedConfigPath;
    Future<String?>? configTask;
    try {
      final scriptTask = downloadScript(
        url,
        tmpScriptFile,
        knownExpectedMd5: expectedScriptMd5,
        skipMd5Fetch: expectedScriptMd5 != null || skipConfigMd5Fetch,
        cancelToken: cancelToken,
      );
      configTask = fetchConfigStage();
      staged = await scriptTask;
      stagedConfigPath = await configTask;
      if (cancelToken?.isCancelled == true) {
        throw DioException.requestCancelled(requestOptions: RequestOptions(path: url), reason: 'cancelled');
      }
    } catch (_) {
      await configTask?.catchError((Object _) => null);
      await _deleteQuietly(tmpScriptFile);
      await _deleteQuietly(tmpConfigFile);
      rethrow;
    }

    return _withCommitLock(sub.key, () async {
      if (cancelToken?.isCancelled == true) {
        await _deleteQuietly(tmpScriptFile);
        await _deleteQuietly(tmpConfigFile);
        throw DioException.requestCancelled(requestOptions: RequestOptions(path: url), reason: 'cancelled');
      }
      await tmpScriptFile.rename(scriptFile.path);
      String? configPath;
      if (stagedConfigPath != null) {
        await tmpConfigFile.rename(configFile.path);
        configPath = configFile.path;
      } else {
        await _deleteQuietly(configFile);
      }
      try {
        await tmpMarkerFile.writeAsString(jsonEncode({'format': _format, 'md5': staged.md5}), flush: true);
        await tmpMarkerFile.rename(marker.path);
      } catch (_) {
        await _deleteQuietly(tmpMarkerFile);
        rethrow;
      }
      return InstalledScript(scriptPath: scriptFile.path, configPath: configPath, md5: staged.md5);
    });
  }

  /// OBSERVED: a config that cannot be downloaded is not an error ("index.config.js 下载失败（将以空 config 启动）").
  Future<String?> _downloadConfig(
    Uri uri,
    File file,
    Future<bool> Function()? confirmMismatch, {
    String? knownMd5,
    bool skipMd5Fetch = false,
    CancelToken? cancelToken,
  }) async {
    final List<int> bytes;
    try {
      bytes = await _bytes(uri, cancelToken: cancelToken);
    } on DioException {
      return null;
    }
    final expected = skipMd5Fetch
        ? knownMd5
        : await _fetchMd5(uri.replace(path: '${uri.path}.md5'), required: false, cancelToken: cancelToken);
    if (expected != null && expected != md5.convert(bytes).toString()) {
      if (confirmMismatch != null && !await confirmMismatch()) return null;
    }
    if (cancelToken?.isCancelled == true) return null;
    await file.writeAsBytes(bytes, flush: true);
    return file.path;
  }

  /// The md5 the server announces for [sub]'s script, or null when it cannot be read (offline, no checksum file).
  /// OBSERVED: the original compares it with the local md5 whenever a subscription is activated
  /// ("activate: 更新检查 remoteMd5=… localMd5=").
  Future<String?> remoteMd5(Subscription sub) async {
    final url = sub.indexJsUrl;
    if (url == null) return null;
    try {
      return await _fetchMd5(ScriptUrls.parse(url).md5, required: false).timeout(const Duration(seconds: 6));
    } catch (_) {
      return null;
    }
  }

  /// Fetches script `.md5` and companion `index.config.js.md5` concurrently in a single round-trip. Unlike [remoteMd5],
  /// connection/auth/server errors are NOT swallowed on production instances, preventing a double timeout into [install].
  Future<({String? scriptMd5, String? configMd5, bool probed})> probeRemoteMd5s(
    Subscription sub, {
    CancelToken? cancelToken,
  }) async {
    if (runtimeType != SubscriptionInstaller) {
      return (scriptMd5: await remoteMd5(sub), configMd5: null, probed: false);
    }
    final url = sub.indexJsUrl;
    if (url == null) return (scriptMd5: null, configMd5: null, probed: true);
    final urls = ScriptUrls.parse(url);
    final cfgMd5Uri = (sub.configUrl == null && urls.config != null)
        ? urls.config!.replace(path: '${urls.config!.path}.md5')
        : null;
    final cfgTask = cfgMd5Uri == null
        ? Future<String?>.value(null)
        : _fetchMd5(cfgMd5Uri, required: false, cancelToken: cancelToken)
            .timeout(const Duration(seconds: 6))
            .catchError((Object _) => null);
    final String? scriptMd5;
    try {
      scriptMd5 = await _fetchMd5ForRefresh(urls.md5, required: urls.md5Given, cancelToken: cancelToken)
          .timeout(const Duration(seconds: 6));
    } catch (_) {
      unawaited(cfgTask);
      rethrow;
    }
    final configMd5 = await cfgTask;
    return (scriptMd5: scriptMd5, configMd5: configMd5, probed: true);
  }

  Future<String?> _fetchMd5ForRefresh(Uri uri, {required bool required, CancelToken? cancelToken}) async {
    final String body;
    try {
      body = utf8.decode(await _bytes(uri, cancelToken: cancelToken), allowMalformed: true);
    } on DioException catch (e) {
      if (!required && e.response?.statusCode == HttpStatus.notFound) return null;
      rethrow;
    }
    final match = _md5Pattern.firstMatch(body);
    if (match == null && required) throw StateError('no 32-hex md5 found at ${redactUrl(uri)}');
    return match?.group(0)!.toLowerCase();
  }

  /// Verifies a cloud CatPaw endpoint responds to `/config` during manual refresh.
  Future<void> probeCloud(String cloudUrl, {CancelToken? cancelToken}) async {
    final base = Uri.parse(cloudUrl.trim().replaceAll(RegExp(r'/+$'), ''));
    final cfgUri = base.replace(path: '${base.path}/config');
    await _bytes(cfgUri, cancelToken: cancelToken);
  }

  /// Re-downloads `index.config.js` (or [Subscription.configUrl]) when `index.js` MD5 did not change; returns true if
  /// the config file on disk changed.
  Future<bool> refreshConfig(
    Subscription sub, {
    String? knownConfigMd5,
    bool skipConfigMd5Fetch = false,
    Future<bool> Function()? confirmConfigMismatch,
    CancelToken? cancelToken,
  }) async {
    final url = sub.indexJsUrl;
    if (url == null || await installedScript(sub) == null) return false;
    final dir = await _dir(sub);
    final configFile = File(p.join(dir.path, 'config.js'));
    if (sub.configUrl == null && knownConfigMd5 != null && await configFile.exists()) {
      final localMd5 = md5.convert(await configFile.readAsBytes()).toString();
      if (localMd5 == knownConfigMd5) return false;
    }
    final tmpConfigFile = File(p.join(dir.path, 'config.js.${++_tmpSeq}.tmp'));
    try {
      String? stagedPath;
      if (sub.configUrl != null) {
        final cfg = (await _dio.get<String>(sub.configUrl!, cancelToken: cancelToken)).data ?? '{}';
        jsonDecode(cfg);
        await tmpConfigFile.writeAsString('module.exports = $cfg;', flush: true);
        stagedPath = tmpConfigFile.path;
      } else if (ScriptUrls.parse(url).config case final configUri?) {
        stagedPath = await _downloadConfig(
          configUri,
          tmpConfigFile,
          confirmConfigMismatch,
          knownMd5: knownConfigMd5,
          skipMd5Fetch: skipConfigMd5Fetch,
          cancelToken: cancelToken,
        );
      }
      if (stagedPath == null || cancelToken?.isCancelled == true) {
        await _deleteQuietly(tmpConfigFile);
        return false;
      }
      final nextBytes = await tmpConfigFile.readAsBytes();
      return await _withCommitLock(sub.key, () async {
        if (cancelToken?.isCancelled == true) {
          await _deleteQuietly(tmpConfigFile);
          return false;
        }
        if (await configFile.exists()) {
          final prevBytes = await configFile.readAsBytes();
          if (md5.convert(prevBytes) == md5.convert(nextBytes)) {
            await _deleteQuietly(tmpConfigFile);
            return false;
          }
        }
        await tmpConfigFile.rename(configFile.path);
        return true;
      });
    } catch (_) {
      await _deleteQuietly(tmpConfigFile);
      return false;
    }
  }

  /// Installs `index.js` and `index.config.js` from a zip (OBSERVED: both are required, "zip 内必须同时包含 index.js 与
  /// index.config.js"). Entries are matched by file name, the shallowest one wins, so a zip with a top folder works.
  Future<InstalledScript> installZip(Subscription sub, List<int> zipBytes) async {
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(zipBytes);
    } catch (e) {
      throw StateError('not a zip archive: $e');
    }
    ArchiveFile? pick(String name) {
      final hits = archive.files.where((f) => f.isFile && p.posix.basename(f.name) == name).toList()
        ..sort((a, b) => a.name.split('/').length.compareTo(b.name.split('/').length));
      return hits.isEmpty ? null : hits.first;
    }

    final script = pick('index.js');
    final config = pick('index.config.js');
    if (script == null || config == null) throw StateError('zip must contain both index.js and index.config.js');
    final dir = await _dir(sub);
    await dir.create(recursive: true);
    final marker = File(p.join(dir.path, _markerName));
    if (await marker.exists()) await marker.delete();
    final scriptBytes = script.content;
    final scriptFile = File(p.join(dir.path, 'index.js'));
    await scriptFile.writeAsBytes(scriptBytes, flush: true);
    final configFile = File(p.join(dir.path, 'config.js'));
    await configFile.writeAsBytes(config.content, flush: true);
    final digest = md5.convert(scriptBytes).toString();
    await marker.writeAsString(jsonEncode({'format': _format, 'md5': digest}), flush: true);
    return InstalledScript(scriptPath: scriptFile.path, configPath: configFile.path, md5: digest);
  }

  /// Removes [sub]'s installed files, so the next start downloads them again.
  Future<void> discard(Subscription sub) async {
    final dir = await _dir(sub);
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  /// Removes only [sub]'s script bundle files while preserving `Temp/` runtime data (cookies, DBs, caches).
  Future<void> invalidateScript(Subscription sub) async {
    final dir = await _dir(sub);
    if (!await dir.exists()) return;
    for (final name in const [_markerName, 'index.js', 'config.js']) {
      final f = File(p.join(dir.path, name));
      if (await f.exists()) await f.delete();
    }
  }

  Future<List<int>> _bytes(Uri uri, {CancelToken? cancelToken, ProgressCallback? onReceiveProgress}) async {
    final headers = <String, String>{
      if (uri.userInfo.isNotEmpty)
        'Authorization': 'Basic ${base64Encode(utf8.encode(Uri.decodeFull(uri.userInfo)))}',
    };
    final cleanUri = uri.userInfo.isEmpty ? uri : uri.replace(userInfo: '');
    return (await _dio.getUri<List<int>>(
      cleanUri,
      cancelToken: cancelToken,
      onReceiveProgress: onReceiveProgress,
      options: Options(responseType: ResponseType.bytes, headers: headers.isEmpty ? null : headers),
    ))
        .data!;
  }

  /// The first 32-hex word of [uri]. When the checksum is optional, a missing file or one without an md5 gives null.
  Future<String?> _fetchMd5(Uri uri, {required bool required, CancelToken? cancelToken}) async {
    final String body;
    try {
      body = utf8.decode(await _bytes(uri, cancelToken: cancelToken), allowMalformed: true);
    } on DioException {
      if (required) rethrow;
      return null;
    }
    final match = _md5Pattern.firstMatch(body);
    if (match == null && required) throw StateError('no 32-hex md5 found at ${redactUrl(uri)}');
    return match?.group(0)!.toLowerCase();
  }
}
