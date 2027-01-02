import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/image.dart';
import 'package:venera_plus/components/layout.dart';
import 'package:venera_plus/components/loading.dart';
import 'package:venera_plus/components/rich_comment_content.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/side_bar.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/image_provider/cached_image.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/foundation/keyword_filter.dart';

KeywordFilter _commentFilter() => KeywordFilter.fromSettings({
  'blockedCommentWords': appdata.settings['blockedCommentWords'],
  'blockedCommentWordRules': appdata.settings['blockedCommentWordRules'],
}, comments: true);

bool shouldBlockComment(Comment comment) =>
    _commentFilter().blocksComment(comment.content);

class CommentsPage extends StatefulWidget {
  const CommentsPage({
    super.key,
    required this.data,
    required this.source,
    this.replyComment,
  });

  final ComicDetails data;

  final ComicSource source;

  final Comment? replyComment;

  @override
  State<CommentsPage> createState() => _CommentsPageState();
}

class _CommentsPageState extends State<CommentsPage> {
  bool _loading = false;
  bool _loadingMore = false;
  List<Comment>? _comments;
  final List<Comment> _allComments = [];
  String? _error;
  String? _loadMoreError;
  int _generation = 0;
  int _page = 1;
  int? maxPage;
  final controller = TextEditingController();
  int _draftRevision = 0;
  bool sending = false;
  Comment? _replyTarget;
  late final FocusNode _focusNode;

  @override
  void initState() {
    super.initState();
    _focusNode = FocusNode();
    var lastText = controller.text;
    controller.addListener(() {
      if (controller.text == lastText) return;
      lastText = controller.text;
      _draftRevision++;
    });
    appdata.settings.addListener(_onKeywordSettingsChanged);
    firstLoad();
  }

