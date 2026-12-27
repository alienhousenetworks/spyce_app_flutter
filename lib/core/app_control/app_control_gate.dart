import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../data/repositories/api_repositories.dart';
import '../config/env.dart';
import '../network/api_client.dart';
import '../theme/spyce_colors.dart';

/// What `/app-control/config/` asks the app to do.
class AppControlStatus {
  const AppControlStatus({
    this.forceUpdate = false,
    this.optionalUpdate = false,
    this.maintenance = false,
    this.title = '',
    this.message = '',
    this.storeUrl = '',
    this.latestVersion = '',
  });

  final bool forceUpdate;
  final bool optionalUpdate;
  final bool maintenance;
  final String title;
  final String message;
  final String storeUrl;
  final String latestVersion;

  static Map<String, dynamic> _map(Object? v) =>
      v is Map ? Map<String, dynamic>.from(v) : const {};

  factory AppControlStatus.fromJson(Map<String, dynamic> json) {
    final version = _map(json['version_control'] ?? json['version']);
    final maintenance = _map(json['maintenance_control'] ?? json['maintenance']);
    final screen = _map(maintenance['maintenance_screen']);
    final down = maintenance['is_under_maintenance'] == true;
    final force = version['is_force_update'] == true;
    final source = down ? screen : version;
    return AppControlStatus(
      maintenance: down,
      forceUpdate: force,
      optionalUpdate:
          !force && '${version['update_type']}'.toUpperCase() == 'OPTIONAL',
      title: '${source['title'] ?? ''}'.trim(),
      message: '${source['message'] ?? ''}'.trim(),
      storeUrl: '${version['store_url'] ?? ''}'.trim(),
      latestVersion: '${version['latest_version'] ?? ''}',
    );
  }
}

/// Covers the app during maintenance or when this version is too old.
/// When the check itself fails, the app stays usable.
class AppControlGate extends ConsumerStatefulWidget {
  const AppControlGate({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<AppControlGate> createState() => _AppControlGateState();
}

class _AppControlGateState extends ConsumerState<AppControlGate>
    with WidgetsBindingObserver {
  AppControlStatus _status = const AppControlStatus();
  String? _dismissedVersion;
  bool _checking = false;
  DateTime? _checkedAt;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    ApiClient.maintenanceSeen.addListener(_onMaintenanceSeen);
    WidgetsBinding.instance.addPostFrameCallback((_) => _check());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    ApiClient.maintenanceSeen.removeListener(_onMaintenanceSeen);
    super.dispose();
  }

  void _onMaintenanceSeen() {
    if (!_status.maintenance) unawaited(_check());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    final last = _checkedAt;
    final blocked = _status.maintenance || _status.forceUpdate;
    if (blocked ||
        last == null ||
        DateTime.now().difference(last) > const Duration(minutes: 30)) {
      unawaited(_check());
    }
  }

  Future<void> _check() async {
    // Version unknown: the server could not judge it.
    if (_checking || Env.appBuild == '0') return;
    if (mounted) setState(() => _checking = true);
    try {
      final data = await ref
          .read(apiClientProvider)
          .getPublic('/app-control/config/');
      _checkedAt = DateTime.now();
      if (mounted && data is Map) {
        setState(() {
          _status = AppControlStatus.fromJson(Map<String, dynamic>.from(data));
        });
      }
    } catch (_) {
      // Unknown: do not lock anybody out.
    } finally {
      if (mounted) setState(() => _checking = false);
    }
  }

  Future<void> _openStore() async {
    final fallback = Platform.isAndroid
        ? 'https://play.google.com/store/apps/details?id=com.spycenow.spyce'
        : '';
    final url = Uri.tryParse(
      _status.storeUrl.isNotEmpty ? _status.storeUrl : fallback,
    );
    if (url == null || !url.hasScheme) return;
    await launchUrl(url, mode: LaunchMode.externalApplication);
  }

  @override
  Widget build(BuildContext context) {
    final blocked = _status.maintenance || _status.forceUpdate;
    final showHint =
        !blocked &&
        _status.optionalUpdate &&
        _dismissedVersion != _status.latestVersion;
    return Stack(
      children: [
        widget.child,
        if (blocked) Positioned.fill(child: _blockingScreen()),
        if (showHint)
          Positioned(
            left: 12,
            right: 12,
            bottom: 90,
            child: SafeArea(child: _updateHint()),
          ),
      ],
    );
  }

  Widget _blockingScreen() {
    final down = _status.maintenance;
    return Material(
      color: SpyceColors.dark950,
      child: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(28),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  down ? Icons.build_circle_outlined : Icons.system_update,
                  color: SpyceColors.pink,
                  size: 64,
                ),
                const SizedBox(height: 20),
                Text(
                  _status.title.isNotEmpty
                      ? _status.title
                      : down
                      ? 'Back in a moment'
                      : 'Please update SPYCE',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: SpyceColors.white,
                    fontSize: 22,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  _status.message.isNotEmpty
                      ? _status.message
                      : down
                      ? 'We are improving SPYCE. Please try again soon.'
                      : 'This version no longer works. Get the new one to continue.',
                  textAlign: TextAlign.center,
                  style: const TextStyle(
                    color: SpyceColors.dark100,
                    height: 1.45,
                  ),
                ),
                const SizedBox(height: 24),
                if (!down)
                  ElevatedButton(
                    onPressed: _openStore,
                    child: const Text('Update now'),
                  ),
                TextButton(
                  onPressed: _checking ? null : _check,
                  child: Text(_checking ? 'Checking…' : 'Try again'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _updateHint() {
    return Material(
      color: SpyceColors.dark800,
      borderRadius: BorderRadius.circular(16),
      elevation: 8,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 6, 4, 6),
        child: Row(
          children: [
            const Expanded(
              child: Text(
                'A new version of SPYCE is ready.',
                style: TextStyle(color: SpyceColors.white),
              ),
            ),
            TextButton(onPressed: _openStore, child: const Text('Update')),
            IconButton(
              onPressed: () =>
                  setState(() => _dismissedVersion = _status.latestVersion),
              icon: const Icon(Icons.close, size: 18, color: SpyceColors.dark100),
            ),
          ],
        ),
      ),
    );
  }
}
