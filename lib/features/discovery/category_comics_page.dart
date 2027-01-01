import "package:flutter/material.dart";
import "package:venera_plus/components/appbar.dart";
import "package:venera_plus/components/loading.dart";
import "package:venera_plus/components/select.dart";
import "package:venera_plus/features/comic_widgets/comic_widgets.dart";
import "package:venera_plus/features/comic_source/comic_source.dart";
import "package:venera_plus/foundation/context.dart";
import "package:venera_plus/foundation/translations.dart";
import "package:venera_plus/foundation/widget_utils.dart";

class CategoryComicsPage extends StatefulWidget {
  const CategoryComicsPage({
    required this.category,
    this.param,
    required this.categoryKey,
    this.options,
    super.key,
  });

  final String category;

  final String? param;

  final String categoryKey;

  final List<String>? options;

  @override
  State<CategoryComicsPage> createState() => _CategoryComicsPageState();
}

class _CategoryComicsPageState extends State<CategoryComicsPage> {
  late final CategoryComicsData data;
  late List<CategoryComicsOptions>? options;
  late final CategoryOptionsLoader? optionsLoader;
  late List<String> optionsValue;
  late String sourceKey;
  String? error;
  bool _loadingOptions = false;

  void findData() {
    for (final source in ComicSource.all()) {
      if (source.categoryData?.key == widget.categoryKey) {
        if (source.categoryComicsData == null) {
          throw "The comic source ${source.name} does not support category comics";
        }
        data = source.categoryComicsData!;
        if (data.options != null) {
          options = data.options!.where((element) {
            if (element.notShowWhen.contains(widget.category)) {
              return false;
            } else if (element.showWhen != null) {
              return element.showWhen!.contains(widget.category);
            }
            return true;
          }).toList();
        } else {
          options = null;
        }
        if (data.optionsLoader != null) {
          optionsLoader = data.optionsLoader;
          loadOptions();
        }
        resetOptionsValue();
        sourceKey = source.key;
        return;
      }
    }
    throw "${widget.categoryKey} Not found";
  }

  void resetOptionsValue() {
    if (options == null) return;
    var defaultOptionsValue = options!
        .map((e) => e.options.keys.first)
        .toList();
    if (optionsValue.length != options!.length) {
      var newOptionsValue = List<String>.filled(options!.length, "");
      for (var i = 0; i < options!.length; i++) {
        newOptionsValue[i] =
            optionsValue.elementAtOrNull(i) ?? defaultOptionsValue[i];
      }
      optionsValue = newOptionsValue;
    }
  }

  void loadOptions() async {
    if (!mounted || _loadingOptions) return;
    setState(() {
      _loadingOptions = true;
      error = null;
    });
    final res = await optionsLoader!(widget.category, widget.param);
    if (!mounted) return;
    setState(() {
      _loadingOptions = false;
      if (res.error) {
        error = res.errorMessage ?? 'Error'.tl;
      } else {
        options = res.data;
        resetOptionsValue();
      }
    });
  }

  @override
  void initState() {
    super.initState();
    if (widget.options != null) {
      optionsValue = widget.options!;
    } else {
      optionsValue = [];
    }
    findData();
  }

  @override
  Widget build(BuildContext context) {
    var topPadding = context.padding.top + 56.0;

    Widget body;

    if (error != null) {
      body = NetworkError(message: error!, retry: loadOptions);
    } else if (options == null) {
      body = const Center(child: CircularProgressIndicator());
    } else {
      body = ComicList(
        key: Key(widget.category + optionsValue.toString()),
        errorLeading: buildOptions().paddingTop(topPadding),
        leadingSliver: buildOptions().paddingTop(topPadding).toSliver(),
        loadPage: (i) =>
            data.load(widget.category, widget.param, optionsValue, i),
      );
    }

    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: Appbar(title: Text(widget.category)),
      body: body,
    );
  }

  Widget buildOptionItem(
    String text,
    String value,
    int group,
    BuildContext context,
  ) {
    return OptionChip(
      text: text.ts(sourceKey),
      isSelected: value == optionsValue[group],
      onTap: () {
        if (value == optionsValue[group]) return;
        setState(() {
          optionsValue[group] = value;
        });
      },
    );
  }

  Widget buildOptions() {
    List<Widget> children = [];
    var group = 0;
    for (var optionList in options!) {
      if (optionList.label.isNotEmpty) {
        children.add(
          Padding(
            padding: const EdgeInsets.only(bottom: 8.0, left: 4.0),
            child: Text(
              optionList.label.ts(sourceKey),
              style: context.modernTheme == null
                  ? const TextStyle(fontSize: 14, fontWeight: FontWeight.bold)
                  : Theme.of(context).textTheme.titleSmall,
            ),
          ),
        );
      }
      if (optionList.options.length <= 8) {
        children.add(
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (var option in optionList.options.entries)
                buildOptionItem(option.value.tl, option.key, group, context),
            ],
          ),
        );
      } else {
        final g = group;
        final keys = optionList.options.keys.toList(growable: false);
        children.add(
          Select(
            current: optionList.options[optionsValue[g]]?.ts(sourceKey),
            values: optionList.options.values
                .map((label) => label.ts(sourceKey))
                .toList(growable: false),
            selectedIndex: keys.indexOf(optionsValue[g]),
            onTap: (i) {
              final key = keys[i];
              if (key == optionsValue[g]) return;
              setState(() {
                optionsValue[g] = key;
              });
            },
          ),
        );
      }
      if (options!.last != optionList) {
        children.add(const SizedBox(height: 8));
      }
      group++;
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [...children, const Divider()],
    ).paddingLeft(8).paddingRight(8);
  }
}
