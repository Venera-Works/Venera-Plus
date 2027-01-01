import 'package:flutter/material.dart';
import 'package:venera_plus/foundation/image_enhancement/backend.dart';
import 'package:venera_plus/foundation/image_enhancement/engines.dart';
import 'package:venera_plus/foundation/image_enhancement/quality.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/code.dart';
import 'package:venera_plus/components/layout.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/features/reader/brightness.dart';
import 'package:venera_plus/features/settings/setting_components.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';

import 'enhancement.dart';
import 'storage.dart' show EnhancementCacheLimitSetting;

class ReaderSettings extends StatefulWidget {
  const ReaderSettings({
    super.key,
    this.controller,
    this.onChanged,
    this.comicId,
    this.comicSource,
  });

  final ScrollController? controller;
  final void Function(String key)? onChanged;
  final String? comicId;
  final String? comicSource;

  @override
  State<ReaderSettings> createState() => _ReaderSettingsState();
}

class _ReaderSettingsState extends State<ReaderSettings> {
  String _engine = SrEngines.selected;

  @override
  void initState() {
    super.initState();
    appdata.settings.addListener(_engineChanged);
  }

  void _engineChanged() {
    final engine = SrEngines.selected;
    if (_engine == engine) return;
    setState(() => _engine = engine);
    widget.onChanged?.call('srEngine');
  }

