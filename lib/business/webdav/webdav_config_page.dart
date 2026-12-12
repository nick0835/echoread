import 'package:audio_book/business/utils/dialog_utils.dart';
import 'package:audio_book/business/utils/toast_utils.dart';
import 'package:audio_book/business/utils/app_theme.dart';
import 'package:audio_book/business/webdav/webdav_api.dart';
import 'package:audio_book/business/webdav/webdav_cache_manage_page.dart';
import 'package:audio_book/business/webdav/webdav_cache_manager.dart';
import 'package:audio_book/business/webdav/webdav_models.dart';
import 'package:audio_book/business/webdav/webdav_network.dart';
import 'package:audio_book/business/webdav/webdav_network_ui.dart';
import 'package:audio_book/business/webdav/webdav_prefs.dart';
import 'package:audio_book/business/webdav/webdav_store.dart';
import 'package:audio_book/business/webdav/webdav_ui.dart';
import 'package:audio_book/business/widgets/app_appearance_sheets.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart' hide Trans;

/// WebDAV 设置页：服务器、缓存与播放、睡前自动定时、外观与语言、缓存管理。
class WebDavConfigPage extends StatefulWidget {
  const WebDavConfigPage({super.key});

  @override
  State<WebDavConfigPage> createState() => _WebDavConfigPageState();
}

class _WebDavConfigPageState extends State<WebDavConfigPage> {
  static const List<int> _autoSleepChoices = [30, 60, 90, 120];

  final _host = TextEditingController();
  final _port = TextEditingController();
  final _rootPath = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  String _scheme = WebDavConfig.schemeHttps;
  bool _rememberPassword = true;
  bool _obscurePassword = true;
  bool _testing = false;

  @override
  void initState() {
    super.initState();
    final saved = WebDavStore.loadConfig();
    if (saved == null) return;
    _scheme = saved.scheme;
    _host.text = saved.host;
    _port.text = saved.port > 0 ? '${saved.port}' : '';
    _rootPath.text = saved.rootPath;
    _username.text = saved.username;
    _password.text = saved.password;
    _rememberPassword = saved.rememberPassword;
  }