  @override
  void didUpdateWidget(CommentsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.replyComment?.id != widget.replyComment?.id) {
      _draftRevision++;
    }
  }

  @override
  void dispose() {
    appdata.settings.removeListener(_onKeywordSettingsChanged);
    _focusNode.dispose();
    controller.dispose();
    super.dispose();
  }

  void _onKeywordSettingsChanged() {
    if (mounted && _comments != null) setState(_filterComments);
  }

  void _filterComments() {
    final filter = _commentFilter();
    _comments = _allComments
        .where((comment) => !filter.blocksComment(comment.content))
        .toList();
  }

  bool get _hasMore => maxPage == null || _page < maxPage!;

  Future<Res<List<Comment>>> _loadComments(int page) async {
    try {
      return await widget.source.commentsLoader!(
        widget.data.comicId,
        widget.data.subId,
        page,
        widget.replyComment?.id,
      );
    } catch (error) {
      return Res.error(error.toString());
    }
  }

  void firstLoad() async {
    if (!mounted || _loading) return;
    _generation++;
    setState(() {
      _loading = true;
      _loadingMore = false;
      _error = null;
      _loadMoreError = null;
      _page = 1;
      maxPage = null;
    });
    final res = await _loadComments(1);
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (res.error) {
        _error = res.errorMessage ?? 'Error'.tl;
      } else {
        _allComments
          ..clear()
          ..addAll(res.data);
        _filterComments();
        maxPage = res.subData;
      }
    });
  }

  void loadMore() async {
    if (!mounted || _loading || _loadingMore || !_hasMore) return;
    final generation = _generation;
    final page = _page + 1;
    _loadingMore = true;
    if (_loadMoreError != null) setState(() => _loadMoreError = null);
    final res = await _loadComments(page);
    if (!mounted || generation != _generation) return;
    setState(() {
      _loadingMore = false;
      if (res.error) {
        _loadMoreError = res.errorMessage ?? 'Error'.tl;
      } else {
        _allComments.addAll(res.data);
        _filterComments();
        _page = page;
        if (maxPage == null && res.data.isEmpty) {
          maxPage = _page;
        }
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      resizeToAvoidBottomInset: false,
      appBar: Appbar(title: Text("Comments".tl), style: AppbarStyle.shadow),
      body: PageContent(child: buildBody(context)),
    );
  }

  Widget buildBody(BuildContext context) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    } else if (_error != null) {
      return NetworkError(
        message: _error!,
        retry: firstLoad,
        withAppbar: false,
      );
    } else {
      var showAvatar =
          _comments!.any((e) {
            return e.avatar != null;
          }) ||
          (widget.replyComment?.avatar != null);
      return Column(
        children: [
          Expanded(
            child: SmoothScrollProvider(
              builder: (context, controller, physics) {
                return ListView.builder(
                  controller: controller,
                  physics: physics,
                  primary: false,
                  padding: EdgeInsets.zero,
                  itemCount: _comments!.length + 2,
                  itemBuilder: (context, index) {
                    if (index == 0) {
                      if (widget.replyComment != null) {
                        return Column(
                          children: [
                            _CommentTile(
                              comment: widget.replyComment!,
                              source: widget.source,
                              comic: widget.data,
                              showAvatar: showAvatar,
                              showActions: false,
                            ),
                            const SizedBox(height: 8),
                            Container(
                              alignment: Alignment.centerLeft,
                              padding: const EdgeInsets.all(16),
                              decoration: BoxDecoration(
                                border: Border(
                                  top: BorderSide(
                                    color: context.colorScheme.outlineVariant,
                                    width: 0.6,
                                  ),
                                ),
                              ),
                              child: Text("Replies".tl, style: ts.s18),
                            ),
                          ],
                        );
                      } else {
                        return const SizedBox();
                      }
                    }
                    index--;

                    if (index == _comments!.length) {
                      if (!_hasMore) return const SizedBox.shrink();
                      final error = _loadMoreError;
                      if (error != null) {
                        return Column(
                          children: [
                            Text(
                              error,
                              textAlign: TextAlign.center,
                              maxLines: 3,
                            ),
                            OutlinedButton(
                              onPressed: loadMore,
                              child: Text('Retry'.tl),
                            ),
                          ],
                        ).paddingHorizontal(16).paddingVertical(8);
                      }
                      if (!_loadingMore) {
                        final generation = _generation;
                        final page = _page;
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          if (generation == _generation &&
                              page == _page &&
                              _loadMoreError == null) {
                            loadMore();
                          }
                        });
                      }
                      return const ListLoadingIndicator();
                    }

                    return _CommentTile(
                      comment: _comments![index],
                      source: widget.source,
                      comic: widget.data,
                      showAvatar: showAvatar,
                      onReply:
                          (widget.replyComment != null &&
                              widget.source.replyCommentFunc != null &&
                              _comments![index].id != null)
                          ? () {
                              _setReplyTarget(_comments![index]);
                              _focusNode.requestFocus();
                            }
                          : null,
                    );
                  },
                );
              },
            ),
          ),
          buildBottom(context),
        ],
      );
    }
  }

  void _setReplyTarget(Comment? target) {
    if (_replyTarget?.id == target?.id) return;
    setState(() {
      _replyTarget = target;
      _draftRevision++;
    });
  }

  Future<void> _sendComment() async {
    final text = controller.text;
    if (sending || text.isEmpty) return;
    final revision = _draftRevision;
    final parent = widget.replyComment;
    final reply = widget.source.replyCommentFunc;
    setState(() => sending = true);
    Res<bool> result;
    try {
      if (parent != null && reply != null) {
        result = await reply(
          widget.data.comicId,
          widget.data.subId,
          text,
          parent.id!,
          _replyTarget?.id,
        );
      } else {
        result = await widget.source.sendCommentFunc!(
          widget.data.comicId,
          widget.data.subId,
          text,
          parent?.id,
        );
      }
    } catch (error) {
      result = Res.error(error.toString());
    }
    if (!mounted) return;
    setState(() => sending = false);
    if (result.error) {
      context.showMessage(message: result.errorMessage ?? "Error".tl);
      return;
    }
    // 即使改回原文或原回复目标，也属于发送后编辑过的新草稿。
    if (revision == _draftRevision) {
      controller.clear();
      _replyTarget = null;
    }
    firstLoad();
  }

  Widget buildBottom(BuildContext context) {
    final isReplyPage = widget.replyComment != null;
    if (isReplyPage) {
      if (widget.replyComment!.id == null) {
        return const SizedBox(height: 0);
      }
      if (widget.source.replyCommentFunc == null &&
          widget.source.sendCommentFunc == null) {
        return const SizedBox(height: 0);
      }
    } else {
      if (widget.source.sendCommentFunc == null) {
        return const SizedBox(height: 0);
      }
    }
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 8),
      decoration: BoxDecoration(
        color: context.modernTheme == null
            ? context.colorScheme.surface
            : context.colorScheme.surfaceContainerLow,
        border: Border(
          top: BorderSide(
            color: context.colorScheme.outlineVariant,
            width: 0.6,
          ),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_replyTarget != null)
            Padding(
              padding: const EdgeInsets.only(left: 12, right: 8, bottom: 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      "${"Replies".tl} @${_replyTarget!.userName}",
                      key: const Key('reply-target-indicator'),
                      style: ts.s12.withColor(context.colorScheme.primary),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  InkWell(
                    key: const Key('reply-cancel-button'),
                    borderRadius: BorderRadius.circular(12),
                    onTap: () => _setReplyTarget(null),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text("Cancel".tl, style: ts.s12),
                          const SizedBox(width: 2),
                          const Icon(Icons.close, size: 14),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          Material(
            color: context.colorScheme.surfaceContainer,
            borderRadius: BorderRadius.circular(
              context.modernTheme?.controlRadius ?? 24,
            ),
            clipBehavior: Clip.antiAlias,
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    focusNode: _focusNode,
                    controller: controller,
                    decoration: InputDecoration(
                      border: InputBorder.none,
                      isCollapsed: true,
                      hintText: _replyTarget != null
                          ? "${"Replies".tl} @${_replyTarget!.userName}"
                          : "Comment".tl,
                    ),
                    minLines: 1,
                    maxLines: 5,
                  ),
                ),
                if (sending)
                  const Padding(
                    padding: EdgeInsets.all(8),
                    child: SizedBox(
                      width: 24,
                      height: 24,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                else
                  IconButton(
                    tooltip: 'Submit'.tl,
                    onPressed: _sendComment,
                    icon: Icon(
                      Icons.send,
                      color: Theme.of(context).colorScheme.secondary,
                    ),
                  ),
              ],
            ).paddingLeft(16).paddingRight(4),
          ),
        ],
      ),
    );
  }
}

