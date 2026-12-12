import 'package:audio_book/business/utils/app_theme.dart';
import 'package:audio_book/business/utils/dialog_utils.dart';
import 'package:audio_book/business/webdav/webdav_ui.dart';
import 'package:audio_book/business/widgets/app_appearance_sheets.dart';
import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart' hide Trans;

import '../../about/about.dart';
import '../../webdav/webdav_library_page.dart';

/// 「我的」页里的功能入口：WebDAV、外观（主题色 / 深色 / 语言）、关于、退出登录。
class HomeUserActionCard extends StatelessWidget {
  const HomeUserActionCard({super.key, required this.onLogoutTap});

  final VoidCallback onLogoutTap;

  Future<void> _confirmLogout(BuildContext context) async {
    final confirmed = await DialogUtils.showConfirmDialog(
      context: context,
      content: Text('actions.logout_confirm_message'.tr()),
      cancelText: 'actions.logout_confirm_cancel'.tr(),
      confirmText: 'actions.logout_confirm_ok'.tr(),
    );
    if (confirmed == true) {
      onLogoutTap();
    }
  }

  @override
  Widget build(BuildContext context) {
    return AppCard(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Column(
        children: [
          AppNavRow(
            icon: Icons.dns_outlined,
            title: 'webdav.entry_title'.tr(),
            subtitle: 'webdav.entry_subtitle'.tr(),
            onTap: () => Get.to<void>(() => const WebDavLibraryPage()),
          ),
          AppNavRow(
            icon: Icons.palette_outlined,
            title: 'settings.theme'.tr(),
            subtitle: 'settings.theme_subtitle'.tr(),
            onTap: () => showAppThemeColorSheet(context),
          ),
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
          AppNavRow(
            icon: Icons.language_outlined,
            title: 'settings.language'.tr(),
            subtitle: 'settings.language_subtitle'.tr(),
            onTap: () => showAppLanguageSheet(context),
          ),
          AppNavRow(
            icon: Icons.info_outline_rounded,
            title: 'actions.about_title'.tr(),
            subtitle: 'actions.about_subtitle'.tr(),
            onTap: () => Get.to<void>(() => const About()),
          ),
          AppNavRow(
            icon: Icons.logout_rounded,
            iconColor: AppUi.danger(context),
            title: 'actions.logout_title'.tr(),
            subtitle: 'actions.logout_subtitle'.tr(),
            onTap: () => _confirmLogout(context),
          ),
        ],
      ),
    );
  }
}