  @override
  void dispose() {
    _host.dispose();
    _port.dispose();
    _rootPath.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  /// 用户把 `https://example.com:8443/dav` 整段粘进地址栏时，拆到各自的输入框里。
  void _splitPastedUrl() {
    final raw = _host.text.trim();
    if (!raw.contains('://')) return;
    final uri = Uri.tryParse(raw);
    if (uri == null || uri.host.isEmpty) return;
    setState(() {
      if (uri.scheme == WebDavConfig.schemeHttp || uri.scheme == WebDavConfig.schemeHttps) {
        _scheme = uri.scheme;
      }
      _host.text = uri.host;
      // 粘进来的地址不带端口时，把上一次留下的端口清掉，免得连到别处去。
      _port.text = uri.hasPort ? '${uri.port}' : '';
      if (uri.path.isNotEmpty && uri.path != '/' && _rootPath.text.trim().isEmpty) {
        _rootPath.text = uri.path;
      }
    });
  }

  WebDavConfig? _buildConfig({bool insecureHttpConfirmed = false}) {
    _splitPastedUrl();
    final host = _host.text.trim().replaceAll(RegExp(r'/+$'), '');
    if (host.isEmpty) return null;
    final parsedPort = int.tryParse(_port.text.trim()) ?? 0;
    final port = parsedPort < 0 || parsedPort > 65535 ? 0 : parsedPort;
    return WebDavConfig(
      scheme: _scheme,
      host: host,
      port: port,
      rootPath: _rootPath.text.trim(),
      username: _username.text.trim(),
      password: _password.text,
      rememberPassword: _rememberPassword,
      insecureHttpConfirmed: insecureHttpConfirmed,
    );
  }

  Future<void> _onTestConnection() async {
    final config = _buildConfig();
    if (config == null) {
      ToastUtils.showError(context, 'webdav.host_required'.tr());
      return;
    }
    if (!await _confirmInsecureHttp()) return;
    setState(() => _testing = true);
    final error = await WebDavApi(config).testConnection();
    if (!mounted) return;
    setState(() => _testing = false);
    if (error == null) {
      ToastUtils.showSuccess(context, 'webdav.connection_ok'.tr());
    } else {
      ToastUtils.showError(context, error);
    }
  }

  Future<void> _onSave() async {
    final config = _buildConfig();
    if (config == null) {
      ToastUtils.showError(context, 'webdav.host_required'.tr());
      return;
    }
    if (!await _confirmInsecureHttp()) return;
    final acceptedConfig = _buildConfig(
      insecureHttpConfirmed: _scheme == WebDavConfig.schemeHttp,
    );
    if (acceptedConfig == null) return;
    await WebDavStore.saveConfig(acceptedConfig);
    if (!mounted) return;
    ToastUtils.showSuccess(context, 'webdav.saved'.tr());
    Navigator.of(context).pop(true);
  }

  /// 忘掉这台服务器。已缓存的音频和收听进度留在本机，重新连上同一台就能接着用。
  Future<void> _onDisconnect() async {
    final confirmed = await DialogUtils.showConfirmDialog(
      context: context,
      content: Text('webdav.disconnect_confirm'.tr()),
      cancelText: 'webdav.cancel'.tr(),
      confirmText: 'webdav.disconnect'.tr(),
      confirmColor: AppUi.danger(context),
    );
    if (confirmed != true || !mounted) return;
    WebDavDirCache.clear();
    WebDavStore.clearShelf();
    await WebDavStore.clearConfig();
    if (!mounted) return;
    Navigator.of(context).pop(false);
  }

  Future<bool> _confirmInsecureHttp() async {
    if (_scheme != WebDavConfig.schemeHttp) return true;
    return await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: Text('webdav.insecure_http_title'.tr()),
            content: Text('webdav.insecure_http_message'.tr()),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: Text('webdav.cancel'.tr()),
              ),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: Text('webdav.insecure_http_continue'.tr()),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _pickTime({required bool start}) async {
    final current = _parseHHmm(start ? WebDavPrefs.autoSleepStart : WebDavPrefs.autoSleepEnd);
    final picked = await showTimePicker(context: context, initialTime: current);
    if (picked == null || !mounted) return;
    final text = _formatHHmm(picked);
    WebDavPrefs.setAutoSleepTimerConfig(
      start: start ? text : WebDavPrefs.autoSleepStart,
      end: start ? WebDavPrefs.autoSleepEnd : text,
      minutes: WebDavPrefs.autoSleepMinutes,
    );
    setState(() {});
  }

  static TimeOfDay _parseHHmm(String text) {
    final parts = text.split(':');
    return TimeOfDay(hour: int.tryParse(parts.isNotEmpty ? parts[0] : '') ?? 22, minute: int.tryParse(parts.length > 1 ? parts[1] : '') ?? 0);
  }

  static String _formatHHmm(TimeOfDay time) =>
      '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';

  @override
  Widget build(BuildContext context) {
    final existing = WebDavStore.loadConfig() != null;
    return Scaffold(
      backgroundColor: AppUi.pageBackground(context),
      appBar: AppBar(
        backgroundColor: AppUi.pageBackground(context),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        title: Text('webdav.config_title'.tr()),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(AppUi.gutter, 4, AppUi.gutter, 32),
        children: [
          _sectionTitle(context, 'webdav.section_server'.tr()),
          AppCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildSchemeSelector(context),
                const SizedBox(height: 14),
                TextField(
                  controller: _host,
                  keyboardType: TextInputType.url,
                  autocorrect: false,
                  textInputAction: TextInputAction.next,
                  decoration: AppUi.inputDecoration(context, label: 'webdav.host_label'.tr(), hint: 'webdav.host_hint'.tr()),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _port,
                        keyboardType: TextInputType.number,
                        textInputAction: TextInputAction.next,
                        decoration: AppUi.inputDecoration(context, label: 'webdav.port_label'.tr(), hint: 'webdav.port_hint'.tr()),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      flex: 2,
                      child: TextField(
                        controller: _rootPath,
                        autocorrect: false,
                        textInputAction: TextInputAction.next,
                        decoration: AppUi.inputDecoration(context, label: 'webdav.root_path_label'.tr(), hint: 'webdav.root_path_hint'.tr()),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _username,
                  autocorrect: false,
                  textInputAction: TextInputAction.next,
                  decoration: AppUi.inputDecoration(context, label: 'webdav.username_label'.tr(), hint: 'webdav.username_hint'.tr()),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _password,
                  obscureText: _obscurePassword,
                  enableSuggestions: false,
                  autocorrect: false,
                  onSubmitted: (_) => _onSave(),
                  decoration: AppUi.inputDecoration(
                    context,
                    label: 'webdav.password_label'.tr(),
                    hint: 'webdav.password_hint'.tr(),
                    suffixIcon: IconButton(
                      tooltip: _obscurePassword ? 'webdav.show_password'.tr() : 'webdav.hide_password'.tr(),
                      icon: Icon(_obscurePassword ? Icons.visibility_off_outlined : Icons.visibility_outlined),
                      onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
                    ),
                  ),
                ),
                const SizedBox(height: 6),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  activeThumbColor: Theme.of(context).colorScheme.primary,
                  title: Text('webdav.remember_password'.tr(), style: TextStyle(fontSize: 14.5, color: AppUi.textPrimary(context))),
                  subtitle: Text('webdav.remember_password_sub'.tr(), style: TextStyle(fontSize: 12, color: AppUi.textSecondary(context))),
                  value: _rememberPassword,
                  onChanged: (value) => setState(() => _rememberPassword = value),
                ),
                const SizedBox(height: 6),
                OutlinedButton.icon(
                  style: AppUi.secondaryButton(context),
                  onPressed: _testing ? null : _onTestConnection,
                  icon: _testing
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.network_check_rounded, size: 18),
                  label: Text(_testing ? 'webdav.testing'.tr() : 'webdav.test_connection'.tr()),
                ),
                const SizedBox(height: 12),
                AppGradientButton(label: 'webdav.save_and_open'.tr(), icon: Icons.check_rounded, onTap: _onSave),
              ],
            ),
          ),
          _sectionTitle(context, 'webdav.section_network'.tr()),
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              children: [
                ValueListenableBuilder<WebDavNetworkType>(
                  valueListenable: WebDavNetwork.status,
                  builder: (context, type, _) {
                    final offline = type == WebDavNetworkType.offline;
                    final accent = offline
                        ? AppUi.danger(context)
                        : type == WebDavNetworkType.cellular
                            ? AppUi.warning(context)
                            : Theme.of(context).colorScheme.primary;
                    return Padding(
                      padding: const EdgeInsets.fromLTRB(16, 12, 16, 10),
                      child: Row(
                        children: [
                          AppIconBox(icon: networkTypeIcon(type), color: accent, size: 36),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text('webdav.net_status'.tr(),
                                    style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500, color: AppUi.textPrimary(context))),
                                const SizedBox(height: 2),
                                Text(networkTypeLabel(type),
                                    style: TextStyle(fontSize: 12, height: 1.4, color: AppUi.textSecondary(context))),
                              ],
                            ),
                          ),
                        ],
                      ),
                    );
                  },
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.wifi_rounded,
                  title: 'webdav.wifi_only'.tr(),
                  subtitle: 'webdav.wifi_only_sub'.tr(),
                  value: WebDavPrefs.wifiOnly,
                  onChanged: (value) {
                    WebDavPrefs.setWifiOnly(value);
                    // 开着的话等 Wi-Fi 的任务现在能传了；关掉的话正在传的自动任务该停下来。
                    WebDavCacheManager.kick();
                    setState(() {});
                  },
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.download_for_offline_outlined,
                  title: 'webdav.warn_cellular_download'.tr(),
                  subtitle: 'webdav.warn_cellular_download_sub'.tr(),
                  value: WebDavPrefs.warnOnCellularDownload,
                  onChanged: (value) => setState(() => WebDavPrefs.setWarnOnCellularDownload(value)),
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.play_circle_outline_rounded,
                  title: 'webdav.warn_cellular_playback'.tr(),
                  subtitle: 'webdav.warn_cellular_playback_sub'.tr(),
                  value: WebDavPrefs.warnOnCellularPlayback,
                  onChanged: (value) => setState(() => WebDavPrefs.setWarnOnCellularPlayback(value)),
                ),
              ],
            ),
          ),
          _sectionTitle(context, 'webdav.section_cache_playback'.tr()),
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              children: [
                AppSwitchRow(
                  icon: Icons.download_for_offline_outlined,
                  title: 'webdav.auto_cache'.tr(),
                  subtitle: 'webdav.auto_cache_sub'.tr(),
                  value: WebDavPrefs.autoCache,
                  onChanged: (value) {
                    WebDavPrefs.setAutoCache(value);
                    WebDavCacheManager.kick();
                    setState(() {});
                  },
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.auto_delete_outlined,
                  title: 'webdav.auto_delete'.tr(),
                  subtitle: 'webdav.auto_delete_sub'.tr(),
                  value: WebDavPrefs.autoDeleteFinished,
                  onChanged: (value) => setState(() => WebDavPrefs.setAutoDeleteFinished(value)),
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.play_circle_outline_rounded,
                  title: 'webdav.autoplay'.tr(),
                  subtitle: 'webdav.autoplay_sub'.tr(),
                  value: WebDavPrefs.resumeOnLaunch,
                  onChanged: (value) => setState(() => WebDavPrefs.setResumeOnLaunch(value)),
                ),
                _divider(context),
                AppSwitchRow(
                  icon: Icons.history_rounded,
                  title: 'webdav.auto_rewind'.tr(),
                  subtitle: 'webdav.auto_rewind_sub'.tr(),
                  value: WebDavPrefs.autoRewind,
                  onChanged: (value) => setState(() => WebDavPrefs.setAutoRewind(value)),
                ),
              ],
            ),
          ),
          _sectionTitle(context, 'webdav.section_sleep'.tr()),
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                AppSwitchRow(
                  icon: Icons.bedtime_outlined,
                  title: 'webdav.auto_sleep'.tr(),
                  subtitle: 'webdav.auto_sleep_sub'.tr(),
                  value: WebDavPrefs.autoSleepTimer,
                  onChanged: (value) => setState(() => WebDavPrefs.setAutoSleepTimer(value)),
                ),
                if (WebDavPrefs.autoSleepTimer) ...[
                  _divider(context),
                  AppNavRow(
                    icon: Icons.bedtime_outlined,
                    title: 'webdav.auto_sleep_start'.tr(),
                    trailingText: WebDavPrefs.autoSleepStart,
                    onTap: () => _pickTime(start: true),
                  ),
                  AppNavRow(
                    icon: Icons.wb_twilight_rounded,
                    title: 'webdav.auto_sleep_end'.tr(),
                    trailingText: WebDavPrefs.autoSleepEnd,
                    onTap: () => _pickTime(start: false),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                    child: Row(
                      children: [
                        Text('webdav.auto_sleep_minutes'.tr(), style: TextStyle(fontSize: 14.5, color: AppUi.textPrimary(context))),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (final minutes in _autoSleepChoices)
                                ChoiceChip(
                                  label: Text('$minutes', style: const TextStyle(fontSize: 12.5)),
                                  selected: WebDavPrefs.autoSleepMinutes == minutes,
                                  onSelected: (_) => setState(
                                    () => WebDavPrefs.setAutoSleepTimerConfig(
                                      start: WebDavPrefs.autoSleepStart,
                                      end: WebDavPrefs.autoSleepEnd,
                                      minutes: minutes,
                                    ),
                                  ),
                                ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),
          _sectionTitle(context, 'webdav.section_appearance'.tr()),
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              children: [
                AppNavRow(
                  icon: Icons.palette_outlined,
                  title: 'settings.theme'.tr(),
                  subtitle: 'settings.theme_subtitle'.tr(),
                  onTap: () => showAppThemeColorSheet(context),
                ),
                _divider(context),
                ValueListenableBuilder<bool>(
                  valueListenable: AppTheme.isDarkMode,
                  builder: (context, dark, _) => AppSwitchRow(
                    icon: Icons.dark_mode_outlined,
                    title: 'settings.dark_mode'.tr(),
                    subtitle: 'settings.dark_mode_subtitle'.tr(),
                    value: dark,
                    onChanged: (value) => AppTheme.setDarkMode(value),
                  ),
                ),
                _divider(context),
                AppNavRow(
                  icon: Icons.language_outlined,
                  title: 'settings.language'.tr(),
                  subtitle: 'settings.language_subtitle'.tr(),
                  onTap: () => showAppLanguageSheet(context),
                ),
              ],
            ),
          ),
          _sectionTitle(context, 'webdav.section_storage'.tr()),
          AppCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: AppNavRow(
              icon: Icons.download_done_outlined,
              title: 'webdav.cache_manage'.tr(),
              subtitle: 'webdav.cache_manage_sub'.tr(),
              onTap: () => Get.to<void>(() => const WebDavCacheManagePage()),
            ),
          ),
          if (existing) ...[
            const SizedBox(height: 24),
            Center(
              child: TextButton.icon(
                onPressed: _onDisconnect,
                icon: Icon(Icons.link_off_rounded, size: 18, color: AppUi.danger(context)),
                label: Text(
                  'webdav.disconnect'.tr(),
                  style: TextStyle(fontSize: 14, color: AppUi.danger(context)),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _sectionTitle(BuildContext context, String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(4, 20, 4, 10),
      child: Text(title, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, letterSpacing: 0.4, color: AppUi.textSecondary(context))),
    );
  }

  Widget _divider(BuildContext context) => Padding(padding: const EdgeInsets.only(left: 64), child: Divider(height: 1, color: AppUi.divider(context)));

  Widget _buildSchemeSelector(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(color: AppUi.fillColor(context), borderRadius: BorderRadius.circular(14)),
      child: Row(
        children: [
          for (final (scheme, label) in const [
            (WebDavConfig.schemeHttps, 'HTTPS'),
            (WebDavConfig.schemeHttp, 'HTTP'),
          ])
            Expanded(
              child: GestureDetector(
                onTap: () => setState(() => _scheme = scheme),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  padding: const EdgeInsets.symmetric(vertical: 9),
                  decoration: BoxDecoration(
                    color: _scheme == scheme ? AppUi.cardColor(context) : Colors.transparent,
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Text(
                        label,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: _scheme == scheme ? FontWeight.w700 : FontWeight.w500,
                          color: _scheme == scheme ? AppUi.textPrimary(context) : AppUi.textTertiary(context),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
