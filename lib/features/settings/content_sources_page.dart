import 'package:flutter/material.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

enum ContentSourceSection { websites, cloudLibraries }

class ContentSourcesPage extends StatefulWidget {
  const ContentSourcesPage({
    super.key,
    this.initialAccountId,
    this.initialSection = ContentSourceSection.websites,
  });

  final String? initialAccountId;
  final ContentSourceSection initialSection;

  @override
  State<ContentSourcesPage> createState() => _ContentSourcesPageState();
}

class _ContentSourcesPageState extends State<ContentSourcesPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(
      length: 2,
      initialIndex: widget.initialAccountId == null
          ? widget.initialSection.index
          : ContentSourceSection.cloudLibraries.index,
      vsync: this,
    );
    if (widget.initialAccountId != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          showRemoteLibraryEditor(
            context,
            initialAccountId: widget.initialAccountId,
          );
        }
      });
    }
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final storage = RemoteStorageAccounts.instance;
    return ListenableBuilder(
      listenable: _tabController,
      builder: (context, body) {
        final showingCloudLibraries =
            _tabController.index == ContentSourceSection.cloudLibraries.index;
        return Scaffold(
          appBar: Appbar(
            title: Text('Sources'.tl),
            leading: Navigator.of(context).canPop()
                ? null
                : AppbarLeadingScope.maybeOf(context) ?? const SizedBox(),
            actions: [
              TextButton.icon(
                style: actionButtonStyle,
                key: const Key('add-content-source'),
                onPressed: showingCloudLibraries
                    ? () => showRemoteLibraryEditor(context)
                    : () => showAddWebsiteSource(context),
                icon: const Icon(Icons.add),
                label: Text('Add'.tl),
              ),
            ],
          ),
          floatingActionButton: showingCloudLibraries
              ? FloatingActionButton(
                  heroTag: 'cloud_libraries_fab',
                  tooltip: 'Add Cloud Comic Library'.tl,
                  onPressed: () => showRemoteLibraryEditor(context),
                  child: const Icon(Icons.add),
                )
              : null,
          body: body,
        );
      },
      child: Column(
        children: [
          ListenableBuilder(
            listenable: Listenable.merge([
              ComicSourceManager(),
              storage,
              appdata.settings,
            ]),
            builder: (context, _) {
              final websiteCount = ComicSource.all()
                  .where((source) => source.filePath.isNotEmpty)
                  .length;
              return Material(
                child: AppTabBar(
                  key: const PageStorageKey('content_sources_tabs'),
                  controller: _tabController,
                  tabs: [
                    Tab(
                      child: Text(
                        '${SettingEntry.websites.title} · $websiteCount',
                      ).markSetting(context, SettingEntry.websites),
                    ),
                    Tab(
                      child: Text(
                        '${SettingEntry.cloudLibraries.title} · ${storage.mountableLibraries.length}',
                      ).markSetting(context, SettingEntry.cloudLibraries),
                    ),
                  ],
                ),
              );
            },
          ),
          Expanded(
            child: TabBarView(
              controller: _tabController,
              children: const [
                SmoothCustomScrollView(
                  key: PageStorageKey('content_sources_websites'),
                  slivers: [
                    ComicSourcesSliverList(),
                    SliverPadding(padding: EdgeInsets.only(bottom: 16)),
                  ],
                ),
                SmoothCustomScrollView(
                  key: PageStorageKey('content_sources_remote_libraries'),
                  slivers: [
                    RemoteLibrariesSliver(),
                    SliverPadding(padding: EdgeInsets.only(bottom: 96)),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
