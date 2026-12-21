import 'dart:async';
import 'dart:io';
import 'dart:math' show max;

import 'package:buzz/app.dart';
import 'package:buzz/features/activity/inbox_read_state.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/open_conversation.dart';
import 'package:buzz/features/home/catch_up_page.dart';
import 'package:buzz/shared/activity/feed_item.dart';
import 'package:buzz/shared/home/home_feed_snapshot_storage.dart';
import 'package:buzz/shared/mentions/group_read.dart';
import 'package:buzz/shared/read_state/read_state_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/relay/relay_author_provider.dart';
import 'package:buzz/shared/widgets/inbox_read_swipe.dart';
import 'package:clock/clock.dart' as fake;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../helpers/relay_document.dart';
import 'app_journey.dart';

const _general = '11111111-1111-4111-8111-111111111111';
const _eng = '22222222-2222-4222-8222-222222222222';
// A channel the phone is not in.
const _elsewhere = 'dddddddd-dddd-4ddd-8ddd-dddddddddddd';

/// Home's loading greeting, any of its phrases.
const _homeLoading = [
  'Collecting your updates',
  'Checking your mentions',
  'Pulling on threads',
  'Looking for new DMs',
  'Catching up on channels',
  'Waiting for connection',
];

bool _marked(Map<String, dynamic> f) =>
    (f['#t'] as List?)?.contains('buzz:mentions') == true;

/// Saved Home cards that outlive a quit, in memory.
class _SavedHome extends HomeFeedSnapshotStorage {
  _SavedHome() : super(Directory.systemTemp);
  final cards = <String, List<HomeFeedSnapshotCard>>{};

  @override
  List<HomeFeedSnapshotCard>? read(HomeFeedSnapshotToken token) =>
      cards[token.key];

  @override
  Future<void> load(HomeFeedSnapshotToken token) async {}

  @override
  Future<void> write(
    HomeFeedSnapshotToken token,
    List<HomeFeedSnapshotCard> cards,
  ) async {
    this.cards[token.key] = cards;
    notifyListeners();
  }

  @override
  Future<void> prune(HomeFeedSnapshotToken token, Set<String> targets) async {}
}

