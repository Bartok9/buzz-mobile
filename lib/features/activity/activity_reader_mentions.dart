import 'dart:async';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/activity/feed_item.dart';
import '../../shared/agents/is_quiet_agent_message.dart';
import '../../shared/mentions/reader_mentions.dart';
import '../../shared/relay/relay_author_provider.dart' show ReaderGroupMentions;
import '../../shared/relay/relay.dart';
import 'inbox_item.dart';

/// The kinds Activity reads mentions of, which the relay's mentions filter is
/// asked for where it takes them.
const _mentionKinds = [9, 40002, 1, 45001, 45003];

/// The relay's filter reads group mentions over the window it is given.
const _lookBack = Duration(days: 30);

/// Most rows one read keeps, as Activity's own mentions read.
const _limit = 50;

/// Most pages read past quiet agent messages, as Activity's own refill.
const _maxPages = 3;

/// The mentions of the reader the relay's mentions filter returns, its
/// groups' included, where the relay advertises `live_mentions.reader_groups`:
/// read over HTTP history and followed by one live REQ, per relay and viewer,
/// apart from Activity's own reads, which stay as on main. The rows are the
/// last read that succeeded: a failed read keeps them, and a live mention
/// reads them again. Empty without the descriptor, which sends nothing.
class ReaderMentionRowsNotifier extends Notifier<List<FeedItem>> {
  void Function()? _unsubscribe;
  Timer? _reread;
  int _generation = 0;

  @override
  List<FeedItem> build() {
    ref.watch(relayConfigProvider.select((config) => config.baseUrl));
    final myPk = ref.watch(myPubkeyProvider);
    final reader = ref.watch(readerGroupMentionsProvider);
    final generation = ++_generation;
    ref.onDispose(() {
      _generation++;
      _stop();
    });
    if (myPk == null || reader == null) return const [];
    // Each connection subscribes and reads afresh; the rows read last stay
    // through a disconnect.
    void start() {
      _stop();
      unawaited(_subscribe(generation, myPk, reader));
      unawaited(_read(generation, myPk, reader));
    }

    ref.listen(
      relaySessionProvider.select(
        (session) => session.status == SessionStatus.connected,
      ),
      (_, connected) => connected ? start() : _stop(),
    );
    if (ref.read(relaySessionProvider).status == SessionStatus.connected) {
      Future.microtask(() {
        if (generation == _generation) start();
      });
    }
    return const [];
  }

  void _stop() {
    _unsubscribe?.call();
    _unsubscribe = null;
    _reread?.cancel();
    _reread = null;
  }

  /// The live REQ, alone as NIP-LM requires. A mention reads the rows again,
  /// debounced as Activity's own live refresh is.
  Future<void> _subscribe(
    int generation,
    String myPk,
    ReaderGroupMentions reader,
  ) async {
    final filter = reader.filter(
      myPk,
      kinds: _mentionKinds,
      limit: min(100, reader.maxHistoryLimit),
      since: clock.now().millisecondsSinceEpoch ~/ 1000 - 5,
    );
    if (filter.kinds.isEmpty) return;
    try {
      final unsubscribe = await ref
          .read(relaySessionProvider.notifier)
          .subscribe(filter, (_) {
            if (generation != _generation) return;
            _reread?.cancel();
            _reread = Timer(
              const Duration(milliseconds: 50),
              () => unawaited(_read(generation, myPk, reader)),
            );
          });
      if (generation != _generation) {
        unsubscribe();
        return;
      }
      _unsubscribe = unsubscribe;
    } catch (error) {
      debugPrint('[ReaderMentions] live subscription failed: $error');
    }
  }

  /// One HTTP history read of the relay's filter over [_lookBack], paged past
  /// quiet agent messages over HTTP only. Replaces the rows when every page
  /// it needed loaded; otherwise they stay as they were.
  Future<void> _read(
    int generation,
    String myPk,
    ReaderGroupMentions reader,
  ) async {
    final filter = reader.filter(
      myPk,
      kinds: _mentionKinds,
      limit: _limit,
      since: clock.now().subtract(_lookBack).millisecondsSinceEpoch ~/ 1000,
    );
    if (filter.kinds.isEmpty) return;
    final session = ref.read(relaySessionProvider.notifier);
    final rows = <NostrEvent>[];
    try {
      var page = await session.queryRelay([filter]);
      for (var i = 0; generation == _generation; i++) {
        rows.addAll(page.where((event) => !isQuietAgentMessage(event.tags)));
        if (page.length < _limit || rows.length >= _limit || i >= _maxPages) {
          break;
        }
        final last = (page..sort(_relayOrder)).last;
        page = await session.queryRelay([
          NostrFilter(
            kinds: filter.kinds,
            tags: filter.tags,
            limit: _limit,
            since: filter.since,
            until: last.createdAt,
            extensions: {'before_id': last.id},
          ),
        ]);
      }
    } catch (error) {
      debugPrint('[ReaderMentions] history read failed: $error');
      return;
    }
    if (generation != _generation) return;
    final me = myPk.toLowerCase();
    final next = [
      for (final event in rows.take(_limit))
        if (event.pubkey.toLowerCase() != me)
          FeedItem(
            id: event.id,
            kind: event.kind,
            pubkey: event.pubkey,
            content: event.content,
            createdAt: event.createdAt,
            channelId: event.channelId,
            channelName: '',
            tags: event.tags,
            category: 'mention',
          ),
    ];
    if (!listEquals(
      [for (final r in state) r.id],
      [for (final r in next) r.id],
    )) {
      state = next;
    }
  }

  static int _relayOrder(NostrEvent a, NostrEvent b) {
    final time = b.createdAt.compareTo(a.createdAt);
    return time != 0 ? time : a.id.compareTo(b.id);
  }
}

final readerMentionRowsProvider =
    NotifierProvider<ReaderMentionRowsNotifier, List<FeedItem>>(
      ReaderMentionRowsNotifier.new,
    );

/// [feed] with the relay's mention rows ([readerMentionRowsProvider]) merged
/// in by event id. Where both have an event the higher category stands, so a
/// DM copy never displaces a group mention, and a row in both shows once.
List<FeedItem> withReaderMentions(
  Iterable<FeedItem> feed,
  List<FeedItem> mentions,
) {
  if (mentions.isEmpty) return feed.toList();
  final byId = {for (final item in feed) item.id: item};
  for (final mention in mentions) {
    final kept = byId[mention.id];
    if (kept == null ||
        categoryPriority(mention.category) < categoryPriority(kept.category)) {
      byId[mention.id] = mention;
    }
  }
  return byId.values.toList();
}
