import 'package:flutter/material.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/layout.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/features/settings/logs.dart';
import 'package:venera_plus/features/settings/setting_components.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/js_engine.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';

class AdvancedSettings extends StatelessWidget {
  const AdvancedSettings({super.key});

  @override
  Widget build(BuildContext context) {
    return SmoothCustomScrollView(
      slivers: settingsSlivers(context, [
        SliverAppbar(title: Text('Debugging'.tl)),
        ListTile(
          title: Text(SettingEntry.logs.title),
          trailing: const Icon(Icons.arrow_right),
          onTap: () => context.to(() => const LogsPage()),
        ).markSetting(context, SettingEntry.logs),
        ListTile(
          title: Text(SettingEntry.jsEvaluator.title),
          trailing: const Icon(Icons.arrow_right),
          onTap: () => context.to(() => const _JsEvaluatorPage()),
        ).markSetting(context, SettingEntry.jsEvaluator),
      ]),
    );
  }
}

class _JsEvaluatorPage extends StatefulWidget {
  const _JsEvaluatorPage();

  @override
  State<_JsEvaluatorPage> createState() => _JsEvaluatorPageState();
}

class _JsEvaluatorPageState extends State<_JsEvaluatorPage> {
  final _controller = TextEditingController();
  var _result = '';

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      child: SmoothCustomScrollView(
        slivers: [
          SliverAppbar(title: Text('JS Evaluator'.tl)),
          SliverToBoxAdapter(
            child: PageContent(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: ModernPanel(
                  margin: EdgeInsets.zero,
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        height: 200,
                        child: TextField(
                          controller: _controller,
                          maxLines: null,
                          expands: true,
                          textAlign: TextAlign.start,
                          textAlignVertical: TextAlignVertical.top,
                          decoration: InputDecoration(
                            border: context.modernTheme == null
                                ? const OutlineInputBorder()
                                : null,
                            contentPadding: const EdgeInsets.all(8),
                          ),
                        ),
                      ),
                      TextButton(
                        style: context.modernTheme == null
                            ? actionButtonStyle
                            : null,
                        onPressed: () {
                          String result;
                          try {
                            result = JsEngine()
                                .runCode(_controller.text, '<debug>')
                                .toString();
                          } catch (error) {
                            result = error.toString();
                          }
                          setState(() => _result = result);
                        },
                        child: Text('Run'.tl),
                      ).toAlign(Alignment.centerRight),
                      Text(
                        'Result'.tl,
                        style: context.modernTheme == null
                            ? const TextStyle(fontSize: 16)
                            : Theme.of(context).textTheme.titleSmall,
                      ),
                      const SizedBox(height: 8),
                      Container(
                        height: 200,
                        decoration: BoxDecoration(
                          border: context.modernTheme == null
                              ? Border.all(color: context.colorScheme.outline)
                              : null,
                          color: context.modernTheme == null
                              ? null
                              : context.colorScheme.surfaceContainer,
                          borderRadius: BorderRadius.circular(
                            context.modernTheme?.controlRadius ?? 4,
                          ),
                        ),
                        child: SingleChildScrollView(
                          child: SelectableText(
                            _result,
                          ).paddingAll(context.modernTheme == null ? 4 : 12),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