void main() {
  // Every view that can say there is nothing (Home, Messages → Unreads, a
  // channel's Unreads page, Activity) shows its own loading while the
  // reader's group mentions are being read, its own failure and Retry after
  // a failed read (one after an earlier success too), and its caught-up or
  // empty state only once a read lands. A relay with no NIP-11 document is
  // main: no group read, nothing pending, no Retry. Home keeps its saved
  // group cards while the group read is out, and a mark made from a row
  // older than the inbox reads only what the row showed.
  for (final (view, scenario) in [
    for (final view in [
      'Home',
      'Messages Unreads',
      'channel Unreads',
      'Activity',
    ])
      for (final scenario in [
        'cold start',
        'failed after success',
        'Retry',
        'no document',
      ])
        (view, scenario),
    ('Home', 'saved group card'),
    ('Activity', 'stale row'),
    ('Activity', 'no-channel row'),
    ('Activity', 'lost document'),
    ('Activity', 'queued read'),
    ('Activity', 'queued failures'),
  ]) {
    testWidgets('group read: $view, $scenario', (tester) async {
      final avery = nostr.Keys.generate();
      var clock = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      int tick() => clock = max(
        clock + 1,
        fake.clock.now().millisecondsSinceEpoch ~/ 1000,
      );
      final saved = _SavedHome();
      // On a cold start, the relay's document answers only when the test
      // says: until then the group read is pending.
      final document = Completer<void>();
      const heldDocument = {
        'cold start',
        'no-channel row',
        'queued read',
        'queued failures',
      };
      if (!heldDocument.contains(scenario)) document.complete();
      final app = await AppJourney.start(
        tester,
        channels: {_general: 'general'},
        overrides: [
          homeFeedSnapshotStorageProvider.overrideWithValue(saved),
          // Without a document override, the relay's own answer (404) is
          // read by discovery.
          if (scenario != 'no document' && scenario != 'lost document')
            relayDocumentOverride(
              () => document.future.then(
                (_) => RelayInformation(
                  self: nostr.Keys.generate().public,
                  extensions: const {
                    'buzz-mentionable-groups',
                    'buzz-live-mentions',
                  },
                  readerGroupMentions: readerGroupMentions,
                ),
              ),
            ),
        ],
        beforeLaunch: (app) {
          app.relay.readerGroups.add(_eng);
          switch (scenario) {
            case 'Retry':
              app.relay
                ..failQuery(_marked)
                ..refuseReq(_marked, 'restricted: not now');
            case 'no document':
              app.relay.documentStatus = 404;
            case 'lost document':
              // The relay's own document offers the group read.
              app.relay.document = {
                'supported_extensions': [
                  'buzz-mentionable-groups',
                  'buzz-live-mentions',
                ],
                'live_mentions': readerGroupsDescriptor,
              };
          }
        },
      );
      ProviderContainer container() => ProviderScope.containerOf(
        tester.element(find.byType(App)),
        listen: false,
      );

      Future<void> open() async {
        switch (view) {
          case 'Home':
            break;
          case 'Messages Unreads':
            await app.openTab('Messages');
            await app.tapText('Unreads');
          case 'channel Unreads':
            final general = container()
                .read(channelsProvider)
                .requireValue
                .firstWhere((c) => c.id == _general);
            unawaited(
              Navigator.of(tester.element(find.byType(CatchUpPage))).push(
                MaterialPageRoute<void>(
                  builder: (_) => ChannelUnreadsPage(
                    channelId: _general,
                    conversation: ConversationTarget(channel: general),
                  ),
                ),
              ),
            );
            await app.settle();
          case 'Activity':
            await app.openTab('Activity');
            await app.tapText('All Activity');
        }
      }

      // What the view shows: its loading, its failure with a way to try
      // again, or its caught-up or empty state.
      void expectShows(String state) {
        final reason = '$state on ${app.screen}';
        final loading = state == 'loading';
        final failed = state == 'failed';
        final settled = state == 'settled';
        switch (view) {
          case 'Home':
            expect(_homeLoading.any(app.sees), loading, reason: reason);
            expect(
              app.sees('Some updates couldn’t be loaded.'),
              failed,
              reason: reason,
            );
            expect(app.sees('You’re all caught up.'), settled, reason: reason);
          case 'Messages Unreads' || 'channel Unreads':
            expect(app.screen.contains('Loading'), loading, reason: reason);
            expect(
              app.sees('Couldn’t check for mentions'),
              failed,
              reason: reason,
            );
            expect(app.sees('Retry'), failed, reason: reason);
            expect(
              app.sees(
                view == 'Messages Unreads'
                    ? "You're all caught up"
                    : 'You’re all caught up.',
              ),
              settled,
              reason: reason,
            );
            if (view == 'channel Unreads') {
              expect(app.sees('Go to channel'), isTrue, reason: reason);
            }
          case 'Activity':
            expect(
              find.byWidgetPredicate(
                (w) => w.runtimeType.toString() == '_LoadingSkeleton',
              ),
              loading ? findsOneWidget : findsNothing,
              reason: reason,
            );
            expect(app.sees('Failed to load activity'), failed, reason: reason);
            expect(app.sees('Retry'), failed, reason: reason);
            expect(app.sees('No activity yet'), settled, reason: reason);
        }
      }

      // Each view's way to try again: its Retry, or for Home, which has
      // none, the next connection.
      Future<void> pullToRefresh({bool settle = true}) async {
        await tester
            .widget<RefreshIndicator>(find.byType(RefreshIndicator).first)
            .onRefresh();
        if (settle) await app.settle();
      }

      Future<void> retry() async {
        if (view == 'Home') {
          app.relay.drop();
        } else {
          await tester.tap(find.text('Retry').last);
        }
        await app.settle();
      }

      switch (scenario) {
        case 'cold start':
          await open();
          expectShows('loading');
          document.complete();
          await app.settle();
          expectShows('settled');
        case 'failed after success':
          await open();
          expectShows('settled');
          // A live group mention, in a channel the phone is not in, reads
          // the rows again, and that read fails: failed, not settled, though
          // an earlier read loaded.
          app.relay
            ..failQuery(_marked)
            ..refuseReq(_marked, 'restricted: not now')
            ..deliver(
              app.relay.sign(
                kind: EventKind.streamMessage,
                content: '@eng elsewhere',
                createdAt: tick(),
                author: avery,
                tags: [
                  ['h', _elsewhere],
                  ['g', _eng],
                ],
              ),
            );
          await app.settle();
          expectShows('failed');
        case 'Retry':
          await open();
          expectShows('failed');
          await retry();
          expectShows('settled');
        case 'no document':
          await open();
          expectShows('settled');
        case 'lost document':
          await open();
          app.relay.deliver(
            app.relay.sign(
              kind: EventKind.streamMessage,
              content: '@eng ship it',
              createdAt: tick(),
              author: avery,
              tags: [
                ['h', _general],
                ['g', _eng],
              ],
            ),
          );
          await app.settle();
          expect(app.sees('ship it'), isTrue, reason: '${app.screen}');
          expect(
            container().read(groupReadStatusProvider),
            GroupReadStatus.settled,
          );
          // The next connection reads the document again, and it is gone:
          // the descriptor read before stands, with its rows, and the
          // group read is failed.
          final reads = app.relay.documentReads;
          app.relay
            ..documentStatus = 404
            ..drop();
          await app.settle();
          expect(app.relay.documentReads, greaterThan(reads));
          expect(app.sees('ship it'), isTrue, reason: '${app.screen}');
          expect(
            container().read(groupReadStatusProvider),
            GroupReadStatus.failed,
          );
          // Back again: a pull to refresh reads it, and settles.
          app.relay.documentStatus = 200;
          await pullToRefresh();
          expect(
            container().read(groupReadStatusProvider),
            GroupReadStatus.settled,
          );
          expect(app.sees('ship it'), isTrue, reason: '${app.screen}');
        case 'queued read':
          // A failed read with one read queued behind it stays pending, and
          // settles when that read succeeds.
          final first = Completer<void>();
          final second = app.relay.delayQuery(_marked);
          app.relay.failQuery(_marked, after: first.future);
          await open();
          document.complete();
          await app.settle(const Duration(seconds: 1));
          expectShows('loading');
          await pullToRefresh(settle: false);
          first.complete();
          await app.settle(const Duration(seconds: 1));
          expectShows('loading');
          second.complete();
          await app.settle();
          expectShows('settled');
        case 'queued failures':
          // A second failure in a row is failed, though a refresh is
          // queued behind it; the queued read still runs, and settles.
          final first = Completer<void>();
          final second = Completer<void>();
          app.relay
            ..failQuery(_marked, after: first.future)
            ..failQuery(_marked, after: second.future);
          final third = app.relay.delayQuery(_marked);
          await open();
          document.complete();
          await app.settle(const Duration(seconds: 1));
          await pullToRefresh(settle: false);
          first.complete();
          await app.settle(const Duration(seconds: 1));
          expectShows('loading');
          await pullToRefresh(settle: false);
          second.complete();
          await app.settle(const Duration(seconds: 1));
          expectShows('failed');
          third.complete();
          await app.settle();
          expectShows('settled');
        case 'saved group card':
          app.relay.deliver(
            app.relay.sign(
              kind: EventKind.streamMessage,
              content: '@eng ship it',
              createdAt: tick(),
              author: avery,
              tags: [
                ['h', _general],
                ['g', _eng],
              ],
            ),
          );
          await app.settle();
          expect(app.sees('ship it'), isTrue, reason: '${app.screen}');
          expect(saved.cards.values.expand((c) => c), isNotEmpty);
          // Again, with the group read held: Home's own sources load first,
          // and the saved group card stays beside their live cards.
          await app.quit();
          final held = app.relay.delayQuery(_marked);
          await app.launch();
          expect(app.sees('ship it'), isTrue, reason: '${app.screen}');
          held.complete();
          await app.settle();
          expect(app.sees('ship it'), isTrue, reason: '${app.screen}');
        case 'no-channel row':
          await open();
          // A note that mentions the phone, in no channel, while the group
          // read is pending: a swipe marks it done, as no marker can reach
          // past anything from it.
          final note = app.relay.sign(
            kind: 1,
            content: 'a note for you',
            createdAt: tick(),
            author: avery,
            tags: [
              ['p', app.relay.pubkey],
            ],
          );
          app.relay.deliver(note);
          await app.settle(const Duration(seconds: 1));
          Finder row(bool read) => find.ancestor(
            of: find.byKey(ValueKey('inbox-row-${note.id}')),
            matching: find.byWidgetPredicate(
              (widget) => widget is InboxReadSwipe && widget.isRead == read,
            ),
          );
          await tester.drag(row(false).first, const Offset(-600, 0));
          await app.settle(const Duration(seconds: 1));
          expect(row(true), findsWidgets);
          expect(row(false), findsNothing);
        case 'stale row':
          await open();
          // A thread in a channel the phone is not in, so its rows are
          // Activity's own, not Home's attention rows (which check what they
          // lack themselves): `@eng`, then a direct reply. The reply's row
          // shows first; `@eng` arrives while its menu is open.
          final root = app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'release thread',
            createdAt: tick(),
            author: avery,
            tags: [
              ['h', _elsewhere],
            ],
          );
          List<List<String>> reply() => [
            ['h', _elsewhere],
            ['e', root.id, '', 'root'],
            ['e', root.id, '', 'reply'],
          ];
          final eng = app.relay.sign(
            kind: EventKind.streamMessage,
            content: '@eng sign off?',
            createdAt: tick(),
            author: avery,
            tags: [
              ...reply(),
              ['g', _eng],
            ],
          );
          final direct = app.relay.sign(
            kind: EventKind.streamMessage,
            content: 'and you, please',
            createdAt: tick(),
            author: avery,
            tags: [
              ...reply(),
              ['p', app.relay.pubkey],
            ],
          );
          app.relay
            ..deliver(root)
            ..deliver(direct);
          await app.settle(const Duration(seconds: 1));
          await tester.longPress(
            find
                .ancestor(
                  of: find.byKey(ValueKey('inbox-row-${direct.id}')),
                  matching: find.byWidgetPredicate(
                    (widget) => widget is InboxReadSwipe && !widget.isRead,
                  ),
                )
                .first,
          );
          await app.settle(const Duration(milliseconds: 500));
          app.relay.deliver(eng);
          // The group read lands, and is current, before the tap.
          await app.settle(const Duration(seconds: 1));
          await tester.tap(find.text('Mark as read'));
          await app.settle(const Duration(seconds: 1));
          expect(
            isInboxEventRead(
              FeedItem(
                id: eng.id,
                kind: eng.kind,
                pubkey: eng.pubkey,
                content: eng.content,
                createdAt: eng.createdAt,
                channelId: _elsewhere,
                channelName: '',
                tags: eng.tags,
                category: 'mention',
              ),
              markerOf: container().read(readStateProvider).effectiveTimestamp,
            ),
            isFalse,
          );
      }
      await app.quit();
    });
  }
}
