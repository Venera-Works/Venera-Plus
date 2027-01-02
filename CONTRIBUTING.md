# 贡献指南

English version: [CONTRIBUTING.en.md](CONTRIBUTING.en.md)

感谢你关注 VeneraPlus。本项目只维护阅读器本体，不维护、提供或排查任何漫画源。

## 可以提交什么

- 可在不依赖特定源站或具体作品的情况下复现的阅读器缺陷。
- 阅读模式、本地漫画、WebDAV、归档、同步、设置、平台构建和文档改进。
- 有清晰使用场景、实现边界和验证方式的功能建议。

## 不要提交什么

不要提交源站内容、搜索结果、具体作品可用性、章节缺失、图片可用性或版权问题。此类问题应反馈给对应扩展、源站或网络服务提供者。

## 开发要求

先使用仓库指定的 Flutter 版本，并从锁文件解析依赖：

```bash
flutter pub get --enforce-lockfile
```

提交前至少运行：

```bash
python .github/scripts/check_structure_imports.py
python -m unittest discover -s .github/scripts/tests -p "test_*.py"
dart tool/check_git_dependencies.dart
flutter analyze --no-pub
flutter test --no-pub
git diff --check
```

新增依赖必须说明来源、版本或 commit、使用原因、许可证、上游状态和替代方案。不要提交 `any` 依赖或未固定的 Git 分支。具体规则见[依赖治理](docs/development/dependencies.zh.md)。

提交应保持单一目的，提交信息使用简洁的 Conventional Commits 风格。涉及用户可见行为或仓库维护方式时同步更新 `CHANGELOG.md`。

## Pull Request

请使用 [PR 模板](.github/pull_request_template.md) 说明问题、解决方案和影响范围。涉及数据迁移、发布流程或依赖升级时，必须明确回滚方式。

列出实际执行的测试命令及结果、验证平台、实机验证情况和未验证的功能或平台。请区分当前提交和此前集成版本的验证结果。未执行测试时请说明原因。

安全漏洞请不要公开创建 Issue，参阅[安全政策](SECURITY.md)。参与项目时请遵守[行为准则](CODE_OF_CONDUCT.md)。

### AI 辅助贡献

VeneraPlus 欢迎使用 AI，不限制模型或工具。所有贡献均按相同的质量标准审查。

1. 在 PR 模板中如实勾选最符合本次贡献的一项。即使未使用 AI，或仅用 AI 咨询、分析、翻译或审查，也需要声明。
2. 使用 AI 时，按模型和工具分行填写模型及版本（Model）、编程工具或运行框架（Harness）和具体用途（Usage）。推理强度（Reasoning Effort）选填。模型由工具自动选择时可填 `Auto`，无法获知时可填 `Unknown`。无需提供提示词或对话记录。
3. 无论是否使用 AI，提交者都必须亲自审查并理解变更，能够解释关键实现，并对正确性、安全性、可维护性及许可证合规性负责。完成审查后勾选人工确认。

草稿转为待审查状态时，请补全声明。自动检查只核对声明和人工确认是否填写完整，草稿和 Dependabot 提交的 PR 免检。若披露不完整、验证不足或提交者无法解释关键实现，维护者可要求补充说明、修改或拒绝合并。