class _CommentTile extends StatefulWidget {
  const _CommentTile({
    required this.comment,
    required this.source,
    required this.comic,
    required this.showAvatar,
    this.showActions = true,
    this.onReply,
  });

  final Comment comment;

  final ComicSource source;

  final ComicDetails comic;

  final bool showAvatar;

  final bool showActions;

  final VoidCallback? onReply;

  @override
  State<_CommentTile> createState() => _CommentTileState();
}

class _CommentTileState extends State<_CommentTile> {
  @override
  void initState() {
    likes = widget.comment.score ?? 0;
    isLiked = widget.comment.isLiked ?? false;
    voteStatus = widget.comment.voteStatus;
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    return ModernPanel(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (widget.showAvatar)
              Container(
                width: 36,
                height: 36,
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(18),
                  color: Theme.of(context).colorScheme.secondaryContainer,
                ),
                child: widget.comment.avatar == null
                    ? null
                    : AnimatedImage(
                        image: CachedImageProvider(
                          widget.comment.avatar!,
                          sourceKey: widget.source.key,
                        ),
                      ),
              ).paddingRight(8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(widget.comment.userName, style: ts.bold),
                  if (widget.comment.time != null)
                    Text(widget.comment.time!, style: ts.s12),
                  if (widget.comment.replyToUserName != null &&
                      widget.comment.replyToUserName!.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2, bottom: 2),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.reply,
                            size: 14,
                            color: context.colorScheme.primary,
                          ),
                          const SizedBox(width: 4),
                          Flexible(
                            child: Text(
                              "${"Replies".tl} @${widget.comment.replyToUserName}",
                              style: ts.s12.withColor(
                                context.colorScheme.primary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 4),
                  _CommentContent(text: widget.comment.content),
                  buildActions(),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget buildActions() {
    if (!widget.showActions) {
      return const SizedBox();
    }
    final canVote =
        widget.comment.id != null &&
        widget.comment.score != null &&
        widget.source.voteCommentFunc != null;
    final canLike =
        widget.comment.id != null &&
        widget.comment.score != null &&
        widget.source.likeCommentFunc != null;
    final canOpenReplies =
        widget.comment.id != null && widget.comment.replyCount != null;
    final canReply = widget.comment.id != null && widget.onReply != null;

    if (!canVote && !canLike && !canOpenReplies && !canReply) {
      return const SizedBox();
    }
    final actions = <Widget>[
      if (canVote) buildVote(),
      if (canLike) buildLike(),
      if (canOpenReplies) buildReply(),
      if (canReply) buildReplyAction(),
    ];
    if (context.modernTheme == null) {
      return SizedBox(
        height: 36,
        child: Row(mainAxisAlignment: MainAxisAlignment.end, children: actions),
      ).paddingTop(8);
    }
    return Align(
      alignment: AlignmentDirectional.centerEnd,
      child: Wrap(
        alignment: WrapAlignment.end,
        crossAxisAlignment: WrapCrossAlignment.center,
        runSpacing: 6,
        children: actions,
      ),
    ).paddingTop(8);
  }

  Widget buildReplyAction() {
    return Container(
      margin: const EdgeInsets.only(left: 8),
      decoration: BoxDecoration(
        border: Border.all(
          color: Theme.of(context).colorScheme.outlineVariant,
          width: 0.6,
        ),
        borderRadius: BorderRadius.circular(16),
      ),
      child: ClickInkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: widget.onReply,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.reply, size: 16),
            const SizedBox(width: 4),
            Text("Replies".tl, style: ts.s12),
          ],
        ).padding(const EdgeInsets.symmetric(horizontal: 12, vertical: 4)),
      ),
    );
  }

  Widget buildReply() {
    return Container(
      margin: const EdgeInsets.only(left: 8),
      decoration: BoxDecoration(
        border: Border.all(
          color: Theme.of(context).colorScheme.outlineVariant,
          width: 0.6,
        ),
        borderRadius: BorderRadius.circular(16),
      ),
      child: ClickInkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () {
          showSideBar(
            context,
            CommentsPage(
              data: widget.comic,
              source: widget.source,
              replyComment: widget.comment,
            ),
            showBarrier: false,
          );
        },
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.insert_comment_outlined, size: 16),
            const SizedBox(width: 8),
            Text(widget.comment.replyCount.toString()),
          ],
        ).padding(const EdgeInsets.symmetric(horizontal: 12, vertical: 4)),
      ),
    );
  }

  bool isLiking = false;

  bool isLiked = false;

  var likes = 0;

  Widget buildLike() {
    return Container(
      margin: const EdgeInsets.only(left: 8),
      decoration: BoxDecoration(
        border: Border.all(
          color: Theme.of(context).colorScheme.outlineVariant,
          width: 0.6,
        ),
        borderRadius: BorderRadius.circular(16),
      ),
      child: ClickInkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () async {
          if (isLiking) return;
          setState(() {
            isLiking = true;
          });
          var res = await widget.source.likeCommentFunc!(
            widget.comic.comicId,
            widget.comic.subId,
            widget.comment.id!,
            !isLiked,
          );
          if (res.success) {
            isLiked = !isLiked;
            likes += isLiked ? 1 : -1;
          } else {
            context.showMessage(message: res.errorMessage ?? "Error".tl);
          }
          setState(() {
            isLiking = false;
          });
        },
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (isLiking)
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(),
              )
            else if (isLiked)
              Icon(
                Icons.favorite,
                size: 16,
                color: context.useTextColor(Colors.red),
              )
            else
              const Icon(Icons.favorite_border, size: 16),
            const SizedBox(width: 8),
            Text(likes.toString()),
          ],
        ).padding(const EdgeInsets.symmetric(horizontal: 12, vertical: 4)),
      ),
    );
  }

  int? voteStatus;

  bool isVotingUp = false;

  bool isVotingDown = false;

  void vote(bool isUp) async {
    if (isVotingUp || isVotingDown) return;
    setState(() {
      if (isUp) {
        isVotingUp = true;
      } else {
        isVotingDown = true;
      }
    });
    var isCancel = (isUp && voteStatus == 1) || (!isUp && voteStatus == -1);
    var res = await widget.source.voteCommentFunc!(
      widget.comic.comicId,
      widget.comic.subId,
      widget.comment.id!,
      isUp,
      isCancel,
    );
    if (res.success) {
      if (isCancel) {
        voteStatus = 0;
      } else {
        if (isUp) {
          voteStatus = 1;
        } else {
          voteStatus = -1;
        }
      }
      widget.comment.voteStatus = voteStatus;
      widget.comment.score = res.data ?? widget.comment.score;
    } else {
      context.showMessage(message: res.errorMessage ?? "Error".tl);
    }
    setState(() {
      isVotingUp = false;
      isVotingDown = false;
    });
  }

  Widget buildVote() {
    var upColor = context.colorScheme.outline;
    if (voteStatus == 1) {
      upColor = context.useTextColor(Colors.red);
    }
    var downColor = context.colorScheme.outline;
    if (voteStatus == -1) {
      downColor = context.useTextColor(Colors.blue);
    }

    return Container(
      margin: const EdgeInsets.only(left: 8),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: Theme.of(context).colorScheme.outlineVariant,
          width: 0.6,
        ),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Button.icon(
            isLoading: isVotingUp,
            icon: const Icon(Icons.arrow_upward),
            size: 18,
            color: upColor,
            onPressed: () => vote(true),
          ),
          const SizedBox(width: 4),
          Text(widget.comment.score.toString()),
          const SizedBox(width: 4),
          Button.icon(
            isLoading: isVotingDown,
            icon: const Icon(Icons.arrow_downward),
            size: 18,
            color: downColor,
            onPressed: () => vote(false),
          ),
        ],
      ),
    );
  }
}

class _CommentContent extends StatelessWidget {
  const _CommentContent({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    if (!text.contains('<') && !text.contains('http')) {
      return SelectableText(text);
    } else {
      return RichCommentContent(text: text);
    }
  }
}
