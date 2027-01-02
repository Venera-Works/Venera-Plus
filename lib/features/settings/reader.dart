import 'package:flutter/material.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/code.dart';
import 'package:venera_plus/components/layout.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/components/setting_tile.dart';
import 'package:venera_plus/features/comic_widgets/chapter_order.dart';
import 'package:venera_plus/features/reader/brightness.dart';
import 'package:venera_plus/features/settings/setting_components.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';

enum _TapMode {
  off('Off'),
  follow('Follow reading direction'),
  reverse('Reverse direction'),
  oneHanded('One-handed mode');

  const _TapMode(this.label);
  final String label;
}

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
    final editingScope = isEnabledSpecificSettings
        ? 'Editing settings for this comic'.tl
        : useDeviceSpecificSettings
        ? 'Editing settings for this device'.tl
        : 'Editing global defaults'.tl;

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

    final effectiveReaderMode = comicId != null && sourceKey != null
        ? appdata.settings.resolveReaderMode(comicId, sourceKey)
        : settingValue('readerMode') as String;
    bool visible(SettingEntry entry) =>
        entry.readerVisible(mode: effectiveReaderMode, value: settingValue);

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
              SettingPartTitle(
                title: 'Settings scope'.tl,
                icon: Icons.devices_outlined,
              ),
              SwitchListTile(
                title: Text("Enable comic specific settings".tl),
                subtitle: Text(editingScope),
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
              if (!isEnabledSpecificSettings && comicModeOverride != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                  child: Text(
                    'This comic still has its own reading mode. Choose Follow default to clear it.'
                        .tl,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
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
              SettingPartTitle(
                title: 'Settings scope'.tl,
                icon: Icons.devices_outlined,
              ),
              SwitchListTile(
                title: Text(SettingEntry.deviceSettings.title),
                subtitle: Text(editingScope),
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
          visible: visible(SettingEntry.readerScreenPicNumberForLandscape),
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
          visible: visible(SettingEntry.readerScreenPicNumberForPortrait),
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
          visible: visible(SettingEntry.showSingleImageOnFirstPage),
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
        SliverAnimatedVisibility(
          visible: visible(SettingEntry.splitDualPage),
          child: SwitchSetting(
            entry: SettingEntry.splitDualPage,
            help:
                'In Gallery, only orientations set to one image per screen are split. Vertical Continuous and Waterfall also support splitting.'
                    .tl,
            settingKey: 'splitDualPage',
            onChangedImmediately: () => setState(() {}),
            onChanged: () => widget.onChanged?.call('splitDualPage'),
            comicId: isEnabledSpecificSettings ? comicId : null,
            comicSource: isEnabledSpecificSettings ? sourceKey : null,
            useDeviceSettings: useDeviceSpecificSettings,
          ),
        ),
        SliverAnimatedVisibility(
          visible: visible(SettingEntry.splitDualPageInvert),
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
        SliverAnimatedVisibility(
          visible: visible(SettingEntry.limitImageWidth),
          child: SwitchSetting(
            entry: SettingEntry.limitImageWidth,
            settingKey: 'limitImageWidth',
            onChanged: () => widget.onChanged?.call('limitImageWidth'),
            comicId: isEnabledSpecificSettings ? comicId : null,
            comicSource: isEnabledSpecificSettings ? sourceKey : null,
            useDeviceSettings: useDeviceSpecificSettings,
          ),
        ),
        SliverAnimatedVisibility(
          visible: visible(SettingEntry.readerSideMargin),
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
            // 与阅读器手势的判断顺序一致，兼容旧设置中同时开启的选项。
            final mode = settingValue('enableTapToTurnPages') != true
                ? _TapMode.off
                : settingValue('oneHandedMode') == true
                ? _TapMode.oneHanded
                : settingValue('reverseTapToTurnPages') == true
                ? _TapMode.reverse
                : _TapMode.follow;
            return LayoutBuilder(
              builder: (context, constraints) => Select(
                title: SettingTitle(
                  title: SettingEntry.enableTapToTurnPages.title,
                  help:
                      'In one-handed mode, tap any edge to go to the next page or the center to toggle the toolbar.'
                          .tl,
                ),
                compact: constraints.maxWidth < 450,
                current: mode.label.tl,
                values: [for (final value in _TapMode.values) value.label.tl],
                selectedIndex: mode.index,
                minWidth: 64,
                onTap: (index) {
                  final selected = _TapMode.values[index];
                  if (mode == selected) return;
                  for (final entry in {
                    'enableTapToTurnPages': selected != _TapMode.off,
                    if (selected != _TapMode.off) ...{
                      'reverseTapToTurnPages': selected == _TapMode.reverse,
                      'oneHandedMode': selected == _TapMode.oneHanded,
                    },
                  }.entries) {
                    appdata.settings.setActiveReaderSetting(
                      comicId,
                      sourceKey,
                      entry.key,
                      entry.value,
                    );
                  }
                  appdata.saveData();
                  widget.onChanged?.call('enableTapToTurnPages');
                },
              ),
            );
          },
        ).markSetting(context, SettingEntry.enableTapToTurnPages).toSliver(),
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
          visible: visible(SettingEntry.readerScrollSpeed),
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
          onChangedImmediately: () => setState(() {}),
          onChanged: () =>
              widget.onChanged?.call('autoReadingSkipUnavailableImages'),
          comicId: isEnabledSpecificSettings ? widget.comicId : null,
          comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        ...conditionalRow(
          visible(SettingEntry.autoReadingImageWaitSeconds),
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
        SettingPartTitle(title: 'Chapters'.tl, icon: Icons.comment_outlined),
        SliverAnimatedVisibility(
          visible: visible(SettingEntry.showChapterDividers),
          child: SwitchSetting(
            entry: SettingEntry.showChapterDividers,
            settingKey: 'showChapterDividers',
            comicId: isEnabledSpecificSettings ? comicId : null,
            comicSource: isEnabledSpecificSettings ? sourceKey : null,
            useDeviceSettings: useDeviceSpecificSettings,
          ),
        ),
        if (comicId == null)
          ListenableBuilder(
            listenable: appdata.settings,
            builder: (context, _) {
              final current = ChapterListOrder.current;
              return LayoutBuilder(
                builder: (context, constraints) => Select(
                  title: SettingTitle(
                    title: SettingEntry.reverseChapterOrder.title,
                    help:
                        'Chapter order applies to all comics in both comic details and the reader.'
                            .tl,
                  ),
                  compact: constraints.maxWidth < 450,
                  current: current.label.tl,
                  values: [
                    for (final order in ChapterListOrder.values) order.label.tl,
                  ],
                  selectedIndex: current.index,
                  minWidth: 64,
                  onTap: (index) {
                    ChapterListOrder.values[index].save();
                    widget.onChanged?.call('reverseChapterOrder');
                  },
                ),
              );
            },
          ).markSetting(context, SettingEntry.reverseChapterOrder).toSliver(),
        SwitchSetting(
          entry: SettingEntry.showChapterComments,
          settingKey: "showChapterComments",
          onChangedImmediately: () => setState(() {}),
          onChanged: () => widget.onChanged?.call('showChapterComments'),
          comicId: isEnabledSpecificSettings ? widget.comicId : null,
          comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        SliverAnimatedVisibility(
          visible: visible(SettingEntry.showChapterCommentsAtEnd),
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
              help:
                  'Image processing applies to all comics, even when using separate reader settings.'
                      .tl,
              callback: openImageProcessing,
              actionTitle: "Edit".tl,
            )
            .markSetting(
              context,
              SettingEntry.customImageProcessing,
              open: openImageProcessing,
            )
            .toSliver(),
        SettingPartTitle(title: 'E-Ink'.tl, icon: Icons.tonality_outlined),
        SwitchSetting(
          entry: SettingEntry.eInkRefreshEnabled,
          help:
              "Use a grayscale interface and reduce animations. Page flashes apply only in gallery modes."
                  .tl,
          settingKey: "eInkRefreshEnabled",
          onChangedImmediately: () => setState(() {}),
          onChanged: () => widget.onChanged?.call('eInkRefreshEnabled'),
          comicId: isEnabledSpecificSettings ? widget.comicId : null,
          comicSource: isEnabledSpecificSettings ? widget.comicSource : null,
          useDeviceSettings: useDeviceSpecificSettings,
        ).toSliver(),
        SliverAnimatedVisibility(
          visible: visible(SettingEntry.eInkRefreshInterval),
          child: SliderSetting(
            entry: SettingEntry.eInkRefreshInterval,
            settingsIndex: "eInkRefreshInterval",
            interval: 1,
            min: 1,
            max: 10,
            valueFormatter: (value) =>
                (value == 1 ? '@pages page' : '@pages pages').tlParams({
                  'pages': value.toInt(),
                }),
            onChanged: () {
              widget.onChanged?.call("eInkRefreshInterval");
            },
            comicId: isEnabledSpecificSettings ? comicId : null,
            comicSource: isEnabledSpecificSettings ? sourceKey : null,
            useDeviceSettings: useDeviceSpecificSettings,
          ),
        ),
        SliverAnimatedVisibility(
          visible: visible(SettingEntry.eInkRefreshDuration),
          child: SliderSetting(
            entry: SettingEntry.eInkRefreshDuration,
            settingsIndex: "eInkRefreshDuration",
            interval: 100,
            min: 100,
            max: 1500,
            valueFormatter: (value) => '${value.toInt()} ms',
            onChanged: () {
              widget.onChanged?.call("eInkRefreshDuration");
            },
            comicId: isEnabledSpecificSettings ? comicId : null,
            comicSource: isEnabledSpecificSettings ? sourceKey : null,
            useDeviceSettings: useDeviceSpecificSettings,
          ),
        ),
        SliverAnimatedVisibility(
          visible: visible(SettingEntry.eInkRefreshStyle),
          child: SelectSetting(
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
            comicId: isEnabledSpecificSettings ? comicId : null,
            comicSource: isEnabledSpecificSettings ? sourceKey : null,
            useDeviceSettings: useDeviceSpecificSettings,
          ),
        ),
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
