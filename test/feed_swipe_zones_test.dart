import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:spyce/data/models/user_models.dart';
import 'package:spyce/features/auth/auth_controller.dart';
import 'package:spyce/features/discover/widgets/discovery_page_physics.dart';
import 'package:spyce/features/discover/widgets/feed_profile_card.dart';
import 'package:spyce/features/discover/widgets/feed_swipe_zones.dart';

/// Same nesting as Discover: profiles (vertical) > pages (horizontal) > list.
void main() {
  late PageController profiles;
  late PageController pages;
  var ends = 0;

  Future<void> pump(WidgetTester tester, {required int rows}) async {
    ends = 0;
    profiles = PageController(initialPage: 1);
    pages = PageController();
    addTearDown(profiles.dispose);
    addTearDown(pages.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: PageView.builder(
          controller: profiles,
          scrollDirection: Axis.vertical,
          physics: const DiscoveryPageScrollPhysics(),
          itemCount: 3,
          itemBuilder: (_, i) => PageView(
            controller: i == 1 ? pages : null,
            children: [
              FeedSwipeZones(
                onReachedEnd: () => ends++,
                children: [
                  for (var r = 0; r < rows; r++)
                    SizedBox(height: 100, child: Text('p$i row$r')),
                ],
              ),
              const Text('second page'),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> swipe(WidgetTester tester, double x, double dy) async {
    await tester.flingFrom(Offset(x, 300), Offset(0, dy), 1500);
    await tester.pumpAndSettle();
  }

  ScrollPosition list(WidgetTester tester) => tester
      .state<ScrollableState>(
        find.descendant(
          of: find.byType(FeedSwipeZones),
          matching: find.byType(Scrollable),
        ),
      )
      .position;

  // The test screen is 800 x 600, so the lanes are 0-160 and 640-800.
  for (final x in [40.0, 760.0]) {
    testWidgets('side lane at $x opens the next and previous profile', (
      tester,
    ) async {
      await pump(tester, rows: 20);
      await swipe(tester, x, -250);
      expect(profiles.page, 2);
      await swipe(tester, x, 250);
      expect(profiles.page, 1);
      await swipe(tester, x, 250);
      expect(profiles.page, 0);
    });
  }

  testWidgets('middle scrolls first, one more swipe opens the next', (
    tester,
  ) async {
    await pump(tester, rows: 8); // 200 px more than the screen
    expect(ends, 0);
    await swipe(tester, 400, -280);
    expect(profiles.page, 1);
    expect(list(tester).extentAfter, 0);
    expect(ends, 1);
    await swipe(tester, 400, -280);
    expect(profiles.page, 2);
  });

  testWidgets('middle at the top goes back to the previous profile', (
    tester,
  ) async {
    await pump(tester, rows: 8);
    await swipe(tester, 400, -280);
    await swipe(tester, 400, 280);
    expect(profiles.page, 1);
    expect(list(tester).pixels, 0);
    await swipe(tester, 400, 280);
    expect(profiles.page, 0);
  });

  testWidgets('a short page never blocks the swipe', (tester) async {
    await pump(tester, rows: 2);
    expect(ends, greaterThan(0));
    await swipe(tester, 400, -250);
    expect(profiles.page, 2);
  });

  testWidgets('sideways swipe still changes the page', (tester) async {
    await pump(tester, rows: 20);
    await tester.flingFrom(const Offset(400, 300), const Offset(-300, 0), 1500);
    await tester.pumpAndSettle();
    expect(pages.page, 1);
    expect(profiles.page, 1);
  });

  testWidgets('real card: next profile opens from the details page', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    profiles = PageController();
    addTearDown(profiles.dispose);
    await tester.pumpWidget(
      ProviderScope(
        overrides: [viewerUsernameProvider.overrideWithValue('me')],
        child: MaterialApp(
          home: Scaffold(
            body: PageView(
              controller: profiles,
              scrollDirection: Axis.vertical,
              children: [
                for (final id in ['a', 'b'])
                  FeedProfileCard(
                    profile: FeedProfile(id: id, gender: 'Woman'),
                    onLike: () async => null,
                    inProfileFeed: true,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    Future<void> settle() async {
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 60));
      }
    }

    await settle();
    await tester.flingFrom(const Offset(600, 300), const Offset(-400, 0), 1500);
    await settle();
    expect(find.byType(FeedSwipeZones), findsOneWidget);
    await tester.flingFrom(const Offset(40, 400), const Offset(0, -250), 1500);
    await settle();
    expect(profiles.page, 1);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('like feedback follows the response, not the optimistic state', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    var liked = false;
    var calls = 0;
    var response = Completer<FeedLikeFeedback?>();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [viewerUsernameProvider.overrideWithValue('me')],
        child: MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => FeedProfileCard(
                profile: const FeedProfile(id: 'profile-a', gender: 'Woman'),
                liked: liked,
                onLike: () {
                  calls++;
                  setState(() => liked = true);
                  return response.future;
                },
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
    final heart = find.byKey(const ValueKey('feed-like-button'));
    await tester.tap(heart);
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Already liked'), findsNothing);
    expect(find.text('Liked'), findsNothing);

    await tester.tap(heart);
    await tester.pump();
    expect(calls, 1); // Rapid taps during an in-flight like are ignored.
    response.complete(FeedLikeFeedback.liked);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('Liked'), findsOneWidget);
    expect(find.text('Already liked'), findsNothing);

    response = Completer<FeedLikeFeedback?>();
    await tester.tap(heart);
    await tester.pump(const Duration(milliseconds: 250));
    response.complete(FeedLikeFeedback.alreadyLiked);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('Already liked'), findsOneWidget);
    expect(find.text('Liked'), findsNothing);

    response = Completer<FeedLikeFeedback?>();
    await tester.tap(heart);
    await tester.pump(const Duration(milliseconds: 250));
    response.complete(null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('Already liked'), findsNothing);
    expect(find.text('Liked'), findsNothing);
    await tester.pump(const Duration(seconds: 3));
  });

}
