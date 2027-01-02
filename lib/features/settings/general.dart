import 'package:flutter/material.dart';
import 'package:local_auth/local_auth.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/components/window_hotkey_scope.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/navigation_visibility.dart';
import 'package:venera_plus/foundation/translations.dart';

import 'navigation_visibility_settings.dart';
import 'setting_components.dart';
import 'window_hotkey_setting.dart';

class GeneralSettings extends StatefulWidget {
  const GeneralSettings({super.key});

  @override
  State<GeneralSettings> createState() => _GeneralSettingsState();
}

class _GeneralSettingsState extends State<GeneralSettings> {
  @override
  Widget build(BuildContext context) {
    final windowHotkey = App.isWindows
        ? WindowHotkeyScope.maybeOf(context)
        : null;
    return SmoothCustomScrollView(
      slivers: settingsSlivers(context, [
        SliverAppbar(title: Text('General'.tl)),
        SettingPartTitle(title: 'Basics'.tl, icon: Icons.tune),
        SelectSetting(
          entry: SettingEntry.language,
          settingKey: 'language',
          optionTranslation: {
            'system': 'System'.tl,
            'zh-CN': '简体中文',
            'zh-TW': '繁體中文',
            'en-US': 'English',
          },
          onChanged: App.forceRebuild,
        ),
        ListenableBuilder(
          listenable: appdata.settings,
          builder: (context, _) {
            final pages = availableStartupPages;
            final startup = effectiveStartupPage;
            if (startup == null) {
              return ListTile(
                enabled: false,
                title: Text(SettingEntry.initialPage.title),
                subtitle: Text(startupPageTitle(null)),
              );
            }
            return LayoutBuilder(
              builder: (context, constraints) => Select(
                title: Text(SettingEntry.initialPage.title),
                compact: constraints.maxWidth < 450,
                current: startupPageTitle(startup),
                values: pages.map(startupPageTitle).toList(),
                selectedIndex: pages.indexOf(startup),
                minWidth: 64,
                onTap: (index) {
                  appdata.settings['initialPage'] = pages[index].id;
                  appdata.saveData();
                },
              ),
            );
          },
        ).markSetting(context, SettingEntry.initialPage),
        if (!App.isLinux) ...[
          SettingPartTitle(title: 'Security'.tl, icon: Icons.lock_outline),
          SwitchSetting(
            entry: SettingEntry.authorizationRequired,
            settingKey: 'authorizationRequired',
            onChanged: () async {
              if (appdata.settings['authorizationRequired'] != true) return;
              final auth = LocalAuthentication();
              final canAuthenticate =
                  await auth.canCheckBiometrics ||
                  await auth.isDeviceSupported();
              if (canAuthenticate) return;
              appdata.settings['authorizationRequired'] = false;
              appdata.saveData();
              if (mounted) {
                context.showMessage(message: 'Biometrics not supported'.tl);
                setState(() {});
              }
            },
          ),
        ],
        if (windowHotkey != null || App.isAndroid)
          SettingPartTitle(title: 'Keys'.tl, icon: Icons.keyboard_outlined),
        if (windowHotkey != null)
          WindowHotkeySetting(
            controller: windowHotkey,
          ).markSetting(context, SettingEntry.windowHotkey),
        if (App.isAndroid) ...[
          SwitchSetting(
            entry: SettingEntry.interfaceVolumeKeys,
            settingKey: 'interfaceVolumeKeys',
            onChangedImmediately: () => setState(() {}),
          ),
          if (appdata.settings['interfaceVolumeKeys'] == true)
            SwitchSetting(
              entry: SettingEntry.volumeUpLongPressBack,
              settingKey: 'volumeUpLongPressBack',
            ),
        ],
      ]),
    );
  }
}