  @override
  void dispose() {
    appdata.settings.removeListener(_engineChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    void openImageProcessing() {
      final request = SettingSearchScope.of(context);
      context.to(
        () => SettingSearchScope(
          request: request,
          child: const _CustomImageProcessing(),
        ),
      );
    }

    final comicId = widget.comicId;
    final sourceKey = widget.comicSource;
    final key = "$comicId@$sourceKey";

    final isEnabledSpecificSettings = appdata.settings
        .isComicSpecificSettingsEnabled(comicId, sourceKey);
    final useDeviceSpecificSettings =
        !isEnabledSpecificSettings &&
        appdata.settings.isDeviceSpecificSettingsEnabled();
    final comicModeOverride = comicId != null && sourceKey != null
        ? appdata.settings.comicReaderModeOverride(comicId, sourceKey)
        : null;
    final useComicReaderMode =
        isEnabledSpecificSettings || comicModeOverride != null;

    dynamic settingValue(String settingKey) {
      if (isEnabledSpecificSettings) {
        return appdata.settings.getReaderSetting(
          comicId!,
          sourceKey!,
          settingKey,
        );
      }
      return appdata.settings.getDeviceReaderSetting(settingKey);
    }

    void enhancementChanged(String key) {
      if (!mounted) return;
      setState(() {});
      widget.onChanged?.call(key);
    }

    final quality = SrQuality.fromSettings(settingValue);
    final aiEnabled = settingValue('srEnabled') == true;
    final builtIn = SrEngines.builtIn.contains(_engine);

    final effectiveReaderMode = comicId != null && sourceKey != null
        ? appdata.settings.resolveReaderMode(comicId, sourceKey)
        : settingValue('readerMode') as String;
    final isGalleryMode = effectiveReaderMode.startsWith('gallery');
    final isContinuousMode = effectiveReaderMode.startsWith('continuous');
    final isHorizontalGalleryMode =
        effectiveReaderMode == 'galleryLeftToRight' ||
        effectiveReaderMode == 'galleryRightToLeft';
    final isVerticalFlowMode =
        effectiveReaderMode == 'waterfallTopToBottom' ||
        effectiveReaderMode == 'continuousTopToBottom';

    // 现代风格将作用域标题与其他分组放在同一层。
    List<Widget> scope({required List<Widget> slivers}) =>
        context.modernTheme == null
        ? [SliverMainAxisGroup(slivers: slivers)]
        : slivers;

    List<Widget> conditionalRow(bool visible, Widget child) =>
        context.modernTheme == null
        ? [if (visible) child.toSliver()]
        : [SliverAnimatedVisibility(visible: visible, child: child)];

    return SmoothCustomScrollView(
      controller: widget.controller,
      slivers: settingsSlivers(context, [
        SliverAppbar(
          title: Text('Reader'.tl),
          style: App.isAndroid ? AppbarStyle.shadow : AppbarStyle.blur,
        ),
        if (comicId != null && sourceKey != null)
          ...scope(
            slivers: [
              SettingPartTitle(title: 'Scope'.tl, icon: Icons.devices_outlined),
              SwitchListTile(
                title: Text("Enable comic specific settings".tl),
                value: isEnabledSpecificSettings,
                onChanged: (b) async {
                  setState(() {
                    appdata.settings.setEnabledComicSpecificSettings(
                      comicId,
                      sourceKey,
                      b,
                    );
                  });
                  final saved = appdata.saveData();
                  widget.onChanged?.call('comicSpecificSettings');
                  await saved;
                },
              ).toSliver(),
              ...conditionalRow(
                isEnabledSpecificSettings,
                Center(
                  child: TextButton(
                    style: actionButtonStyle,
                    onPressed: () => showConfirmDialog(
                      context: context,
                      title: 'Reset'.tl,
                      content:
                          'Clear specific reader settings for this comic'.tl,
                      confirmText: 'Reset',
                      onConfirm: () async {
                        setState(() {
                          appdata.settings.resetComicReaderSettings(key);
                        });
                        final saved = appdata.saveData();
                        widget.onChanged?.call('comicSpecificSettings');
                        await saved;
                      },
                    ),
                    child: Text(
                      "Clear specific reader settings for this comic".tl,
                    ),
                  ),
                ),
              ),
            ],
          ),
        if (comicId == null)
          ...scope(
            slivers: [
              SettingPartTitle(title: 'Scope'.tl, icon: Icons.devices_outlined),
              SwitchListTile(
                title: Text(SettingEntry.deviceSettings.title),
                value: useDeviceSpecificSettings,
                onChanged: (b) {
                  setState(() {
                    appdata.settings.setEnabledDeviceSpecificSettings(b);
                  });
                  appdata.saveData();
                },
              ).markSetting(context, SettingEntry.deviceSettings).toSliver(),
              ...conditionalRow(
                useDeviceSpecificSettings,
                Center(
                  child: TextButton(
                    style: actionButtonStyle,
                    onPressed: () {
                      setState(() {
                        appdata.settings.resetDeviceReaderSettings();
                      });
                      appdata.saveData();
                    },
                    child: Text(
                      "Clear specific reader settings for this device".tl,
                    ),
                  ),
                ),
              ),
            ],
          ),
        SettingPartTitle(title: 'Layout'.tl, icon: Icons.menu_book_outlined),
        SelectSetting(
          entry: SettingEntry.readerMode,
          settingKey: "readerMode",
          optionTranslation: {
            if (useComicReaderMode) 'default': 'Follow default'.tl,
            "waterfallTopToBottom": "Waterfall (Top to Bottom)".tl,
            "galleryLeftToRight": "Gallery (Left to Right)".tl,
            "galleryRightToLeft": "Gallery (Right to Left)".tl,
            "galleryTopToBottom": "Gallery (Top to Bottom)".tl,
            "continuousLeftToRight": "Continuous (Left to Right)".tl,
            "continuousRightToLeft": "Continuous (Right to Left)".tl,
            "continuousTopToBottom": "Continuous (Top to Bottom)".tl,
          },
          onChanged: () {
            setState(() {});
            widget.onChanged?.call("readerMode");
          },
          comicId: useComicReaderMode ? comicId : null,
          comicSource: useComicReaderMode ? sourceKey : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        SliverAnimatedVisibility(
          visible: isGalleryMode,
          child: SliderSetting(
            entry: SettingEntry.readerScreenPicNumberForLandscape,
            settingsIndex: "readerScreenPicNumberForLandscape",
            interval: 1,
            min: 1,
            max: 5,
            onChanged: () {
              setState(() {});
              widget.onChanged?.call("readerScreenPicNumberForLandscape");
            },
            comicId: isEnabledSpecificSettings ? widget.comicId : null,
            comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
            useDeviceSettings: useDeviceSpecificSettings,
          ),
        ),
        SliverAnimatedVisibility(
          visible: isGalleryMode,
          child: SliderSetting(
            entry: SettingEntry.readerScreenPicNumberForPortrait,
            settingsIndex: "readerScreenPicNumberForPortrait",
            interval: 1,
            min: 1,
            max: 5,
            onChanged: () {
              setState(() {});
              widget.onChanged?.call("readerScreenPicNumberForPortrait");
            },
            comicId: isEnabledSpecificSettings ? widget.comicId : null,
            comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
            useDeviceSettings: useDeviceSpecificSettings,
          ),
        ),
        SliverAnimatedVisibility(
          visible:
              isGalleryMode &&
              (settingValue('readerScreenPicNumberForLandscape') > 1 ||
                  settingValue('readerScreenPicNumberForPortrait') > 1),
          child: SwitchSetting(
            entry: SettingEntry.showSingleImageOnFirstPage,
            settingKey: "showSingleImageOnFirstPage",
            onChanged: () {
              widget.onChanged?.call("showSingleImageOnFirstPage");
            },
            comicId: isEnabledSpecificSettings ? widget.comicId : null,
            comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
            useDeviceSettings: useDeviceSpecificSettings,
          ),
        ),
        SwitchSetting(
          entry: SettingEntry.splitDualPage,
          help:
              'Splits dual pages into separate pages in Gallery single-image mode and vertical flow modes. Does not split when displaying multiple images per screen.'
                  .tl,
          settingKey: 'splitDualPage',
          onChanged: () {
            setState(() {});
            widget.onChanged?.call('splitDualPage');
          },
          comicId: isEnabledSpecificSettings ? widget.comicId : null,
          comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        SliverAnimatedVisibility(
          visible: settingValue('splitDualPage') == true,
          child: SwitchSetting(
            entry: SettingEntry.splitDualPageInvert,
            help:
                'Turn this on when the split page order does not match the reading direction'
                    .tl,
            settingKey: 'splitDualPageInvert',
            onChanged: () {
              widget.onChanged?.call('splitDualPageInvert');
            },
            comicId: isEnabledSpecificSettings ? widget.comicId : null,
            comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
            useDeviceSettings: useDeviceSpecificSettings,
          ),
        ),
        SwitchSetting(
          entry: SettingEntry.limitImageWidth,
          help: 'Only applies to Continuous (Top to Bottom) mode'.tl,
          settingKey: 'limitImageWidth',
          onChanged: () {
            widget.onChanged?.call('limitImageWidth');
          },
          comicId: isEnabledSpecificSettings ? widget.comicId : null,
          comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        SliverAnimatedVisibility(
          visible: isVerticalFlowMode,
          child: SliderSetting(
            entry: SettingEntry.readerSideMargin,
            settingsIndex: 'readerSideMargin',
            interval: 1,
            min: 0,
            max: 30,
            valueFormatter: (value) => '${value.toInt()}%',
            onChanged: () => widget.onChanged?.call('readerSideMargin'),
            comicId: isEnabledSpecificSettings ? widget.comicId : null,
            comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
            useDeviceSettings: useDeviceSpecificSettings,
          ),
        ),
        SettingPartTitle(title: 'Controls'.tl, icon: Icons.touch_app_outlined),
        ListenableBuilder(
          listenable: appdata.settings,
          builder: (context, _) {
            final tapToTurnPages = settingValue('enableTapToTurnPages') == true;
            final oneHandedMode = settingValue('oneHandedMode') == true;
            return SliverMainAxisGroup(
              slivers: [
                SwitchSetting(
                  entry: SettingEntry.enableTapToTurnPages,
                  settingKey: "enableTapToTurnPages",
                  onChanged: () =>
                      widget.onChanged?.call('enableTapToTurnPages'),
                  comicId: isEnabledSpecificSettings ? comicId : null,
                  comicSource: isEnabledSpecificSettings ? sourceKey : null,
                  useDeviceSettings: useDeviceSpecificSettings,
                ).toSliver(),
                SwitchSetting(
                  entry: SettingEntry.reverseTapToTurnPages,
                  settingKey: "reverseTapToTurnPages",
                  enabled: tapToTurnPages && !oneHandedMode,
                  onChanged: () =>
                      widget.onChanged?.call('reverseTapToTurnPages'),
                  comicId: isEnabledSpecificSettings ? comicId : null,
                  comicSource: isEnabledSpecificSettings ? sourceKey : null,
                  useDeviceSettings: useDeviceSpecificSettings,
                ).toSliver(),
                SwitchSetting(
                  entry: SettingEntry.oneHandedMode,
                  help:
                      'Tap the edges to go to the next page. Tap the center to toggle the toolbar.'
                          .tl,
                  settingKey: "oneHandedMode",
                  enabled: tapToTurnPages,
                  onChanged: () => widget.onChanged?.call('oneHandedMode'),
                  comicId: isEnabledSpecificSettings ? comicId : null,
                  comicSource: isEnabledSpecificSettings ? sourceKey : null,
                  useDeviceSettings: useDeviceSpecificSettings,
                ).toSliver(),
              ],
            );
          },
        ),
        if (comicId == null)
          SwitchSetting(
            entry: SettingEntry.directOpenComic,
            settingKey: 'directOpenComic',
          ).toSliver(),
        SwitchSetting(
          entry: SettingEntry.enablePageAnimation,
          settingKey: "enablePageAnimation",
          onChanged: () {
            widget.onChanged?.call("enablePageAnimation");
          },
          comicId: isEnabledSpecificSettings ? widget.comicId : null,
          comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        SwitchSetting(
          entry: SettingEntry.enableDoubleTapToZoom,
          settingKey: 'enableDoubleTapToZoom',
          onChanged: () {
            setState(() {});
            widget.onChanged?.call('enableDoubleTapToZoom');
          },
          comicId: isEnabledSpecificSettings ? widget.comicId : null,
          comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        if (App.isAndroid && widget.comicId == null) ...[
          SwitchSetting(
            entry: SettingEntry.interfaceVolumeKeys,
            settingKey: 'interfaceVolumeKeys',
            onChangedImmediately: () => setState(() {}),
          ).toSliver(),
          ...conditionalRow(
            appdata.settings['interfaceVolumeKeys'] == true,
            SwitchSetting(
              entry: SettingEntry.volumeUpLongPressBack,
              settingKey: 'volumeUpLongPressBack',
            ),
          ),
        ],
        if (App.isAndroid)
          SwitchSetting(
            entry: SettingEntry.enableTurnPageByVolumeKey,
            settingKey: 'enableTurnPageByVolumeKey',
            onChanged: () {
              widget.onChanged?.call('enableTurnPageByVolumeKey');
            },
            comicId: isEnabledSpecificSettings ? widget.comicId : null,
            comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
            useDeviceSettings: useDeviceSpecificSettings,
          ).toSliver(),
        SliverAnimatedVisibility(
          visible: isContinuousMode,
          child: SliderSetting(
            entry: SettingEntry.readerScrollSpeed,
            settingsIndex: "readerScrollSpeed",
            interval: 0.1,
            min: 0.5,
            max: 3,
            onChanged: () {
              widget.onChanged?.call("readerScrollSpeed");
            },
            comicId: isEnabledSpecificSettings ? widget.comicId : null,
            comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
            useDeviceSettings: useDeviceSpecificSettings,
          ),
        ),
        SettingPartTitle(
          title: 'Auto Reading'.tl,
          icon: Icons.play_circle_outline,
        ),
        SliderSetting(
          entry: SettingEntry.autoPageTurningInterval,
          settingsIndex: "autoPageTurningInterval",
          interval: 1,
          min: 1,
          max: 20,
          valueFormatter: (value) =>
              '@seconds s'.tlParams({'seconds': value.toInt()}),
          onChanged: () {
            setState(() {});
            widget.onChanged?.call("autoPageTurningInterval");
          },
          comicId: isEnabledSpecificSettings ? widget.comicId : null,
          comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        SwitchSetting(
          entry: SettingEntry.autoReadingSkipUnavailableImages,
          settingKey: 'autoReadingSkipUnavailableImages',
          onChanged: () {
            setState(() {});
            widget.onChanged?.call('autoReadingSkipUnavailableImages');
          },
          comicId: isEnabledSpecificSettings ? widget.comicId : null,
          comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        ...conditionalRow(
          settingValue('autoReadingSkipUnavailableImages') == true,
          SliderSetting(
            entry: SettingEntry.autoReadingImageWaitSeconds,
            settingsIndex: 'autoReadingImageWaitSeconds',
            interval: 1,
            min: 1,
            max: 60,
            valueFormatter: (value) =>
                '@seconds s'.tlParams({'seconds': value.toInt()}),
            onChanged: () =>
                widget.onChanged?.call('autoReadingImageWaitSeconds'),
            comicId: isEnabledSpecificSettings ? widget.comicId : null,
            comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
            useDeviceSettings: useDeviceSpecificSettings,
          ),
        ),
        if (App.isMobile)
          SwitchSetting(
            entry: SettingEntry.autoReadingKeepScreenOn,
            settingKey: 'autoReadingKeepScreenOn',
            onChanged: () => widget.onChanged?.call('autoReadingKeepScreenOn'),
            comicId: isEnabledSpecificSettings ? widget.comicId : null,
            comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
            useDeviceSettings: useDeviceSpecificSettings,
          ).toSliver(),
        SettingPartTitle(title: 'Display'.tl, icon: Icons.monitor_outlined),
        SwitchSetting(
          entry: SettingEntry.showPageNumberInReader,
          settingKey: "showPageNumberInReader",
          onChanged: () {
            widget.onChanged?.call("showPageNumberInReader");
          },
          comicId: isEnabledSpecificSettings ? widget.comicId : null,
          comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        SwitchSetting(
          entry: SettingEntry.enableClockAndBatteryInfoInReader,
          settingKey: "enableClockAndBatteryInfoInReader",
          onChanged: () {
            widget.onChanged?.call("enableClockAndBatteryInfoInReader");
          },
          comicId: isEnabledSpecificSettings ? widget.comicId : null,
          comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        SwitchSetting(
          entry: SettingEntry.showSystemStatusBar,
          settingKey: "showSystemStatusBar",
          onChangedImmediately: () {
            widget.onChanged?.call("showSystemStatusBar");
          },
          comicId: isEnabledSpecificSettings ? widget.comicId : null,
          comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        SwitchSetting(
          entry: SettingEntry.showImagePixelDimensions,
          settingKey: 'showImagePixelDimensions',
          onChanged: () => widget.onChanged?.call('showImagePixelDimensions'),
          comicId: isEnabledSpecificSettings ? widget.comicId : null,
          comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        ReaderBrightnessControl(
          enabled: settingValue('readerBrightnessEnabled') == true,
          brightness: settingValue('readerBrightness'),
          onEnabledChanged: (enabled) {
            appdata.settings.setActiveReaderSetting(
              widget.comicId,
              widget.comicSource,
              'readerBrightnessEnabled',
              enabled,
            );
            setState(() {});
            appdata.saveData();
            widget.onChanged?.call('readerBrightnessEnabled');
          },
          onBrightnessChanged: (brightness) {
            appdata.settings.setActiveReaderSetting(
              widget.comicId,
              widget.comicSource,
              'readerBrightness',
              brightness,
            );
            setState(() {});
            widget.onChanged?.call('readerBrightness');
          },
          onBrightnessChangeEnd: (_) {
            appdata.saveData();
          },
        ).markSetting(context, SettingEntry.readerBrightness).toSliver(),
        SwitchSetting(
          entry: SettingEntry.eInkRefreshEnabled,
          help:
              "Use a grayscale interface and reduce animations. Page flashes apply only in gallery modes."
                  .tl,
          settingKey: "eInkRefreshEnabled",
          onChanged: () {
            setState(() {});
            widget.onChanged?.call("eInkRefreshEnabled");
          },
          comicId: isEnabledSpecificSettings ? widget.comicId : null,
          comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        SliverAnimatedVisibility(
          visible: settingValue('eInkRefreshEnabled') == true,
          child: Column(
            children: [
              SliderSetting(
                entry: SettingEntry.eInkRefreshDuration,
                settingsIndex: "eInkRefreshDuration",
                interval: 100,
                min: 100,
                max: 1500,
                valueFormatter: (value) => '${value.toInt()} ms',
                onChanged: () {
                  widget.onChanged?.call("eInkRefreshDuration");
                },
                comicId: isEnabledSpecificSettings ? widget.comicId : null,
                comicSource: isEnabledSpecificSettings
                    ? widget.comicSource
                    : null,
                useDeviceSettings: useDeviceSpecificSettings,
              ),
              SliderSetting(
                entry: SettingEntry.eInkRefreshInterval,
                settingsIndex: "eInkRefreshInterval",
                interval: 1,
                min: 1,
                max: 10,
                valueFormatter: (value) => value.toInt().toString(),
                onChanged: () {
                  widget.onChanged?.call("eInkRefreshInterval");
                },
                comicId: isEnabledSpecificSettings ? widget.comicId : null,
                comicSource: isEnabledSpecificSettings
                    ? widget.comicSource
                    : null,
                useDeviceSettings: useDeviceSpecificSettings,
              ),
              SelectSetting(
                entry: SettingEntry.eInkRefreshStyle,
                settingKey: "eInkRefreshStyle",
                optionTranslation: {
                  "black": "Black".tl,
                  "white": "White".tl,
                  "whiteThenBlack": "White then black".tl,
                },
                onChanged: () {
                  widget.onChanged?.call("eInkRefreshStyle");
                },
                comicId: isEnabledSpecificSettings ? widget.comicId : null,
                comicSource: isEnabledSpecificSettings
                    ? widget.comicSource
                    : null,
                useDeviceSettings: useDeviceSpecificSettings,
              ),
            ],
          ),
        ),
        SettingPartTitle(title: 'Chapters'.tl, icon: Icons.comment_outlined),
        SwitchSetting(
          entry: SettingEntry.showChapterDividers,
          settingKey: 'showChapterDividers',
          comicId: isEnabledSpecificSettings ? comicId : null,
          comicSource: isEnabledSpecificSettings ? sourceKey : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        if (comicId == null)
          SwitchSetting(
            entry: SettingEntry.reverseChapterOrder,
            settingKey: "reverseChapterOrder",
            onChanged: () {
              widget.onChanged?.call("reverseChapterOrder");
            },
          ).toSliver(),
        SwitchSetting(
          entry: SettingEntry.showChapterComments,
          settingKey: "showChapterComments",
          onChanged: () {
            if (settingValue('showChapterComments') != true) {
              appdata.settings.setActiveReaderSetting(
                comicId,
                sourceKey,
                'showChapterCommentsAtEnd',
                false,
              );
              appdata.saveData();
            }
            setState(() {});
            widget.onChanged?.call('showChapterComments');
          },
          comicId: isEnabledSpecificSettings ? widget.comicId : null,
          comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        SliverAnimatedVisibility(
          visible:
              isHorizontalGalleryMode &&
              settingValue('showChapterComments') == true,
          child: SwitchSetting(
            entry: SettingEntry.showChapterCommentsAtEnd,
            settingKey: "showChapterCommentsAtEnd",
            onChanged: () {
              widget.onChanged?.call("showChapterCommentsAtEnd");
            },
            comicId: isEnabledSpecificSettings ? widget.comicId : null,
            comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
            useDeviceSettings: useDeviceSpecificSettings,
          ),
        ),
        SettingPartTitle(
          title: 'Compare page enhancements'.tl,
          icon: Icons.auto_fix_high_outlined,
        ),
        SwitchListTile(
          title: Text(SettingEntry.srEnabled.title),
          subtitle: Text(
            'Automatically upscale visible pages. Use the reader toolbar to compare or turn it off.'
                .tl,
          ),
          value: aiEnabled,
          onChanged: (value) {
            appdata.settings.setActiveReaderSetting(
              comicId,
              sourceKey,
              'srEnabled',
              value,
            );
            appdata.saveData();
            enhancementChanged('srEnabled');
          },
        ).markSetting(context, SettingEntry.srEnabled).toSliver(),
        PopupWindowSetting(
          entry: SettingEntry.srEngine,
          subtitle: builtIn
              ? '@engine · No download needed'.tlParams({
                  'engine': SrEngines.name(_engine),
                })
              : 'Switch to a built-in model'.tl,
          builder: () => const BuiltInModelPicker(),
        ).toSliver(),
        if (ExternalCliImageEnhancer.supported)
          ExpansionTile(
            title: Text(SettingEntry.srExternalTools.title),
            subtitle: Text(
              builtIn ? 'waifu2x · Real-CUGAN' : SrEngines.name(_engine),
            ),
            initiallyExpanded: !builtIn,
            children: [
              EnhancementToolSettings(
                changed: (key) {
                  if (key != 'srEngine') enhancementChanged(key);
                },
                preset: quality.preset,
                family: quality.packageFamily,
                waifuFamily: quality.waifuPackageFamily,
                enabled: aiEnabled,
              ),
            ],
          ).markSetting(context, SettingEntry.srExternalTools).toSliver(),
        if (aiEnabled) ...[
          SwitchSetting(
            entry: SettingEntry.srOnDemand,
            help:
                'Keep the original when it already fits the screen. Zoom in or select AI 2× to upscale it. Smaller pages are still processed automatically.'
                    .tl,
            settingKey: 'srOnDemand',
            comicId: isEnabledSpecificSettings ? comicId : null,
            comicSource: isEnabledSpecificSettings ? sourceKey : null,
            useDeviceSettings: useDeviceSpecificSettings,
            onChangedImmediately: () => enhancementChanged('srOnDemand'),
          ).toSliver(),
          SelectSetting(
            entry: SettingEntry.srQuality,
            settingKey: 'srQuality',
            help:
                'Original detail preserves screen tones. Balanced adds mild sharpening. Enhanced clarity emphasizes text and lines. Scan restoration reduces noise. Custom lets you adjust each option.'
                    .tl,
            optionTranslation: SrQuality.labels.map(
              (k, v) => MapEntry(k, v.tl),
            ),
            comicId: isEnabledSpecificSettings ? comicId : null,
            comicSource: isEnabledSpecificSettings ? sourceKey : null,
            useDeviceSettings: useDeviceSpecificSettings,
            onChanged: () => enhancementChanged('srQuality'),
          ).toSliver(),
          if (quality.name == 'balanced' || quality.name == 'custom')
            SelectSetting(
              entry: SettingEntry.srPreset,
              settingKey: 'srPreset',
              optionTranslation: {
                'mangaLine': 'Line art and screen tones'.tl,
                'colorWebtoon': 'Color webtoons'.tl,
                'legacyScan': 'Low-resolution scans'.tl,
              },
              comicId: isEnabledSpecificSettings ? comicId : null,
              comicSource: isEnabledSpecificSettings ? sourceKey : null,
              useDeviceSettings: useDeviceSpecificSettings,
              onChanged: () => enhancementChanged('srPreset'),
            ).toSliver(),
          if (quality.name == 'custom') ...[
            if (_engine == 'waifu2x' &&
                appdata.settings['srWaifu2xModels'] == '')
              SelectSetting(
                entry: SettingEntry.srWaifu2xFamily,
                settingKey: 'srWaifu2xFamily',
                help:
                    'Auto prefers CUNet. Choose UpConv Anime for illustrations or UpConv Photo for photographs. Applies to this device.'
                        .tl,
                optionTranslation: {
                  'auto': 'Auto'.tl,
                  'models-cunet': 'CUNet',
                  'models-upconv_7_anime_style_art_rgb': 'UpConv Anime'.tl,
                  'models-upconv_7_photo': 'UpConv Photo'.tl,
                },
                onChanged: () => enhancementChanged('srWaifu2xFamily'),
              ).toSliver(),
            if (_engine == 'realcugan' &&
                appdata.settings['srRealcuganModels'] == '')
              SelectSetting(
                entry: SettingEntry.srModelFamily,
                settingKey: 'srModelFamily',
                help:
                    'SE supports all presets. Pro supports line art and color. Nose supports line art only. Applies to this device.'
                        .tl,
                optionTranslation: {
                  'auto': 'Auto'.tl,
                  for (final entry in const {
                    'models-se': 'SE',
                    'models-pro': 'Pro',
                    'models-nose': 'Nose',
                  }.entries)
                    if (realcuganPresets[entry.key]!.contains(quality.preset))
                      entry.key: entry.value
                    else if (entry.key == appdata.settings['srModelFamily'])
                      entry.key: 'Auto for this preset'.tl,
                },
                onChanged: () => enhancementChanged('srModelFamily'),
              ).toSliver(),
            SliderSetting(
              entry: SettingEntry.srSharpness,
              settingsIndex: 'srSharpness',
              min: 0,
              max: 100,
              interval: 5,
              comicId: isEnabledSpecificSettings ? comicId : null,
              comicSource: isEnabledSpecificSettings ? sourceKey : null,
              useDeviceSettings: useDeviceSpecificSettings,
              onCommit: (value) async {
                appdata.settings.setActiveReaderSetting(
                  comicId,
                  sourceKey,
                  'srSharpness',
                  value.round(),
                );
                enhancementChanged('srSharpness');
                await appdata.saveData();
              },
            ).toSliver(),
          ],
          EnhancementCacheLimitSetting(
            onChanged: () => setState(() {}),
          ).toSliver(),
        ],
        SettingPartTitle(title: 'Image'.tl, icon: Icons.image_outlined),
        SliderSetting(
          entry: SettingEntry.preloadImageCount,
          settingsIndex: "preloadImageCount",
          interval: 1,
          min: 1,
          max: 16,
          comicId: isEnabledSpecificSettings ? widget.comicId : null,
          comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        CallbackSetting(
              title: SettingEntry.customImageProcessing.title,
              callback: openImageProcessing,
              actionTitle: "Edit".tl,
            )
            .markSetting(
              context,
              SettingEntry.customImageProcessing,
              open: openImageProcessing,
            )
            .toSliver(),
      ], sliverRows: true),
    );
  }
}

class _CustomImageProcessing extends StatefulWidget {
  const _CustomImageProcessing();

  @override
  State<_CustomImageProcessing> createState() => __CustomImageProcessingState();
}

class __CustomImageProcessingState extends State<_CustomImageProcessing> {
  var current = '';

  @override
  void initState() {
    super.initState();
    current = appdata.settings['customImageProcessing'];
  }

  @override
  void dispose() {
    if (appdata.settings['customImageProcessing'] != current) {
      appdata.settings['customImageProcessing'] = current;
      appdata.saveData();
    }
    super.dispose();
  }

  int resetKey = 0;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: Appbar(
        title: Text("Custom Image Processing".tl),
        actions: [
          TextButton(
            style: actionButtonStyle,
            onPressed: () => showConfirmDialog(
              context: context,
              title: 'Reset'.tl,
              content: 'Restore the default image processing script?'.tl,
              confirmText: 'Reset',
              onConfirm: () async {
                setState(() {
                  current = defaultCustomImageProcessing;
                  appdata.settings['customImageProcessing'] = current;
                  resetKey++;
                });
                await appdata.saveData();
              },
            ),
            child: Text("Reset".tl),
          ),
        ],
      ),
      body: Column(
        children: [
          SwitchSetting(
            entry: SettingEntry.enableCustomImageProcessing,
            settingKey: "enableCustomImageProcessing",
          ),
          Expanded(
            child: Container(
              margin: EdgeInsets.all(8),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: context.colorScheme.outlineVariant),
              ),
              child: SizedBox.expand(
                child: CodeEditor(
                  key: ValueKey(resetKey),
                  initialValue: appdata.settings['customImageProcessing'],
                  onChanged: (value) {
                    current = value;
                  },
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
